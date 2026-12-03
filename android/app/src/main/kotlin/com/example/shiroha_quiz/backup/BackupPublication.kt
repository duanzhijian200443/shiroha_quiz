package com.example.shiroha_quiz.backup

import java.io.File
import java.io.InputStream
import java.io.OutputStream
import java.security.MessageDigest
import java.util.UUID
import java.util.concurrent.atomic.AtomicBoolean

internal class ExportFailure(val code: String) : Exception()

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
    fun discardPending(id: Long, part: String)
}

/** Cancel wins until the single provider update has been admitted. */
internal class BackupExportLease {
    private val active = AtomicBoolean(true)
    fun cancel() { active.set(false) }
    fun check() { if (!active.get()) throw ExportFailure("canceled") }
    fun beginCommit() {
        if (!active.compareAndSet(true, false)) throw ExportFailure("canceled")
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
    lease: BackupExportLease,
): String {
    if (!source.isFile || size <= 0 || source.length() != size || requiredSpace < size) {
        throw ExportFailure("integrity")
    }
    lease.check()
    store.verifySelection()
    val part = "shiroha-${UUID.randomUUID()}.part"
    val id = store.insertPending(part)
    var discard = true
    fun checkPending() {
        val row = store.inspect(id)
        if (row == null || !row.isAt(store.directory) || !row.pending || row.name != part) {
            throw ExportFailure("unsupportedDirectory")
        }
    }
    try {
        checkPending()
        var expected: ByteArray? = null
        store.writeAndSync(id, requiredSpace) { output ->
            expected = source.inputStream().use { measure(it, size, lease, output) }
        }
        val actual = store.openRead(id).use { measure(it, size, lease) }
        if (!MessageDigest.isEqual(expected, actual)) throw ExportFailure("integrity")
        store.verifySelection()
        checkPending()
        val stem = "shiroha_backup_${UUID.randomUUID()}"
        lease.beginCommit()
        discard = false
        try {
            store.publish(id, part, "$stem.shiroha")
        } catch (_: Exception) {
            // An update may have committed before its reply was lost.
        }
        val row = try { store.inspect(id) } catch (_: Exception) { null }
        if (row != null && row.isAt(store.directory) && !row.pending &&
            Regex("${Regex.escape(stem)}( \\([0-9]+\\))?\\.shiroha").matches(row.name)) {
            return row.name
        }
        if (row != null && row.owned && row.pending && row.name == part) {
            discard = true
            throw ExportFailure("storage")
        }
        throw ExportFailure("unconfirmed")
    } finally {
        if (discard) {
            // The provider predicate also requires this exact name, owner and pending state.
            try { store.discardPending(id, part) } catch (_: Exception) { /* Pending items expire. */ }
        }
    }
}
