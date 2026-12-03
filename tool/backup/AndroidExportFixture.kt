package com.example.shiroha_quiz.backup

import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.nio.file.Files
import java.security.MessageDigest
import java.util.UUID
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

private class MemoryStore(private val fault: String = "", private val cancel: () -> Unit = {},
    sdk: Int = 30, private val rowId: Long = 19,
    val documents: MutableMap<String, ByteArray> = mutableMapOf("existing.shiroha" to "old".toByteArray()),
) : PendingBackupStore {
    override val directory = BackupDirectory(
        selectedRelativePath(if (sdk == 29) "primary:Download/Selected" else "primary:Documents/Selected", sdk), 34)
    var row: BackupRow? = null
    var pendingBytes = ByteArray(0)
    var writes = 0
    var updates = 0
    var finalReads = 0
    var parentChecks = 0
    var finalName = ""
    override fun verifySelection() {
        parentChecks++
        if (fault == "lostGrant" && parentChecks == 2) throw IOException()
    }
    override fun insertPending(name: String): Long {
        check(name.endsWith(".part") && !name.contains(".shiroha"))
        row = BackupRow(
            when (fault) {
                "parent" -> directory.copy(parentId = 35)
                "path" -> directory.copy(path = "Documents/Other/")
                else -> directory
            },
            if (fault == "volume") "external_sdcard" else "external_primary",
            fault != "owner", true, name,
        )
        return rowId
    }
    override fun inspect(id: Long): BackupRow? {
        check(id == rowId)
        if (fault == "lostState" && updates > 0) throw IOException()
        return row
    }
    override fun writeAndSync(id: Long, requiredSpace: Long, write: (OutputStream) -> Unit) {
        check(id == rowId && row?.pending == true && requiredSpace > 0)
        if (fault == "space") throw ExportFailure("space")
        writes++
        val out = ByteArrayOutputStream()
        write(out)
        pendingBytes = out.toByteArray()
        if (fault == "write") throw IOException()
        if (fault == "short") pendingBytes = pendingBytes.copyOf(pendingBytes.size - 1)
        if (fault == "hash") pendingBytes[0] = pendingBytes[0].inc()
    }
    override fun openRead(id: Long): InputStream = ByteArrayInputStream(pendingBytes)
    override fun publish(id: Long, part: String, name: String) {
        check(id == rowId && row?.name == part && parentChecks == 2)
        updates++
        if (fault == "beforeCommit") throw IOException()
        finalName = name
        if (fault == "collision") {
            documents[name] = "unrelated".toByteArray()
            finalName = name.removeSuffix(".shiroha") + " (1).shiroha"
        }
        // The filesystem rename and the MediaStore row update are distinct.
        if (fault == "modifiedAfterPendingRead") pendingBytes[0] = pendingBytes[0].inc()
        documents[finalName] = pendingBytes.copyOf()
        if (fault == "renameBeforeRow") throw IOException()
        row = row!!.copy(pending = false, name = finalName)
        if (fault == "lostReply") throw IOException()
        if (fault == "modifiedAfterPublish") documents[finalName]!![0] = pendingBytes[0].inc()
        if (fault == "finalShort") documents[finalName] = pendingBytes.copyOf(2)
        if (fault == "canceledAfterUpdate") cancel()
    }
    override fun verifyFinalDocument(id: Long, name: String) {
        require(id == rowId && name == finalName && documents.containsKey(name))
        if (fault == "wrongFinalId") throw IOException()
    }
    override fun openFinalDocument(id: Long, name: String): InputStream {
        finalReads++
        return ByteArrayInputStream(documents.getValue(name))
    }
}

private fun reject(code: String, run: () -> Unit) {
    check((runCatching(run).exceptionOrNull() as? ExportFailure)?.code == code)
}

private fun interruptedReplacement(published: Boolean, corrupt: Boolean = false) {
    val root = Files.createTempDirectory("b0-private-switch-").toFile()
    try {
        val old = UUID.randomUUID().toString()
        val keep = UUID.randomUUID().toString()
        val fresh = UUID.randomUUID().toString()
        root.resolve("$old.shiroha").writeText("old")
        root.resolve("$keep.shiroha").writeText("keep")
        val bytes = "new verified package".toByteArray()
        val sha = MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }
        root.resolve("$fresh.sha256").writeText(sha)
        val newFile = root.resolve(if (published) "$fresh.shiroha" else "$fresh.building")
        newFile.writeBytes(if (corrupt) "corrupt".toByteArray() else bytes)
        root.resolve("replacement").writeText("$fresh $old")
        val recovered = RetainedBackupStore(root)
        if (corrupt) {
            check(recovered.list().map { it.id }.toSet() == setOf(old, keep))
            val token = UUID.randomUUID().toString()
            check(recovered.reserve(old, token).file.readText() == "old")
            recovered.release(token)
            check(root.resolve("$old.shiroha").readText() == "old")
        } else {
            val ids = recovered.list().map { it.id }.toSet()
            check(ids == if (published) setOf(fresh, keep) else setOf(old, keep))
            check(!root.resolve("replacement").exists())
        }
        check(root.resolve("$keep.shiroha").readText() == "keep")
    } finally { root.listFiles()?.forEach { it.delete() }; root.delete() }
}

