package com.example.shiroha_quiz.backup

import android.app.Activity
import android.content.Intent
import android.os.Build
import android.system.Os
import android.system.OsConstants
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File

internal class BackupExportChannel(
    private val activity: Activity, private val channel: MethodChannel,
    private val outstandingPickers: MutableSet<Int>,
) : MethodChannel.MethodCallHandler {
    private class Operation(token: String, profile: String, packages: RetainedBackupStore,
        val owner: BackupExportChannel) : BackupReservation(token, profile, packages) {
        var retained: RetainedBackup? = null
        var code: Int? = null
        var picker: MethodChannel.Result? = null
        var destination: MediaStoreBackupDirectory? = null
        var publishing = false
        var fresh = false
        var receipt: String? = null
    }

    private companion object {
        // Process-wide, including across Activity/FlutterEngine replacement.
        // Android main-thread admission orders tasks on this one worker.
        val io = BackupIoQueue()
        val owners = mutableMapOf<String, Operation>()
    }
    private var active: Operation? = null
    private var retired = false

    init { channel.setMethodCallHandler(this) }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val token = call.argument<String>("token")
        val profile = call.argument<String>("profile")
        if (token == null || !exportUuid.matches(token) || profile !in setOf("development", "production")) {
            result.error("canceled", null, null)
            return
        }
        val op = active?.takeIf { !retired && it.token == token && it.profile == profile && !it.closing }
        try {
            when (call.method) {
                "status" -> {
                    if (retired) throw ExportFailure("canceled")
                    work(result, { packages(profile!!).list().map { it.projection() } })
                }
                "reserve" -> reserve(call, result, token, profile!!)
                "prepared" -> {
                    val retained = op?.retained ?: throw ExportFailure("canceled")
                    work(result, { op.packages.seal(retained, token, op.fresh, op.lease::check); true })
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
                        publishBackup(retained.file, size, space, destination, op.lease, op.packages.digest(retained.id)) {
                            op.packages.startAttempt(retained.id, token)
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
                        op.packages.confirm(retained.id, token, name).projection()
                    })
                }
                "close" -> {
                    val owner = owners[token]
                    if (owner != null && (owner.profile != profile || (retired && owner.owner !== this))) {
                        throw ExportFailure("canceled")
                    }
                    drain(owner) { result.success(mapOf("token" to token, "profile" to profile, "drained" to true)) }
                }
                else -> result.notImplemented()
            }
        } catch (e: Exception) { fail(result, e) }
    }

    private fun packages(profile: String) =
        RetainedBackupStore(File(activity.noBackupFilesDir, "shiroha-b0-export-v1/$profile")) { dir ->
            val fd = Os.open(dir.path, OsConstants.O_RDONLY or OsConstants.O_CLOEXEC, 0)
            try {
                if (!OsConstants.S_ISDIR(Os.fstat(fd).st_mode)) throw ExportFailure("storage")
                Os.fsync(fd)
            } finally { Os.close(fd) }
        }

    private fun reserve(call: MethodCall, result: MethodChannel.Result, token: String, profile: String) {
        // A duplicate of an existing identity cannot certify that it has no work.
        if (owners.containsKey(token)) throw ExportFailure("busy")
        val next: Operation
        val requested: String?
        val replace: String?
        try {
            if (retired) throw ExportFailure("canceled")
            if (Build.VERSION.SDK_INT < 29) throw ExportFailure("unsupportedPlatform")
            if (active != null) throw ExportFailure("busy")
            requested = call.argument("id")
            replace = call.argument("replace")
            next = Operation(token, profile, packages(profile), this)
        } catch (e: Exception) {
            fail(result, e, mapOf("token" to token, "profile" to profile, "reserve" to "notAdmitted"))
            return
        }
        next.fresh = requested == null
        active = next
        owners[token] = next
        work(result, {
            val retained = next.packages.reserve(requested, token, replace)
            retained to (retained.projection() + mapOf("path" to retained.file.path, "exists" to retained.file.isFile,
                "buildPath" to retained.candidate.path, "sealed" to next.packages.hasSeal(retained.id)))
        }, failed = { error ->
            drain(next) { fail(result, error, next.settledReserveProof()) }
        }) { (retained, projection) ->
            if (active !== next || next.closing) throw ExportFailure("canceled")
            next.retained = retained
            projection
        }
    }

    private fun <T> work(result: MethodChannel.Result, action: () -> T,
        failed: (Exception) -> Unit = { fail(result, it) }, complete: (T) -> Any? = { it }) {
        io.execute {
            val outcome = runCatching(action)
            activity.runOnUiThread {
                val response = try { complete(outcome.getOrThrow()) }
                    catch (e: Exception) { failed(e); return@runOnUiThread }
                try { result.success(response) } catch (_: RuntimeException) {
                    // The transport may already have delivered this reply.
                    // Keep its existing owner until close and do not reply twice.
                }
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
        val op = active?.takeIf { !retired && it.code == code } ?: return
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

    private fun drain(op: Operation?, settled: () -> Unit) {
        // Admission is withdrawn first. Every earlier source read, provider
        // write, final read and receipt mutation completes before this fence.
        // An idempotent query from a replacement engine joins the same queue.
        val notify = {
            activity.runOnUiThread {
                if (op != null && owners[op.token] === op) owners.remove(op.token)
                settled()
            }
        }
        if (op == null) io.execute(notify) else op.drain(io, {
            if (op.owner.active === op) op.owner.active = null
            op.picker?.success(false)
            op.picker = null
        }, notify)
    }

    fun dispose() {
        // DartMessenger may already have posted a call with this handler.
        // Both dispatch and Activity teardown run on the Android main thread.
        if (retired) return
        retired = true
        try {
            channel.setMethodCallHandler(null)
        } finally {
            active?.let { drain(it) {} }
        }
    }

    private fun fail(result: MethodChannel.Result, error: Exception, proof: Map<String, String>? = null) {
        result.error(if (error is ExportFailure) error.code else "storage", null, proof)
    }
}
