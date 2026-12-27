package com.samir.flutter_background_location

import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class StorageReportTest {
    @get:Rule
    val folder = TemporaryFolder()

    @Test
    fun `exports are counted without their folders`() {
        assertEquals(0L, StorageReport.bytesIn(File(folder.root, "none")))
        folder.newFile("a.gpx").writeText("12345")
        folder.newFile("b.kml").writeText("123")
        folder.newFolder("other")
        assertEquals(8L, StorageReport.bytesIn(folder.root))
    }

    @Test
    fun `a folder that cannot be read has no size`() {
        assertNull(StorageReport.bytesIn(folder.newFile("no-folder")))
    }
}
