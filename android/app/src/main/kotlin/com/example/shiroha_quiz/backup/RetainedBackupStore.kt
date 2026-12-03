package com.example.shiroha_quiz.backup

import java.io.File
import java.io.FileOutputStream
import java.nio.channels.FileChannel
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.nio.file.StandardOpenOption
import java.security.MessageDigest
import java.util.UUID

internal val exportUuid = Regex("[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}")
internal val finalBackupName = Regex("shiroha_backup_${exportUuid.pattern}( \\([0-9]+\\))?\\.shiroha")

internal data class RetainedBackup(val id: String, val file: File, val state: String, val name: String? = null) {
    fun projection() = mapOf("id" to id, "state" to state, "name" to name)
}

/** Private, installation/profile-local delivery copies. The archive is immutable.
 * Only the small state record is replaced. Unknown records never authorize delivery.
 */
internal class RetainedBackupStore(private val root: File, private val syncDirectory: (File) -> Unit = {}) {
    // The normal Android application has a single process. This also serializes
    // overlapping Activity/engine instances during replacement.
    private companion object {
        val lock = Any()
        val held = mutableMapOf<File, String>()
        val openedRoots = mutableSetOf<File>()
        val temporaryArchive = Regex("${exportUuid.pattern}\\.shiroha\\.${exportUuid.pattern}\\.tmp")
    }

    private fun stateFile(id: String) = File(root, "$id.state")

    private fun read(id: String): RetainedBackup {
        if (!exportUuid.matches(id)) throw ExportFailure("storage")
        val file = File(root, "$id.shiroha")
        val record = stateFile(id)
        if (!record.exists()) return RetainedBackup(id, file, "generated")
        if (!record.isFile || record.length() !in 1..160) throw ExportFailure("storage")
        val text = record.readText()
        if (text.startsWith("attempt:") && exportUuid.matches(text.removePrefix("attempt:"))) {
            return RetainedBackup(id, file, "unconfirmed")
        }
        val name = text.removePrefix("confirmed:")
        if (text.startsWith("confirmed:") && finalBackupName.matches(name)) {
            return RetainedBackup(id, file, "confirmed", name)
        }
        throw ExportFailure("storage")
    }

    private fun packages(): List<RetainedBackup> {
        // Once per application process, before this profile can launch a B0
        // writer. The normal single-process Activity owns this private root.
        // A completed archive without a seal is still recoverable.
        val firstAccess = openedRoots.add(root)
        if (!root.exists()) return emptyList()
        val entries = root.listFiles() ?: throw ExportFailure("storage")
        if (firstAccess) {
            entries.filter { it.isFile && (temporaryArchive.matches(it.name) ||
                Regex("record-[0-9]+\\.tmp").matches(it.name)) }.forEach { it.delete() }
        }
        return entries
            .filter { it.isFile && it.extension == "shiroha" && exportUuid.matches(it.nameWithoutExtension) }
            .map { read(it.nameWithoutExtension) }
            .sortedWith(compareBy<RetainedBackup> {
                when (it.state) { "unconfirmed" -> 0; "generated" -> 1; else -> 2 }
            }.thenByDescending { it.file.lastModified() }.thenBy { it.id })
    }

    fun latest(): RetainedBackup? = synchronized(lock) { packages().firstOrNull() }

    fun reserve(requested: String?, token: String): RetainedBackup = synchronized(lock) {
        if (!exportUuid.matches(token)) throw ExportFailure("storage")
        val selected = if (requested != null) {
            read(requested).also { if (!it.file.isFile) throw ExportFailure("storage") }
        } else {
            packages().firstOrNull { it.state != "confirmed" } ?: run {
                if (!root.isDirectory) {
                    if (!root.mkdirs()) throw ExportFailure("storage")
                    syncDirectory(root.parentFile!!)
                    syncDirectory(root.parentFile!!.parentFile!!)
                }
                if (held.keys.any { it.parentFile == root && !it.exists() }) throw ExportFailure("busy")
                read(UUID.randomUUID().toString())
            }
        }
        if (held.containsKey(selected.file)) throw ExportFailure("busy")
        held[selected.file] = token
        selected
    }

    fun release(backup: RetainedBackup, token: String): Unit = synchronized(lock) {
        if (held[backup.file] == token) held.remove(backup.file)
    }

    private fun record(target: File, value: String) {
        val temp = File.createTempFile("record-", ".tmp", root)
        try {
            FileOutputStream(temp).use { it.write(value.toByteArray(Charsets.US_ASCII)); it.fd.sync() }
            Files.move(temp.toPath(), target.toPath(),
                StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING)
            syncDirectory(root)
        } finally { temp.delete() }
    }

    private fun sealFile(id: String) = File(root, "$id.sha256")
    fun hasSeal(id: String) = sealFile(id).isFile

    fun seal(backup: RetainedBackup) {
        FileChannel.open(backup.file.toPath(), StandardOpenOption.WRITE).use { it.force(true) }
        val hash = MessageDigest.getInstance("SHA-256")
        backup.file.inputStream().use { input ->
            val buffer = ByteArray(64 * 1024)
            while (true) {
                val count = input.read(buffer)
                if (count < 0) break
                hash.update(buffer, 0, count)
            }
        }
        val measured = hash.digest().joinToString("") { "%02x".format(it) }
        synchronized(lock) {
            if (hasSeal(backup.id)) { if (digest(backup.id) != measured) throw ExportFailure("integrity") }
            else record(sealFile(backup.id), measured)
        }
    }

    fun digest(id: String): String {
        val seal = sealFile(id)
        if (!seal.isFile || seal.length() != 64L) throw ExportFailure("integrity")
        return seal.readText().also { if (!Regex("[0-9a-f]{64}").matches(it)) throw ExportFailure("integrity") }
    }

    fun startAttempt(id: String, token: String) = synchronized(lock) {
        val file = read(id).file
        if (held[file] != token) throw ExportFailure("canceled")
        if (!file.isFile) throw ExportFailure("storage")
        record(stateFile(id), "attempt:$token")
    }

    fun confirm(id: String, token: String, name: String): RetainedBackup = synchronized(lock) {
        val file = read(id).file
        if (!finalBackupName.matches(name) || held[file] != token || !file.isFile ||
            stateFile(id).readText() != "attempt:$token") throw ExportFailure("unconfirmed")
        record(stateFile(id), "confirmed:$name")
        read(id)
    }

    // Only a later explicitly generated, complete archive can retire older
    // confirmed copies. Never remove a generated or uncertain delivery.
    fun retireConfirmedAfterGeneration(id: String) = synchronized(lock) {
        if (!read(id).file.isFile) throw ExportFailure("storage")
        packages().filter { it.id != id && it.state == "confirmed" && !held.containsKey(it.file) }.forEach {
            if (it.file.delete()) { stateFile(it.id).delete(); sealFile(it.id).delete() }
        }
    }
}
