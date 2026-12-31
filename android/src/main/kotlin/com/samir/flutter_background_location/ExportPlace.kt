package com.samir.flutter_background_location

import java.io.File

/**
 * Where an export lies in the phone's shared storage: the folder as MediaStore
 * names it ("Download/routes") and the name of the file.
 */
internal data class ExportPlace(val relativePath: String, val displayName: String) {
    /** What the user sees: "Download/routes/walk.gpx". */
    val displayPath: String get() = "$relativePath/$displayName"

    /** The file below [storage], the shared storage of the user who runs the app. */
    fun fileIn(storage: File): File = File(storage, displayPath)

    companion object {
        /**
         * [requested], or that name with the first number that is not
         * [isTaken], always in front of the extension: "walk_1.gpx".
         */
        fun freeName(requested: String, isTaken: (String) -> Boolean): String {
            val dot = requested.lastIndexOf('.')
            val base = if (dot > 0) requested.substring(0, dot) else requested
            val extension = if (dot > 0) requested.substring(dot) else ""
            var name = requested
            var number = 1
            while (isTaken(name)) {
                name = "${base}_$number$extension"
                number += 1
            }
            return name
        }

        /** From MediaStore's columns, whose folder ends with a slash. */
        fun of(relativePath: String?, displayName: String?): ExportPlace? {
            val folder = relativePath?.trim('/')?.takeIf { it.isNotEmpty() } ?: return null
            val name = displayName?.takeIf { it.isNotEmpty() && !it.contains('/') } ?: return null
            return ExportPlace(folder, name)
        }

        /**
         * From a path as the user sees it, or null for one that is not below
         * [root]: only an export of this package is ever looked for.
         */
        fun below(root: String, displayPath: String?): ExportPlace? {
            val path = displayPath ?: return null
            val parts = path.split('/')
            if (parts.size < 2 || parts.first() != root) return null
            if (parts.any { it.isEmpty() || it == "." || it == ".." }) return null
            return of(path.substringBeforeLast('/'), parts.last())
        }
    }
}
