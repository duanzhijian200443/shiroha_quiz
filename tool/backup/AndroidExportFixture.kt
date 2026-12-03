package com.example.shiroha_quiz.backup

import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.nio.file.Files

private class MemoryStore(private val fault: String = "") : PendingBackupStore {
    override val directory = BackupDirectory("Documents/Selected/", 34)
    var row: BackupRow? = null
    var payload = ByteArray(0)
    var wrote = false
    var updates = 0
    var deletes = 0
    var selections = 0
    var beforeUpdate: () -> Unit = {}
    val previous = linkedMapOf("existing.shiroha" to "old")
    var finalName = ""

    override fun verifySelection() {
        if (++selections == 2) {
            beforeUpdate()
            if (fault == "lostGrant") throw ExportFailure("unsupportedDirectory")
        }
    }
    override fun insertPending(name: String): Long {
        check(name.endsWith(".part") && !name.contains(".shiroha"))
        row = BackupRow(
            if (fault == "parent") directory.copy(parentId = 35)
            else if (fault == "path") directory.copy(path = "Documents/Other/") else directory,
            if (fault == "volume") "external_sdcard" else "external_primary",
            fault != "owner", true, name,
        )
        return 19
    }
    override fun inspect(id: Long): BackupRow? {
        check(id == 19L)
        if (fault == "lostState" && updates > 0) throw IOException()
        return row
    }
    override fun writeAndSync(id: Long, requiredSpace: Long, write: (OutputStream) -> Unit) {
        check(id == 19L && row?.pending == true && requiredSpace > 0)
        if (fault == "space") throw ExportFailure("space")
        wrote = true
        val out = ByteArrayOutputStream()
        write(out)
        payload = out.toByteArray()
        if (fault == "write") throw IOException()
        if (fault == "short") payload = payload.copyOf(payload.size - 1)
        if (fault == "hash") payload[0] = payload[0].inc()
    }
    override fun openRead(id: Long): InputStream = ByteArrayInputStream(payload)
    override fun publish(id: Long, part: String, name: String) {
        check(id == 19L && row?.name == part && selections == 2)
        updates++
        if (fault == "beforeCommit") throw IOException()
        finalName = name
        if (fault == "collision") {
            previous[name] = "unrelated"
            finalName = name.removeSuffix(".shiroha") + " (1).shiroha"
        }
        row = row!!.copy(pending = false, name = finalName)
        if (fault == "lostReply") throw IOException()
    }
    override fun discardPending(id: Long, part: String) {
        check(id == 19L)
        deletes++
        if (row?.owned == true && row?.pending == true && row?.name == part) row = null
    }
}

private fun rejects(code: String, run: () -> Unit) {
    check((runCatching(run).exceptionOrNull() as? ExportFailure)?.code == code)
}

fun main() {
    check(selectedRelativePath("primary:Download/A", 29) == "Download/A/")
    check(selectedRelativePath("primary:Documents", 30) == "Documents/")
    check(selectedRelativePath("primary:Documents/学习资料/B", 36) == "Documents/学习资料/B/")
    rejects("unsupportedPlatform") { selectedRelativePath("primary:Download/A", 28) }
    rejects("unsupportedDirectory") { selectedRelativePath("primary:Documents/A", 29) }
    for (id in listOf("primary:Download", "secondary:Download/A", "primary:Pictures",
        "primary:Documents/../Download", "primary:Documents//A", "primary:Documents/A\\B")) {
        rejects("unsupportedDirectory") { selectedRelativePath(id, 30) }
    }
    val source = Files.createTempFile("b0-fixture-", ".tmp").toFile()
    try {
        val bytes = ByteArray(155_311) { (it * 3).toByte() }
        source.writeBytes(bytes)
        fun run(store: MemoryStore, lease: BackupExportLease = BackupExportLease()) =
            publishBackup(source, source.length(), source.length() + 512L * 1024 * 1024, store, lease)
        for (fault in listOf("", "collision", "lostReply")) {
            val store = MemoryStore(fault)
            check(run(store) == store.finalName)
            check(store.finalName.endsWith(".shiroha") && store.row?.pending == false)
            check(store.payload.contentEquals(bytes) && store.updates == 1 && store.deletes == 0)
            check(store.previous["existing.shiroha"] == "old")
            if (fault == "collision") {
                check(store.previous.size == 2 && store.finalName.endsWith(" (1).shiroha"))
                check(store.finalName !in store.previous)
            }
        }
        for (fault in listOf("parent", "volume", "path", "owner")) {
            val store = MemoryStore(fault)
            rejects("unsupportedDirectory") { run(store) }
            check(!store.wrote && store.updates == 0)
            if (fault == "owner") check(store.row?.owned == false) else check(store.row == null)
        }
        for ((fault, code) in mapOf("short" to "integrity", "hash" to "integrity",
            "space" to "space", "lostGrant" to "unsupportedDirectory", "beforeCommit" to "storage")) {
            val store = MemoryStore(fault)
            rejects(code) { run(store) }
            check(store.row == null && store.previous["existing.shiroha"] == "old")
            check(store.updates == if (fault == "beforeCommit") 1 else 0)
        }
        val writeFailure = MemoryStore("write")
        check(runCatching { run(writeFailure) }.exceptionOrNull() is IOException)
        check(writeFailure.row == null && writeFailure.updates == 0)
        val cancelled = MemoryStore()
        val lease = BackupExportLease()
        cancelled.beforeUpdate = lease::cancel
        rejects("canceled") { run(cancelled, lease) }
        check(cancelled.row == null && cancelled.updates == 0)
        val unknown = MemoryStore("lostState")
        rejects("unconfirmed") { run(unknown) }
        check(unknown.row?.pending == false && unknown.deletes == 0)
    } finally {
        source.delete()
    }
    println("PASS Android backup publication JVM fixture")
}
