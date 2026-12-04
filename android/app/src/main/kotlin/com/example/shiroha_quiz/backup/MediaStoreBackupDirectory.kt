package com.example.shiroha_quiz.backup

import android.content.ContentResolver
import android.content.ContentUris
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.content.pm.ApplicationInfo
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.ParcelFileDescriptor
import android.os.Process
import android.provider.DocumentsContract
import android.provider.DocumentsContract.Document
import android.provider.MediaStore
import android.provider.MediaStore.Files.FileColumns
import android.provider.MediaStore.MediaColumns
import android.system.Os
import java.io.InputStream
import java.io.OutputStream
import java.util.concurrent.TimeUnit

private const val AUTHORITY = "com.android.externalstorage.documents"
internal const val DIRECTORY_GRANTS =
    Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION

internal class MediaStoreBackupDirectory private constructor(
    private val context: Context, private val tree: Uri, override val directory: BackupDirectory,
) : PendingBackupStore {
    companion object {
        fun select(context: Context, tree: Uri): MediaStoreBackupDirectory =
            MediaStoreBackupDirectory(context, tree, resolve(context, tree))

        private fun resolve(context: Context, tree: Uri): BackupDirectory {
            try {
                if (tree.scheme != ContentResolver.SCHEME_CONTENT || tree.authority != AUTHORITY ||
                    !DocumentsContract.isTreeUri(tree)) throw ExportFailure("unsupportedDirectory")
                val id = DocumentsContract.getTreeDocumentId(tree)
                val path = selectedRelativePath(id, Build.VERSION.SDK_INT)
                val provider = context.packageManager.resolveContentProvider(AUTHORITY, 0)
                if (provider == null || provider.applicationInfo.flags and ApplicationInfo.FLAG_SYSTEM == 0 ||
                    tree != DocumentsContract.buildTreeDocumentUri(AUTHORITY, id) ||
                    context.checkUriPermission(tree, Process.myPid(), Process.myUid(), DIRECTORY_GRANTS)
                    != PackageManager.PERMISSION_GRANTED) throw ExportFailure("unsupportedDirectory")
                val document = DocumentsContract.buildDocumentUriUsingTree(tree, id)
                val columns = arrayOf(Document.COLUMN_DOCUMENT_ID, Document.COLUMN_MIME_TYPE, Document.COLUMN_FLAGS)
                val writable = context.contentResolver.query(document, columns, null, null, null)?.use {
                    it.moveToFirst() && it.getString(0) == id && it.getString(1) == Document.MIME_TYPE_DIR &&
                        it.getInt(2) and Document.FLAG_DIR_SUPPORTS_CREATE != 0 && !it.moveToNext()
                }
                if (writable != true) throw ExportFailure("unsupportedDirectory")
                val media = MediaStore.getMediaUri(context, document) ?: throw ExportFailure("unsupportedDirectory")
                val parent = ContentUris.parseId(media)
                if (parent <= 0 || media != filesUri(parent)) throw ExportFailure("unsupportedDirectory")
                return BackupDirectory(path, parent)
            } catch (_: Exception) {
                throw ExportFailure("unsupportedDirectory")
            }
        }

        private fun filesUri(id: Long): Uri = ContentUris.withAppendedId(
            MediaStore.Files.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY), id,
        )
    }

    private val resolver = context.contentResolver
    private val collection = if (directory.path.startsWith("Download/")) {
        MediaStore.Downloads.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)
    } else {
        MediaStore.Files.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)
    }
    private val ownPending = "${MediaColumns.IS_PENDING}=1 AND ${MediaColumns.DISPLAY_NAME}=? AND " +
        "${MediaColumns.OWNER_PACKAGE_NAME}=?"

    override fun verifySelection() {
        if (resolve(context, tree) != directory) throw ExportFailure("unsupportedDirectory")
    }

    override fun insertPending(name: String): Long {
        val uri = resolver.insert(collection, ContentValues().apply {
            put(MediaColumns.DISPLAY_NAME, name)
            put(MediaColumns.RELATIVE_PATH, directory.path)
            put(MediaColumns.MIME_TYPE, "application/octet-stream")
            put(MediaColumns.IS_PENDING, 1)
            // Q's PendingSession sets and clears expiry explicitly. R+ derives it.
            if (Build.VERSION.SDK_INT == 29) {
                put(MediaColumns.DATE_EXPIRES, System.currentTimeMillis() / 1000 + TimeUnit.DAYS.toSeconds(1))
            }
        }) ?: throw ExportFailure("storage")
        val id = ContentUris.parseId(uri)
        if (id <= 0 || ContentUris.withAppendedId(collection, id) != uri) throw ExportFailure("storage")
        return id
    }

    // The Files projection includes PARENT on Q as well as R+. Keep using the
    // selected Downloads item URI for the actual rename on Q.
    @Suppress("DEPRECATION")
    override fun inspect(id: Long): BackupRow? {
        val columns = arrayOf(MediaColumns.RELATIVE_PATH, FileColumns.PARENT, MediaColumns.VOLUME_NAME,
            MediaColumns.OWNER_PACKAGE_NAME, MediaColumns.IS_PENDING, MediaColumns.DISPLAY_NAME)
        return resolver.query(MediaStore.setIncludePending(filesUri(id)), columns, null, null, null)?.use {
            if (!it.moveToFirst() || columns.indices.any(it::isNull)) return@use null
            val pending = it.getInt(4)
            if (pending !in 0..1) return@use null
            BackupRow(BackupDirectory(it.getString(0), it.getLong(1)), it.getString(2),
                it.getString(3) == context.packageName, pending == 1, it.getString(5))
        }
    }

    private fun item(id: Long) = ContentUris.withAppendedId(collection, id)

    override fun writeAndSync(id: Long, requiredSpace: Long, write: (OutputStream) -> Unit) {
        val descriptor = resolver.openFileDescriptor(item(id), "rwt") ?: throw ExportFailure("storage")
        ParcelFileDescriptor.AutoCloseOutputStream(descriptor).use { output ->
            val stat = try { Os.fstatvfs(output.fd) } catch (_: Exception) { throw ExportFailure("space") }
            if (stat.f_frsize <= 0 || stat.f_bavail < (requiredSpace - 1) / stat.f_frsize + 1) {
                throw ExportFailure("space")
            }
            write(output)
            output.flush()
            output.fd.sync()
        }
    }

    override fun openRead(id: Long): InputStream =
        resolver.openInputStream(item(id)) ?: throw ExportFailure("storage")

    override fun publish(id: Long, part: String, name: String) {
        val values = ContentValues().apply {
            put(MediaColumns.DISPLAY_NAME, name)
            put(MediaColumns.IS_PENDING, 0)
            if (Build.VERSION.SDK_INT == 29) putNull(MediaColumns.DATE_EXPIRES)
        }
        val where = "$ownPending AND ${MediaColumns.VOLUME_NAME}=? AND ${MediaColumns.RELATIVE_PATH}=?"
        val args = arrayOf(part, context.packageName, MediaStore.VOLUME_EXTERNAL_PRIMARY, directory.path)
        if (resolver.update(item(id), values, where, args) != 1) throw ExportFailure("storage")
    }

    private fun finalDocument(id: Long, name: String): Uri {
        if (!finalBackupName.matches(name)) throw ExportFailure("unconfirmed")
        val childId = DocumentsContract.getTreeDocumentId(tree) + "/" + name
        val document = DocumentsContract.buildDocumentUriUsingTree(tree, childId)
        val info = arrayOf(Document.COLUMN_DOCUMENT_ID, Document.COLUMN_DISPLAY_NAME, Document.COLUMN_MIME_TYPE)
        val exact = resolver.query(document, info, null, null, null)?.use {
            it.moveToFirst() && it.getString(0) == childId && it.getString(1) == name &&
                it.getString(2) != Document.MIME_TYPE_DIR && !it.moveToNext()
        }
        if (exact != true || MediaStore.getMediaUri(context, document) != filesUri(id)) {
            throw ExportFailure("unconfirmed")
        }
        return document
    }

    override fun verifyFinalDocument(id: Long, name: String) { finalDocument(id, name) }

    override fun openFinalDocument(id: Long, name: String): InputStream =
        resolver.openInputStream(finalDocument(id, name)) ?: throw ExportFailure("unconfirmed")
}
