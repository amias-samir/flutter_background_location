package com.samir.flutter_background_location

import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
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
    fun `an export is known by its name or by the time it was written`() {
        val recorded = ExportPlace("Download/routes", "walk.gpx")
        val written = 1_798_700_000_400L..1_798_700_003_100L
        // MediaStore knows whole seconds.
        fun isRecorded(name: String, addedAt: Long?) =
            ExportPlace.isExport(recorded, ExportPlace("Download/routes", name), addedAt, written)

        assertTrue(isRecorded("walk.gpx", 1_798_700_000L))
        // MediaStore's list was built anew, and the file is where it was.
        assertTrue(isRecorded("walk.gpx", 1_798_900_000L))
        // Renamed by the user in the Files app.
        assertTrue(isRecorded("monday.gpx", 1_798_700_000L))
        assertTrue(isRecorded("monday.gpx", 1_798_700_003L))
        // Another export that got the number of this one.
        assertFalse(isRecorded("ride.gpx", 1_798_699_990L))
        assertFalse(isRecorded("ride.gpx", 1_798_700_010L))
        assertFalse(
            ExportPlace.isExport(
                recorded, ExportPlace("Download/other", "walk.gpx"), 1_798_900_000L, written,
            ),
        )
        // Nothing to compare: the number counts, as it did before.
        assertTrue(isRecorded("ride.gpx", null))
        assertTrue(isRecorded("ride.gpx", 0L))
        val other = ExportPlace("Download/routes", "ride.gpx")
        assertTrue(ExportPlace.isExport(recorded, other, 1_798_900_000L, null))
        assertTrue(ExportPlace.isExport(null, other, 1_798_900_000L, written))
        assertTrue(ExportPlace.isExport(recorded, null, 1_798_900_000L, written))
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
