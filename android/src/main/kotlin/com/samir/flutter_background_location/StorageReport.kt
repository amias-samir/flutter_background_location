package com.samir.flutter_background_location

import android.content.Context
import android.os.Build
import android.os.Environment
import android.os.StatFs
import android.provider.MediaStore
import java.io.File

/** What the phone has free, and what the app's exports take up. */
internal object StorageReport {
    fun map(context: Context, exportDirectoryName: String): Map<String, Long?> = mapOf(
        "freeBytes" to runCatching {
            StatFs(context.filesDir.absolutePath).availableBytes
        }.getOrNull(),
        "exportBytes" to runCatching { exportBytes(context, exportDirectoryName) }.getOrNull(),
    )

    /** From Android 10 on an app only sees the files it wrote itself. */
    private fun exportBytes(context: Context, directoryName: String): Long? {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
            @Suppress("DEPRECATION")
            val downloads =
                Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS)
            return bytesIn(File(downloads, directoryName))
        }
        return context.contentResolver.query(
            MediaStore.Downloads.EXTERNAL_CONTENT_URI,
            arrayOf(MediaStore.MediaColumns.SIZE),
            "${MediaStore.MediaColumns.RELATIVE_PATH} = ? AND " +
                "${MediaStore.MediaColumns.OWNER_PACKAGE_NAME} = ?",
            arrayOf("${Environment.DIRECTORY_DOWNLOADS}/$directoryName/", context.packageName),
            null,
        )?.use { cursor ->
            var bytes = 0L
            while (cursor.moveToNext()) bytes += cursor.getLong(0)
            bytes
        }
    }

    /** Null when the folder cannot be read, 0 when there is none. */
    fun bytesIn(folder: File): Long? {
        if (!folder.exists()) return 0L
        return folder.listFiles()?.filter(File::isFile)?.sumOf(File::length)
    }
}
