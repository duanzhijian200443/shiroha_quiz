package com.example.shiroha_quiz.backup

import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.system.ErrnoException
import android.system.OsConstants
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.nio.file.Files
import java.util.concurrent.Executors

internal class BackupExportChannel(
    private val activity: Activity, private val channel: MethodChannel,
    private val outstandingPickers: MutableSet<Int>,
) : MethodChannel.MethodCallHandler {
    private class Operation(val token: String, val code: Int, var reply: MethodChannel.Result?) {
        val lease = BackupExportLease()
        var store: MediaStoreBackupDirectory? = null
        var source: File? = null
        var publishing = false
    }

    private val io = Executors.newSingleThreadExecutor()
    private var active: Operation? = null

    init { channel.setMethodCallHandler(this) }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val token = call.argument<String>("token")
        if (token == null || token.length != 36) { result.error("canceled", null, null); return }
        val operation = active?.takeIf { it.token == token }
        try {
            when (call.method) {
                "select" -> select(token, result)
                "publish" -> {
                    val op = operation ?: throw ExportFailure("canceled")
                    val source = op.source ?: throw ExportFailure("canceled")
                    val store = op.store ?: throw ExportFailure("canceled")
                    if (op.publishing) throw ExportFailure("busy")
                    val size = call.argument<Number>("size")?.toLong() ?: throw ExportFailure("integrity")
                    val space = call.argument<Number>("requiredSpace")?.toLong() ?: throw ExportFailure("space")
                    op.publishing = true
                    io.execute {
                        val outcome = runCatching { publishBackup(source, size, space, store, op.lease) }
                        activity.runOnUiThread {
                            if (active === op) active = null
                            outcome.fold(result::success) { fail(result, it) }
                        }
                    }
                }
                "close" -> { if (operation != null) cancel(operation); result.success(null) }
                else -> result.notImplemented()
            }
        } catch (e: Exception) { fail(result, e) }
    }

    private fun select(token: String, result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < 29) throw ExportFailure("unsupportedPlatform")
        if (activity.isFinishing || activity.isDestroyed) throw ExportFailure("canceled")
        if (active != null) throw ExportFailure("busy")
        // An abandoned picker may deliver its result to a recreated Activity.
        val code = (0x5b00..0x5bff).firstOrNull { it !in outstandingPickers } ?: throw ExportFailure("busy")
        active = Operation(token, code, result)
        outstandingPickers.add(code)
        try {
            activity.startActivityForResult(Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
                addFlags(DIRECTORY_GRANTS)
            }, code)
        } catch (e: Exception) {
            outstandingPickers.remove(code)
            active = null
            throw e
        }
    }

    fun pickerResult(code: Int, resultCode: Int, data: Intent?) {
        val op = active?.takeIf { it.code == code } ?: return
        val result = op.reply ?: return
        if (resultCode == Activity.RESULT_CANCELED) { cancel(op); return }
        val tree: Uri? = data?.data
        if (resultCode != Activity.RESULT_OK || tree == null || data.flags and DIRECTORY_GRANTS != DIRECTORY_GRANTS) {
            active = null
            op.reply = null
            result.error("unsupportedDirectory", null, null)
            return
        }
        io.execute {
            val selected = runCatching {
                val store = MediaStoreBackupDirectory.select(activity, tree)
                op.lease.check()
                val directory = Files.createTempDirectory(activity.cacheDir.toPath(), "shiroha-b0-").toFile()
                store to File(directory, "verified.shiroha")
            }
            activity.runOnUiThread {
                if (active !== op) {
                    selected.getOrNull()?.second?.parentFile?.delete()
                    return@runOnUiThread
                }
                op.reply = null
                selected.fold({ (store, source) ->
                    op.store = store
                    op.source = source
                    result.success(source.path)
                }, { active = null; fail(result, it) })
            }
        }
    }

    private fun cancel(op: Operation) {
        op.lease.cancel()
        active = null
        op.reply?.success(null)
        op.reply = null
        // Only remove an empty reservation. Dart cleans the private package
        // after its original B0 writer and native publication call settle.
        op.source?.parentFile?.delete()
    }

    fun dispose() {
        channel.setMethodCallHandler(null)
        active?.let(::cancel)
        io.shutdown()
    }

    private fun fail(result: MethodChannel.Result, error: Throwable) {
        val code = when {
            error is ExportFailure -> error.code
            generateSequence(error) { it.cause }.filterIsInstance<ErrnoException>()
                .any { it.errno == OsConstants.ENOSPC || it.errno == OsConstants.EDQUOT } -> "space"
            else -> "storage"
        }
        result.error(code, null, null)
    }
}
