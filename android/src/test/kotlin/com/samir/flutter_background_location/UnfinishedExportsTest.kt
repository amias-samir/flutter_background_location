package com.samir.flutter_background_location

import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class UnfinishedExportsTest {
    @get:Rule
    val folder = TemporaryFolder()

    @Test
    fun `only unfinished files of this package go`() {
        val left = UnfinishedExports.fileFor(File(folder.root, "route.gpx"))
        val running = UnfinishedExports.fileFor(File(folder.root, "route.gpx"))
        val finished = File(folder.root, "route.gpx")
        val foreign = File(folder.root, ".notes.tmp")
        for (file in listOf(left, running, finished, foreign)) file.writeText("x")

        UnfinishedExports.delete(folder.root, except = setOf(running))

        assertEquals(
            setOf(running.name, "route.gpx", ".notes.tmp"),
            folder.root.list()!!.toSet(),
        )
        // The folder is made by the first export.
        UnfinishedExports.delete(File(folder.root, "none"), except = emptySet())
    }
}
