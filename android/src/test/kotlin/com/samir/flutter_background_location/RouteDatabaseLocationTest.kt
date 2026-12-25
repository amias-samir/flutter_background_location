package com.samir.flutter_background_location

import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class RouteDatabaseLocationTest {
    @get:Rule
    val folder = TemporaryFolder()

    private lateinit var usual: File
    private lateinit var noBackup: File
    private lateinit var protected: File
    private var settled = 0

    @Before
    fun setUp() {
        usual = File(folder.newFolder("databases"), "routes.sqlite")
        noBackup = File(folder.root, "no_backup")
        protected = File(noBackup, "routes.sqlite")
    }

    /** What SQLite does: the log is folded in and removed. */
    private val settle: (File) -> Unit = { file ->
        settled += 1
        File("${file.absolutePath}-wal").delete()
    }

    private fun resolve(
        include: Boolean = false,
        damaged: Boolean = false,
        nowMs: Long = System.currentTimeMillis(),
        settle: (File) -> Unit = this.settle,
    ) = RouteDatabaseLocation.resolve(usual, noBackup, include, settle, { damaged }, nowMs)

    @Test
    fun `a new database starts out of the backup`() {
        assertEquals(protected, resolve())
        assertEquals(usual, resolve(include = true))
        assertEquals(0, settled)
    }

    @Test
    fun `an existing database moves once with everything in it`() {
        usual.writeText("routes")
        File("${usual.absolutePath}-wal").writeText("newest routes")
        File("${usual.absolutePath}-shm").writeText("index")

        assertEquals(protected, resolve())
        assertEquals("routes", protected.readText())
        assertEquals(emptyList<String>(), usual.parentFile!!.list()!!.toList())

        assertEquals(protected, resolve())
        assertEquals(1, settled)
    }

    @Test
    fun `a host that opts in gets its database back in the backup`() {
        noBackup.mkdirs()
        protected.writeText("routes")
        assertEquals(usual, resolve(include = true))
        assertEquals("routes", usual.readText())
        assertFalse(protected.exists())
    }

    @Test
    fun `a database that cannot be settled stays where it is`() {
        usual.writeText("routes")
        assertEquals(usual, resolve { throw IllegalStateException("damaged") })
        assertEquals("routes", usual.readText())
        assertFalse(protected.exists())
    }

    @Test
    fun `a damaged database is set aside for thirty days and a new one starts`() {
        usual.writeText("damaged routes")
        usual.setLastModified(1_000L)
        File("${usual.absolutePath}-wal").writeText("log")

        assertEquals(protected, resolve(damaged = true))
        assertFalse(usual.exists())
        assertFalse(protected.exists())
        assertTrue(noBackup.isDirectory)
        val copy = File("${protected.absolutePath}.damaged")
        assertEquals("damaged routes", copy.readText())
        assertEquals("log", File("${copy.absolutePath}-wal").readText())

        // Its age counts from now, although nobody recorded for months.
        assertEquals(protected, resolve())
        assertTrue(copy.exists())
        resolve(nowMs = System.currentTimeMillis() + JournalRecovery.KEEP_MS + 60_000L)
        assertFalse(copy.exists())
    }

    @Test
    fun `a database somebody else has open stays where it is`() {
        usual.writeText("routes")
        File("${usual.absolutePath}-wal").writeText("")
        assertEquals(usual, resolve { })

        File("${usual.absolutePath}-wal").delete()
        File("${usual.absolutePath}-journal").writeText("half a transaction")
        assertEquals(usual, resolve { })
        assertTrue(usual.exists())
        assertFalse(protected.exists())
    }

    @Test
    fun `a database that cannot be moved stays where it is`() {
        usual.writeText("routes")
        // A file where the folder should be.
        noBackup.writeText("")
        assertEquals(usual, resolve())
        assertEquals("routes", usual.readText())
    }

    @Test
    fun `two databases are never merged or deleted`() {
        // Left by going back to an older version of the package for a while.
        usual.writeText("routes of the older version")
        noBackup.mkdirs()
        protected.writeText("routes")
        assertEquals(protected, resolve())
        assertEquals("routes of the older version", usual.readText())
        assertEquals("routes", protected.readText())
    }
}
