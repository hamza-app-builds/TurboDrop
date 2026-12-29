package com.nexo.app

import android.content.ContentProvider
import android.content.ContentValues
import android.database.Cursor
import android.database.MatrixCursor
import android.net.Uri
import android.os.ParcelFileDescriptor
import android.provider.OpenableColumns
import java.io.File
import java.io.FileNotFoundException

/** Serves only files inside the app's own external/internal dirs, read-only. */
class NexoFileProvider : ContentProvider() {
    private fun fileFor(uri: Uri): File {
        val path = Uri.decode(uri.encodedPath?.removePrefix("/") ?: "")
        val f = File(path).canonicalFile
        val ctx = context ?: throw FileNotFoundException("no context")
        val roots = listOfNotNull(ctx.getExternalFilesDir(null), ctx.filesDir)
            .map { it.canonicalFile.absolutePath }
        if (roots.none { f.absolutePath.startsWith(it) }) throw FileNotFoundException("outside NEXO")
        if (!f.exists()) throw FileNotFoundException(f.name)
        return f
    }
    override fun onCreate(): Boolean = true
    override fun query(uri: Uri, projection: Array<out String>?, selection: String?,
                       selectionArgs: Array<out String>?, sortOrder: String?): Cursor {
        val f = fileFor(uri)
        return MatrixCursor(arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE)).apply {
            addRow(arrayOf(f.name, f.length()))
        }
    }
    override fun getType(uri: Uri): String = when (fileFor(uri).extension.lowercase()) {
        "pdf" -> "application/pdf"; "epub" -> "application/epub+zip"
        "jpg", "jpeg" -> "image/jpeg"; "png" -> "image/png"
        "mp4" -> "video/mp4"; "mp3" -> "audio/mpeg"; else -> "application/octet-stream"
    }
    override fun openFile(uri: Uri, mode: String): ParcelFileDescriptor {
        if (mode != "r") throw FileNotFoundException("read only")
        return ParcelFileDescriptor.open(fileFor(uri), ParcelFileDescriptor.MODE_READ_ONLY)
    }
    override fun insert(uri: Uri, values: ContentValues?): Uri? = null
    override fun delete(uri: Uri, selection: String?, selectionArgs: Array<out String>?): Int = 0
    override fun update(uri: Uri, values: ContentValues?, selection: String?,
                        selectionArgs: Array<out String>?): Int = 0
}
