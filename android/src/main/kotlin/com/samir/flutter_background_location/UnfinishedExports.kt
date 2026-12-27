package com.samir.flutter_background_location

import java.io.File
import java.util.UUID

/**
 * Exports to a plain folder, up to Android 9: a file has its name only once it
 * is complete, so what a killed app leaves behind can be told apart.
 */
internal object UnfinishedExports {
    private val name = Regex(
        """\..+\.[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.tmp""",
    )

    fun fileFor(destination: File): File =
        File(destination.parentFile, ".${destination.name}.${UUID.randomUUID()}.tmp")

    fun delete(directory: File, except: Set<File>) {
        for (file in directory.listFiles().orEmpty()) {
            if (name.matches(file.name) && file !in except) file.delete()
        }
    }
}
