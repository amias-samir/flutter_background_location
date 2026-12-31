package com.samir.flutter_background_location

import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class ExportPlaceTest {
    @Test
    fun `the system's own name of an export is the one that is told`() {
        // MediaStore gave the file a number, because the name was taken.
        val place = ExportPlace.of("Download/routes/", "walk (1).gpx")!!

        assertEquals("Download/routes/walk (1).gpx", place.displayPath)
        assertEquals(
            File("/storage/emulated/10/Download/routes/walk (1).gpx"),
            place.fileIn(File("/storage/emulated/10")),
        )
        assertNull(ExportPlace.of(null, "walk.gpx"))
        assertNull(ExportPlace.of("Download/routes/", null))
        assertNull(ExportPlace.of("Download/routes/", "../walk.gpx"))
    }

    @Test
    fun `only a path below the folder for downloads is looked for`() {
        assertEquals(
            ExportPlace("Download/routes", "walk.gpx"),
            ExportPlace.below("Download", "Download/routes/walk.gpx"),
        )
        assertEquals(
            ExportPlace("Download", "walk.gpx"),
            ExportPlace.below("Download", "Download/walk.gpx"),
        )
        for (path in listOf(
            null,
            "walk.gpx",
            "Download",
            "Pictures/routes/walk.gpx",
            "Download/../Pictures/walk.gpx",
            "Download/routes/..",
            "Download//walk.gpx",
            "/storage/emulated/0/Download/routes/walk.gpx",
        )) {
            assertNull("$path", ExportPlace.below("Download", path))
        }
    }

    @Test
    fun `a name that is taken gets a number in front of its extension`() {
        val taken = setOf("walk.gpx", "walk_1.gpx", "notes", ".gpx")

        assertEquals("ride.gpx", ExportPlace.freeName("ride.gpx", taken::contains))
        assertEquals("walk_2.gpx", ExportPlace.freeName("walk.gpx", taken::contains))
        assertEquals("notes_1", ExportPlace.freeName("notes", taken::contains))
        assertEquals(".gpx_1", ExportPlace.freeName(".gpx", taken::contains))
    }
}
