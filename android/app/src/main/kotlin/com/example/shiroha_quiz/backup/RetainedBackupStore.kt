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

internal data class RetainedBackup(val id: String, val file: File, val state: String, val name: String? = null,
    val replaces: String? = null) {
    val candidate: File get() = File(file.parentFile, "$id.building")
    fun projection() = mapOf("id" to id, "state" to state, "name" to name, "createdAt" to file.lastModified())
}

/** One native reservation, including its provisional slot before reserve replies. */
internal open class BackupReservation(val token: String, val profile: String, val packages: RetainedBackupStore) {
    val lease = BackupExportLease()
    var closing = false
        private set
    @Volatile private var released = false // written only on the serial I/O worker

    fun drain(io: BackupIoQueue, withdraw: () -> Unit, settled: () -> Unit) {
        io.revokeAndDrain({
            if (!closing) {
                closing = true
                lease.cancel()
                withdraw()
            }
        }) {
            // A concurrent close and a failed reserve can both join this
            // fence. Only this operation releases its private claims, once.
            if (!released) {
                packages.release(token)
                released = true
            }
            settled()
        }
    }

    fun settledReserveProof(): Map<String, String> {
        check(released)
        return mapOf("token" to token, "profile" to profile, "reserve" to "settled")
    }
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
    private val replacement get() = File(root, "replacement")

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
        settleReplacement()
        val entries = root.listFiles() ?: throw ExportFailure("storage")
        if (firstAccess) {
            entries.filter { it.isFile && (temporaryArchive.matches(it.name) ||
                Regex("${exportUuid.pattern}\\.building(\\.${exportUuid.pattern}\\.tmp)?").matches(it.name) ||
                Regex("record-[0-9]+\\.tmp").matches(it.name)) }.forEach { it.delete() }
            entries.filter { it.extension == "sha256" && exportUuid.matches(it.nameWithoutExtension) &&
                !File(root, "${it.nameWithoutExtension}.shiroha").exists() }.forEach { it.delete() }
        }
        return entries
            .filter { it.isFile && it.extension == "shiroha" && exportUuid.matches(it.nameWithoutExtension) }
            .map { read(it.nameWithoutExtension) }
            .sortedWith(compareByDescending<RetainedBackup> { it.file.lastModified() }.thenBy { it.id })
    }

    fun list(): List<RetainedBackup> = synchronized(lock) { packages() }

    fun reserve(requested: String?, token: String, replace: String? = null): RetainedBackup = synchronized(lock) {
        if (!exportUuid.matches(token)) throw ExportFailure("storage")
        val current = packages()
        val selected = if (requested != null) {
            if (replace != null) throw ExportFailure("storage")
            current.singleOrNull { it.id == requested } ?: throw ExportFailure("storage")
        } else {
            if (held.keys.any { it.parentFile == root && !it.exists() }) throw ExportFailure("busy")
            if (current.size >= 2 && replace == null) throw ExportFailure("retentionFull")
            if (replace != null && (current.size < 2 || current.none { it.id == replace })) {
                throw ExportFailure("retentionFull")
            }
            if (!root.isDirectory) {
                if (!root.mkdirs()) throw ExportFailure("storage")
                syncDirectory(root.parentFile!!)
                syncDirectory(root.parentFile!!.parentFile!!)
            }
            read(UUID.randomUUID().toString()).copy(replaces = replace)
        }
        if (held.containsKey(selected.file)) throw ExportFailure("busy")
        if (replace != null) {
            val old = read(replace).file
            if (held.containsKey(old)) throw ExportFailure("busy")
            held[old] = token
        }
        held[selected.file] = token
        selected
    }

    fun release(token: String): Unit = synchronized(lock) {
        held.filter { it.key.parentFile == root && it.value == token && !it.key.exists() }.keys.forEach { file ->
            File(root, "${file.nameWithoutExtension}.building").delete()
            sealFile(file.nameWithoutExtension).delete()
        }
        held.entries.removeAll { it.key.parentFile == root && it.value == token }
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

    private fun fileDigest(source: File): String {
        val hash = MessageDigest.getInstance("SHA-256")
        source.inputStream().use { input ->
            val buffer = ByteArray(64 * 1024)
            while (true) {
                val count = input.read(buffer)
                if (count < 0) break
                hash.update(buffer, 0, count)
            }
        }
        return hash.digest().joinToString("") { "%02x".format(it) }
    }

    fun seal(backup: RetainedBackup, token: String, fresh: Boolean, admit: () -> Unit) {
        val source = if (fresh) backup.candidate else backup.file
        FileChannel.open(source.toPath(), StandardOpenOption.WRITE).use { it.force(true) }
        val measured = fileDigest(source)
        synchronized(lock) {
            if (held[backup.file] != token || (backup.replaces != null && held[read(backup.replaces).file] != token)) {
                throw ExportFailure("canceled")
            }
            admit()
            if (hasSeal(backup.id)) { if (digest(backup.id) != measured) throw ExportFailure("integrity") }
            else record(sealFile(backup.id), measured)
            if (fresh) {
                if (backup.file.exists()) throw ExportFailure("storage")
                backup.replaces?.let { record(replacement, "${backup.id} $it") }
                Files.move(source.toPath(), backup.file.toPath(), StandardCopyOption.ATOMIC_MOVE)
                syncDirectory(root)
                settleReplacement(justSealed = backup.id)
            }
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

    // The selected old archive remains authoritative until the sealed new
    // archive is atomically named. Only this exact recorded pair may retire.
    private fun settleReplacement(justSealed: String? = null) {
        if (!replacement.exists()) return
        if (replacement.length() != 73L) throw ExportFailure("storage")
        val ids = replacement.readText().split(' ')
        if (ids.size != 2 || ids[0] == ids[1] || ids.any { !exportUuid.matches(it) }) throw ExportFailure("storage")
        val newFile = File(root, "${ids[0]}.shiroha")
        val old = File(root, "${ids[1]}.shiroha")
        if (newFile.isFile) {
            val sealed = if (justSealed == ids[0]) true else {
                val expected = try { digest(ids[0]) } catch (_: ExportFailure) { null }
                expected != null && fileDigest(newFile) == expected
            }
            if (sealed) {
                syncDirectory(root)
                if (old.exists() && !old.delete()) throw ExportFailure("storage")
                stateFile(ids[1]).delete()
                sealFile(ids[1]).delete()
            } else {
                // The interrupted replacement cannot retire a still-usable
                // prior generation. Withdraw only its own invalid candidate.
                if (!old.isFile) throw ExportFailure("integrity")
                val candidate = File(root, "${ids[0]}.building")
                if (candidate.exists()) throw ExportFailure("storage")
                Files.move(newFile.toPath(), candidate.toPath(), StandardCopyOption.ATOMIC_MOVE)
                syncDirectory(root)
                candidate.delete()
                sealFile(ids[0]).delete()
            }
            syncDirectory(root)
        } else if (!old.isFile) throw ExportFailure("storage")
        if (!replacement.delete()) throw ExportFailure("storage")
        syncDirectory(root)
    }
}
