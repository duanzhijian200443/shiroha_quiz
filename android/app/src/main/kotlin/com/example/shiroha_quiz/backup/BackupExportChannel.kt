package com.example.shiroha_quiz.backup

import android.app.Activity
import android.content.Intent
import android.os.Build
import android.system.Os
import android.system.OsConstants
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.concurrent.Executors

internal class BackupExportChannel(
    private val activity: Activity, private val channel: MethodChannel,
    private val outstandingPickers: MutableSet<Int>,
) : MethodChannel.MethodCallHandler {
    private class Operation(val token: String, val packages: RetainedBackupStore) {
        val lease = BackupExportLease()
        var retained: RetainedBackup? = null
        var code: Int? = null
        var picker: MethodChannel.Result? = null
        var destination: MediaStoreBackupDirectory? = null
        var publishing = false
        var receipt: String? = null
    }

    private val io = Executors.newSingleThreadExecutor()
    private var active: Operation? = null

    init { channel.setMethodCallHandler(this) }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val token = call.argument<String>("token")
        val profile = call.argument<String>("profile")
        if (token == null || !exportUuid.matches(token) || profile !in setOf("development", "production")) {
            result.error("canceled", null, null)
            return
        }
        val packages = RetainedBackupStore(File(activity.noBackupFilesDir, "shiroha-b0-export-v1/$profile")) { dir ->
            val fd = Os.open(dir.path, OsConstants.O_RDONLY or OsConstants.O_CLOEXEC, 0)
            try {
                if (!OsConstants.S_ISDIR(Os.fstat(fd).st_mode)) throw ExportFailure("storage")
                Os.fsync(fd)
            } finally { Os.close(fd) }
        }
        val op = active?.takeIf { it.token == token }
        try {
            when (call.method) {
                "status" -> work(result, { packages.latest()?.projection() })
                "reserve" -> {
                    if (Build.VERSION.SDK_INT < 29) throw ExportFailure("unsupportedPlatform")
                    if (active != null) throw ExportFailure("busy")
                    val next = Operation(token, packages)
                    active = next
                    val requested = call.argument<String>("id")
                    work(result, { packages.reserve(requested, token) }) { retained ->
                        if (active !== next) { packages.release(retained, token); throw ExportFailure("canceled") }
                        next.retained = retained
                        retained.projection() + mapOf("path" to retained.file.path, "exists" to retained.file.isFile,
                            "sealed" to packages.hasSeal(retained.id))
                    }
                }
                "prepared" -> {
                    val retained = op?.retained ?: throw ExportFailure("canceled")
                    work(result, { packages.seal(retained); packages.retireConfirmedAfterGeneration(retained.id); true })
                }
                "select" -> select(op ?: throw ExportFailure("canceled"), result)
                "publish" -> {
                    val retained = op?.retained ?: throw ExportFailure("canceled")
                    val destination = op.destination ?: throw ExportFailure("canceled")
                    if (op.publishing) throw ExportFailure("busy")
                    val size = call.argument<Number>("size")?.toLong() ?: throw ExportFailure("integrity")
                    val space = call.argument<Number>("requiredSpace")?.toLong() ?: throw ExportFailure("space")
                    op.publishing = true
                    work(result, {
                        publishBackup(retained.file, size, space, destination, op.lease, packages.digest(retained.id)) {
                            packages.startAttempt(retained.id, token)
                        }
                    }) { name ->
                        if (active !== op) throw ExportFailure("unconfirmed")
                        op.receipt = name
                        name
                    }
                }
                "confirm" -> {
                    val retained = op?.retained ?: throw ExportFailure("unconfirmed")
                    val name = op.receipt ?: throw ExportFailure("unconfirmed")
                    work(result, {
                        op.lease.claimConfirmation()
                        packages.confirm(retained.id, token, name).projection()
                    })
                }
                "close" -> { if (op != null) cancel(op); result.success(null) }
                else -> result.notImplemented()
            }
        } catch (e: Exception) { fail(result, e) }
    }

    private fun <T> work(result: MethodChannel.Result, action: () -> T, complete: (T) -> Any? = { it }) {
        io.execute {
            val outcome = runCatching(action)
            activity.runOnUiThread {
                try { result.success(complete(outcome.getOrThrow())) }
                catch (e: Exception) { fail(result, e) }
            }
        }
    }

    private fun select(op: Operation, result: MethodChannel.Result) {
        if (op.retained == null || activity.isFinishing || activity.isDestroyed) throw ExportFailure("canceled")
        if (op.code != null || op.publishing) throw ExportFailure("busy")
        val code = (0x5b00..0x5bff).firstOrNull { it !in outstandingPickers } ?: throw ExportFailure("busy")
        op.code = code
        op.picker = result
        outstandingPickers.add(code)
        try {
            activity.startActivityForResult(Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).addFlags(DIRECTORY_GRANTS), code)
        } catch (e: Exception) {
            outstandingPickers.remove(code)
            op.picker = null
            throw e
        }
    }

    fun pickerResult(code: Int, resultCode: Int, data: Intent?) {
        val op = active?.takeIf { it.code == code } ?: return
        val result = op.picker ?: return
        op.picker = null
        if (resultCode == Activity.RESULT_CANCELED) { result.success(false); return }
        val tree = data?.data
        if (resultCode != Activity.RESULT_OK || tree == null || data.flags and DIRECTORY_GRANTS != DIRECTORY_GRANTS) {
            result.error("unsupportedDirectory", null, null)
            return
        }
        work(result, { MediaStoreBackupDirectory.select(activity, tree) }) { target ->
            if (active !== op) throw ExportFailure("canceled")
            op.destination = target
            true
        }
    }

    private fun cancel(op: Operation) {
        op.lease.cancel()
        active = null
        op.retained?.let { op.packages.release(it, op.token) }
        op.picker?.success(false)
        op.picker = null
    }

    fun dispose() {
        channel.setMethodCallHandler(null)
        active?.let(::cancel)
        io.shutdown()
    }

    private fun fail(result: MethodChannel.Result, error: Exception) {
        result.error(if (error is ExportFailure) error.code else "storage", null, null)
    }
}
