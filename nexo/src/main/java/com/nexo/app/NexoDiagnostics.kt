package com.nexo.app

import android.content.Context
import android.content.Intent
import android.util.Log
import java.io.File

/**
 * Small, local-only diagnostic log. Nothing is uploaded automatically.
 * The user explicitly chooses whether to share the generated report.
 */
object NexoDiagnostics {
    private const val TAG = "NEXO"
    private const val FILE_NAME = "nexo-errors.log"
    private const val MAX_BYTES = 256 * 1024

    fun record(context: Context, operation: String, error: Throwable) {
        val message = buildString {
            append(System.currentTimeMillis())
            append(" | ")
            append(operation.replace('\n', ' ').take(120))
            append(" | ")
            append(error.javaClass.simpleName)
            append(": ")
            append((error.message ?: "no message").replace('\n', ' ').take(500))
            append('\n')
        }
        try {
            val file = File(context.filesDir, FILE_NAME)
            synchronized(this) {
                if (file.exists() && file.length() + message.length > MAX_BYTES) {
                    val tail = file.readLines().takeLast(120).joinToString("\n", postfix = "\n")
                    file.writeText(tail)
                }
                file.appendText(message)
            }
        } catch (logError: Exception) {
            Log.e(TAG, "Could not persist local diagnostic", logError)
        }
        Log.e(TAG, operation, error)
    }

    fun shareIntent(context: Context): Intent {
        val file = File(context.filesDir, FILE_NAME)
        val report = if (file.exists()) file.readText().takeLast(MAX_BYTES)
            else "NEXO: no recorded errors."
        return Intent(Intent.ACTION_SEND).apply {
            type = "text/plain"
            putExtra(Intent.EXTRA_SUBJECT, "NEXO diagnostic report")
            putExtra(Intent.EXTRA_TEXT, "NEXO diagnostic report (shared by user)\n\n$report")
        }
    }
}