private fun rejectedReservation(store: RetainedBackupStore, occupied: RetainedBackup, free: RetainedBackup) {
    val io = BackupIoQueue()
    val token = UUID.randomUUID().toString()
    val other = UUID.randomUUID().toString()
    val slot = BackupReservation(token, "development", store)
    store.reserve(occupied.id, other)
    val entered = CountDownLatch(1)
    val exit = CountDownLatch(1)
    io.execute {
        reject("retentionFull") { store.reserve(null, token) }
        entered.countDown()
        check(exit.await(5, TimeUnit.SECONDS))
    }
    check(entered.await(5, TimeUnit.SECONDS))
    val joined = CountDownLatch(2)
    var withdrawn = 0
    repeat(2) {
        slot.drain(io, { withdrawn++ }) {
            check(slot.settledReserveProof() == mapOf("token" to token, "profile" to "development", "reserve" to "settled"))
            joined.countDown()
        }
    }
    check(withdrawn == 1 && joined.count == 2L)
    check(runCatching(slot::settledReserveProof).isFailure)
    reject("canceled", slot.lease::check)
    exit.countDown()
    check(joined.await(5, TimeUnit.SECONDS))
    reject("busy") { store.reserve(occupied.id, token) }
    store.reserve(free.id, token)
    // A late join for this old object cannot release a newer private claim.
    val late = CountDownLatch(1)
    slot.drain(io, { error("already withdrawn") }, late::countDown)
    check(late.await(5, TimeUnit.SECONDS))
    reject("busy") { store.reserve(free.id, other) }
    store.release(token)
    store.release(other)
}

