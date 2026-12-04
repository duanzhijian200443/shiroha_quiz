package com.example.shiroha_quiz.backup

import java.io.File
import java.io.InputStream
import java.io.OutputStream
import java.security.MessageDigest
import java.util.UUID
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

internal class ExportFailure(val code: String) : Exception()

/** An operation is revoked at admission. Its drain receipt is emitted by the
 * same serial worker after all previously submitted native I/O. */
internal class BackupIoQueue {
    private val worker = Executors.newSingleThreadExecutor { task ->
        Thread(task, "b0-directory-export").apply { isDaemon = true }
    }
    fun execute(work: () -> Unit) { worker.execute(work) }
    fun revokeAndDrain(revoke: () -> Unit, settled: () -> Unit) {
        revoke()
        execute(settled)
    }
}

internal fun selectedRelativePath(documentId: String, sdk: Int): String {
    if (sdk < 29) throw ExportFailure("unsupportedPlatform")
    if (!documentId.startsWith("primary:")) throw ExportFailure("unsupportedDirectory")
    val path = documentId.removePrefix("primary:")
    val parts = path.split('/')
    if (parts.any { part ->
            part.isEmpty() || part.startsWith('.') || part.endsWith('.') || part.endsWith(' ') ||
                part.any { it < ' ' || it == '\u007f' || it in "<>:\"\\|?*" }
        }) throw ExportFailure("unsupportedDirectory")
    val supported = (parts.first() == "Documents" && sdk >= 30) ||
        (parts.first() == "Download" && parts.size > 1)
    if (!supported) throw ExportFailure("unsupportedDirectory")
    return "$path/"
}

internal data class BackupDirectory(val path: String, val parentId: Long)
internal data class BackupRow(
    val directory: BackupDirectory, val volume: String, val owned: Boolean,
    val pending: Boolean, val name: String,
) {
    fun isAt(target: BackupDirectory) = owned && volume == "external_primary" && directory == target
}

internal interface PendingBackupStore {
    val directory: BackupDirectory
    fun verifySelection()
    fun insertPending(name: String): Long
    fun inspect(id: Long): BackupRow?
    fun writeAndSync(id: Long, requiredSpace: Long, write: (OutputStream) -> Unit)
    fun openRead(id: Long): InputStream
    fun publish(id: Long, part: String, name: String)
    fun verifyFinalDocument(id: Long, name: String)
    fun openFinalDocument(id: Long, name: String): InputStream
}

internal class BackupExportLease {
    private val active = AtomicBoolean(true)
    fun cancel() { active.set(false) }
    fun check() { if (!active.get()) throw ExportFailure("canceled") }
    fun claimConfirmation() {
        if (!active.compareAndSet(true, false)) throw ExportFailure("unconfirmed")
    }
}

private fun measure(
    input: InputStream, size: Long, lease: BackupExportLease, output: OutputStream? = null,
): ByteArray {
    val hash = MessageDigest.getInstance("SHA-256")
    val buffer = ByteArray(64 * 1024)
    var bytes = 0L
    while (true) {
        lease.check()
        val count = input.read(buffer)
        if (count < 0) break
        if (count == 0 || count > size - bytes) throw ExportFailure("integrity")
        output?.write(buffer, 0, count)
        hash.update(buffer, 0, count)
        bytes += count
    }
    if (bytes != size) throw ExportFailure("integrity")
    return hash.digest()
}

internal fun publishBackup(
    source: File, size: Long, requiredSpace: Long, store: PendingBackupStore,
    lease: BackupExportLease, sealedDigest: String, startAttempt: () -> Unit,
): String {
    if (!source.isFile || size <= 0 || source.length() != size || requiredSpace < size) {
        throw ExportFailure("integrity")
    }
    lease.check()
    val sourceDigest = source.inputStream().use { measure(it, size, lease) }
    if (sourceDigest.joinToString("") { "%02x".format(it) } != sealedDigest) throw ExportFailure("integrity")
    store.verifySelection()
    val part = "shiroha-${UUID.randomUUID()}.part"
    // Persist uncertainty before the first externally observable mutation.
    // Even an insert/update that throws can have affected the filesystem.
    startAttempt()
    try {
        lease.check()
        val id = store.insertPending(part)
        fun checkPending() {
            val row = store.inspect(id)
            if (row == null || !row.isAt(store.directory) || !row.pending || row.name != part) {
                throw ExportFailure("unconfirmed")
            }
        }
        checkPending()
        var expected: ByteArray? = null
        store.writeAndSync(id, requiredSpace) { output ->
            expected = source.inputStream().use { measure(it, size, lease, output) }
        }
        val actual = store.openRead(id).use { measure(it, size, lease) }
        if (!MessageDigest.isEqual(expected, sourceDigest) || !MessageDigest.isEqual(actual, sourceDigest)) {
            throw ExportFailure("integrity")
        }
        store.verifySelection()
        checkPending()
        val stem = "shiroha_backup_${UUID.randomUUID()}"
        lease.check()
        store.publish(id, part, "$stem.shiroha")
        lease.check()
        val row = store.inspect(id) ?: throw ExportFailure("unconfirmed")
        if (!row.isAt(store.directory) || row.pending ||
            !Regex("${Regex.escape(stem)}( \\([0-9]+\\))?\\.shiroha").matches(row.name)) {
            throw ExportFailure("unconfirmed")
        }
        store.verifySelection()
        store.verifyFinalDocument(id, row.name)
        val delivered = store.openFinalDocument(id, row.name).use { measure(it, size, lease) }
        if (!MessageDigest.isEqual(sourceDigest, delivered)) throw ExportFailure("unconfirmed")
        store.verifySelection()
        store.verifyFinalDocument(id, row.name)
        if (store.inspect(id) != row) throw ExportFailure("unconfirmed")
        lease.check()
        return row.name
    } catch (_: Exception) {
        // Q/R can rename the filesystem entry before updating its MediaStore
        // row. Neither a stale pending row nor a lost reply authorizes deletion.
        throw ExportFailure("unconfirmed")
    }
}