fun main() {
    interruptedReplacement(false)
    interruptedReplacement(true)
    interruptedReplacement(true, corrupt = true)
    check(selectedRelativePath("primary:Download/A", 29) == "Download/A/")
    check(selectedRelativePath("primary:Documents", 30) == "Documents/")
    check(selectedRelativePath("primary:Documents/学习资料/B", 36) == "Documents/学习资料/B/")
    reject("unsupportedPlatform") { selectedRelativePath("primary:Download/A", 28) }
    reject("unsupportedDirectory") { selectedRelativePath("primary:Documents/A", 29) }
    for (id in listOf("primary:Download", "secondary:Download/A", "primary:Pictures",
        "primary:Documents/../Download", "primary:Documents//A", "primary:Documents/A\\B")) {
        reject("unsupportedDirectory") { selectedRelativePath(id, 30) }
    }
    val root = Files.createTempDirectory("b0-retained-jvm-").toFile()
    try {
        val retained = RetainedBackupStore(root)
        val token = UUID.randomUUID().toString()
        val partial = root.resolve("$token.shiroha.${UUID.randomUUID()}.tmp").also { it.writeText("partial") }
        val foreign = root.resolve("other.tmp").also { it.writeText("other") }
        val original = retained.reserve(null, token)
        check(!partial.exists() && foreign.exists())
        val source = original.file
        val bytes = ByteArray(155_311) { (it * 3).toByte() }
        original.candidate.writeBytes(bytes)
        retained.seal(original, token, true) {}
        retained.release(token)
        check(RetainedBackupStore(root).list().single().state == "generated")
        val second = retained.reserve(null, token)
        check(second.id != original.id)
        second.candidate.writeText("new live snapshot")
        retained.seal(second, token, true) {}
        retained.release(token)
        check(retained.list().size == 2 && source.readBytes().contentEquals(bytes))
        reject("retentionFull") { retained.reserve(null, token) }
        rejectedReservation(retained, original, second)
        val digest = retained.digest(original.id)
        fun run(store: MemoryStore, lease: BackupExportLease = BackupExportLease()): String {
            retained.reserve(original.id, token)
            try {
                return publishBackup(source, source.length(), source.length() + 512L * 1024 * 1024,
                    store, lease, digest) { retained.startAttempt(original.id, token) }
            } finally { retained.release(token) }
        }

        for (fault in listOf("parent", "volume", "path", "owner", "short", "hash", "space", "write",
            "lostGrant", "beforeCommit", "renameBeforeRow", "lostReply", "modifiedAfterPendingRead", "modifiedAfterPublish",
            "finalShort", "wrongFinalId", "lostState", "canceledAfterUpdate")) {
            val lease = BackupExportLease()
            val store = MemoryStore(fault, lease::cancel)
            reject("unconfirmed") { run(store, lease) }
            val resumed = RetainedBackupStore(root)
            val saved = resumed.reserve(original.id, token)
            check(saved.id == original.id && saved.state == "unconfirmed" && saved.file.readBytes().contentEquals(bytes))
            resumed.release(token)
            check(String(store.documents.getValue("existing.shiroha")) == "old")
            if (fault in setOf("parent", "path", "volume", "owner")) check(store.writes == 0)
            if (fault == "renameBeforeRow") check(store.row?.pending == true && store.finalName in store.documents)
            if (fault == "lostReply") check(store.row?.pending == false && store.finalName in store.documents)
            if (fault == "modifiedAfterPendingRead" || fault == "finalShort") check(store.finalReads == 1)
        }
        for (sdk in listOf(29, 30)) {
            val changed = MemoryStore("modifiedAfterPendingRead", sdk = sdk)
            reject("unconfirmed") { run(changed) }
            check(changed.finalReads == 1 && !changed.documents.getValue(changed.finalName).contentEquals(bytes))
            val staleRow = MemoryStore("renameBeforeRow", sdk = sdk)
            reject("unconfirmed") { run(staleRow) }
            check(staleRow.row?.pending == true && staleRow.documents.getValue(staleRow.finalName).contentEquals(bytes))
        }

        val older = MemoryStore("renameBeforeRow")
        reject("unconfirmed") { run(older) }
        val oldName = older.finalName
        val olderBytes = older.documents.getValue(oldName).copyOf()
        val freshAttempt = MemoryStore(rowId = 20, documents = older.documents)
        val newName = run(freshAttempt)
        check(oldName != newName && oldName.endsWith(".shiroha"))
        check(older.documents.getValue(oldName).contentEquals(olderBytes))
        check(older.documents.getValue(newName).contentEquals(bytes))
        check(older.documents.size == 3 && String(older.documents.getValue("existing.shiroha")) == "old")

        val canceled = BackupExportLease().also { it.cancel() }
        val untouched = MemoryStore()
        reject("canceled") { run(untouched, canceled) }
        check(untouched.row == null)
        val wrongSource = bytes.copyOf().apply { this[0] = this[0].inc() }
        source.writeBytes(wrongSource)
        reject("integrity") { run(untouched) }
        check(untouched.row == null)
        source.writeBytes(bytes)

        val store = MemoryStore("collision")
        val delivered = run(store)
        check(delivered == store.finalName && delivered.endsWith(" (1).shiroha") && store.finalReads == 1)
        check(store.documents.getValue(delivered).contentEquals(bytes))
        check(store.documents.size == 3 && store.documents.values.any { String(it) == "unrelated" })
        check(retained.list().single { it.id == original.id }.state == "unconfirmed")
        val failed = retained.reserve(null, token, replace = second.id)
        check(runCatching { retained.seal(failed, token, true) {} }.isFailure)
        retained.release(token)
        val cancelledReplace = retained.reserve(null, token, replace = second.id)
        cancelledReplace.candidate.writeText("not committed")
        reject("canceled") { retained.seal(cancelledReplace, token, true) { throw ExportFailure("canceled") } }
        retained.release(token)
        check(RetainedBackupStore(root).list().map { it.id }.toSet() == setOf(original.id, second.id))
        check(source.readBytes().contentEquals(bytes) && second.file.readText() == "new live snapshot")

        val replacement = retained.reserve(null, token, replace = second.id)
        replacement.candidate.writeText("third live snapshot")
        retained.seal(replacement, token, true) {}
        retained.release(token)
        check(!second.file.exists())
        check(retained.list().map { it.id }.toSet() == setOf(original.id, replacement.id))
        check(replacement.file.readText() == "third live snapshot" && source.readBytes().contentEquals(bytes))
        retained.reserve(original.id, token)
        reject("unconfirmed") { retained.confirm(original.id, UUID.randomUUID().toString(), delivered) }
        retained.confirm(original.id, token, delivered)
        retained.release(token)
        check(RetainedBackupStore(root).list().single { it.id == original.id }.name == delivered)

        val io = BackupIoQueue()
        val lease = BackupExportLease()
        val entered = CountDownLatch(1)
        val allowExit = CountDownLatch(1)
        val completed = CountDownLatch(1)
        val drained = CountDownLatch(1)
        io.execute {
            entered.countDown()
            check(allowExit.await(5, TimeUnit.SECONDS))
            reject("canceled") { lease.check() }
            completed.countDown()
        }
        check(entered.await(5, TimeUnit.SECONDS))
        io.revokeAndDrain(lease::cancel) { check(completed.count == 0L); drained.countDown() }
        check(drained.count == 1L)
        allowExit.countDown()
        check(drained.await(5, TimeUnit.SECONDS))
    } finally {
        root.listFiles()?.forEach { it.delete() }
        root.delete()
    }
    println("PASS B0 two retained generations, checked replacement, provisional reservation settlement, serial drain, final bytes and Q/R ambiguity")
}
