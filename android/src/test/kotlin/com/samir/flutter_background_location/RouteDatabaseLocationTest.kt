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

    /** What SQLite does: the log is folded in, removed and turned off. */
    private val settle: (File) -> String = { file ->
        settled += 1
        File("${file.absolutePath}-wal").delete()
        "delete"
    }

    private fun resolve(
        include: Boolean = false,
        damaged: Boolean = false,
        nowMs: Long = System.currentTimeMillis(),
        settle: (File) -> String = this.settle,
    ) = RouteDatabaseLocation.resolve(usual, noBackup, include, settle, { damaged }, nowMs)

    private fun at(file: File, reason: String? = null) =
        RouteDatabaseLocation.Placement(file, reason)

    @Test
    fun `a new database starts out of the backup`() {
        assertEquals(at(protected), resolve())
        assertEquals(at(usual), resolve(include = true))
        assertEquals(0, settled)
    }

    @Test
    fun `an existing database moves once with everything in it`() {
        usual.writeText("routes")
        File("${usual.absolutePath}-wal").writeText("newest routes")
        File("${usual.absolutePath}-shm").writeText("index")

        assertEquals(at(protected), resolve())
        assertEquals("routes", protected.readText())
        assertEquals(emptyList<String>(), usual.parentFile!!.list()!!.toList())

        assertEquals(at(protected), resolve())
        assertEquals(1, settled)
    }

    @Test
    fun `a host that opts in gets its database back in the backup`() {
        noBackup.mkdirs()
        protected.writeText("routes")
        assertEquals(at(usual), resolve(include = true))
        assertEquals("routes", usual.readText())
        assertFalse(protected.exists())
    }

    @Test
    fun `a database that cannot be settled stays where it is`() {
        usual.writeText("routes")
        assertEquals(
            at(usual, "log_not_settled"),
            resolve { throw IllegalStateException("damaged") },
        )
        assertEquals("routes", usual.readText())
        assertFalse(protected.exists())
    }

    @Test
    fun `a damaged database is set aside for thirty days and a new one starts`() {
        usual.writeText("damaged routes")
        usual.setLastModified(1_000L)
        File("${usual.absolutePath}-wal").writeText("log")

        assertEquals(at(protected), resolve(damaged = true))
        assertFalse(usual.exists())
        assertFalse(protected.exists())
        assertTrue(noBackup.isDirectory)
        val copy = File("${protected.absolutePath}.damaged")
        assertEquals("damaged routes", copy.readText())
        // Dart opens the copy without a log.
        assertFalse(File("${copy.absolutePath}-wal").exists())

        // Nobody has read it yet: it stays, however long that takes.
        val unread = File("${copy.absolutePath}.unread")
        assertTrue(unread.exists())
        val muchLater = System.currentTimeMillis() + 3 * JournalRecovery.KEEP_MS
        assertEquals(at(protected), resolve(nowMs = muchLater))
        assertTrue(copy.exists())

        // Dart has read it to the end. The thirty days count from the last
        // start of the app that found it unread.
        unread.delete()
        resolve(nowMs = muchLater + JournalRecovery.KEEP_MS - 60_000L)
        assertTrue(copy.exists())
        resolve(nowMs = muchLater + JournalRecovery.KEEP_MS + 60_000L)
        assertFalse(copy.exists())
    }

    @Test
    fun `a copy from an earlier version of the package counts as read`() {
        noBackup.mkdirs()
        val copy = File("${protected.absolutePath}.damaged").apply { writeText("damaged") }
        copy.setLastModified(1_000L)
        resolve(nowMs = 1_000L + JournalRecovery.KEEP_MS + 1L)
        assertFalse(copy.exists())
    }

    @Test
    fun `a copy nobody has read is never replaced`() {
        noBackup.mkdirs()
        val place = protected.absolutePath
        fun content(suffix: String) = File("$place$suffix").readText()
        fun isWaiting(suffix: String) = File("$place$suffix.unread").exists()
        for (name in listOf("first", "second", "third")) {
            protected.writeText(name)
            resolve(damaged = true)
        }
        protected.writeText("fourth")
        assertTrue(RouteDatabaseLocation.setAside(protected))
        val copies = listOf(".damaged", ".damaged-older", ".damaged-older-2", ".damaged-older-3")
        assertEquals(listOf("fourth", "third", "second", "first"), copies.map(::content))
        assertTrue(copies.all(::isWaiting))

        // They wait to be read, however long that takes.
        val setAsideAt = 1_000_000_000L
        for (copy in copies) File("$place$copy").setLastModified(setAsideAt)
        resolve(nowMs = setAsideAt + JournalRecovery.KEEP_MS + 1L)
        assertEquals(listOf("fourth", "third", "second", "first"), copies.map(::content))

        // One that was read makes room for the next.
        assertTrue(File("$place.damaged-older-2.unread").delete())
        protected.writeText("fifth")
        resolve(damaged = true)
        assertEquals(listOf("fifth", "fourth", "third", "first"), copies.map(::content))
        assertTrue(copies.all(::isWaiting))

        for (copy in copies) {
            assertTrue(File("$place$copy.unread").delete())
            File("$place$copy").setLastModified(setAsideAt)
        }
        resolve(nowMs = setAsideAt + JournalRecovery.KEEP_MS + 1L)
        assertEquals(emptyList<String>(), noBackup.list()!!.toList())
    }

    @Test
    fun `a copy that was read is replaced by the next one`() {
        noBackup.mkdirs()
        for (name in listOf("first", "second", "third")) {
            protected.writeText(name)
            resolve(damaged = true)
            assertTrue(File("${protected.absolutePath}.damaged.unread").delete())
        }
        assertEquals("third", File("${protected.absolutePath}.damaged").readText())
        assertEquals("second", File("${protected.absolutePath}.damaged-older").readText())
        assertEquals(2, noBackup.list()!!.size)
    }

    @Test
    fun `copies from both places come together without one replacing another`() {
        noBackup.mkdirs()
        usual.writeText("routes")
        for ((place, copy) in listOf(usual to "a", protected to "b")) {
            File("${place.absolutePath}.damaged-older").writeText("$copy older")
            File("${place.absolutePath}.damaged-older.unread").writeText("")
        }
        File("${usual.absolutePath}.damaged-older-2").writeText("a oldest")
        File("${usual.absolutePath}.damaged-older-2.unread").writeText("")

        assertEquals(at(protected), resolve())
        assertEquals(emptyList<String>(), usual.parentFile!!.list()!!.toList())
        assertEquals("b older", File("${protected.absolutePath}.damaged-older").readText())
        assertEquals("a older", File("${protected.absolutePath}.damaged-older-2").readText())
        assertEquals("a oldest", File("${protected.absolutePath}.damaged-older-3").readText())
        for (copy in listOf("", "-2", "-3")) {
            assertTrue(File("${protected.absolutePath}.damaged-older$copy.unread").exists())
        }
    }

    @Test
    fun `damaged copies go where the database goes`() {
        noBackup.mkdirs()
        usual.writeText("routes")
        File("${usual.absolutePath}.damaged").writeText("damaged")
        File("${usual.absolutePath}.damaged-wal").writeText("log")
        File("${usual.absolutePath}.damaged-older").writeText("older")

        assertEquals(at(protected), resolve())
        assertEquals(emptyList<String>(), usual.parentFile!!.list()!!.toList())
        assertEquals("damaged", File("${protected.absolutePath}.damaged").readText())
        assertEquals("log", File("${protected.absolutePath}.damaged-wal").readText())
        assertEquals("older", File("${protected.absolutePath}.damaged-older").readText())

        // Damaged and moved at once: the copy from before comes along too.
        File("${protected.absolutePath}.damaged.unread").writeText("")
        assertEquals(at(usual), resolve(include = true, damaged = true))
        assertEquals(emptyList<String>(), noBackup.list()!!.toList())
        assertEquals("routes", File("${usual.absolutePath}.damaged").readText())
        assertEquals("damaged", File("${usual.absolutePath}.damaged-older").readText())
        // And each keeps what says that nobody has read it.
        assertTrue(File("${usual.absolutePath}.damaged.unread").exists())
        assertTrue(File("${usual.absolutePath}.damaged-older.unread").exists())
    }

    @Test
    fun `copies stay beside a database that could not be moved`() {
        usual.writeText("routes")
        File("${usual.absolutePath}.damaged").writeText("damaged")
        assertEquals(at(usual, "open_elsewhere"), resolve { "wal" })
        assertEquals("damaged", File("${usual.absolutePath}.damaged").readText())
    }

    @Test
    fun `a copy too damaged for SQLite is kept with its log`() {
        usual.writeText("damaged routes")
        File("${usual.absolutePath}-wal").writeText("log")

        assertEquals(
            at(protected),
            resolve(damaged = true) { throw IllegalStateException("damaged") },
        )
        val copy = File("${protected.absolutePath}.damaged")
        assertEquals("damaged routes", copy.readText())
        assertEquals("log", File("${copy.absolutePath}-wal").readText())
    }

    @Test
    fun `a database somebody else has open stays where it is`() {
        val openElsewhere = at(usual, "open_elsewhere")
        usual.writeText("routes")
        // Only the last connection can turn the log off, whatever the
        // checkpoint before it said.
        assertEquals(openElsewhere, resolve { "wal" })
        assertEquals(openElsewhere, resolve { "locked" })

        // Opened again right after its log was settled.
        File("${usual.absolutePath}-wal").writeText("")
        assertEquals(openElsewhere, resolve { "delete" })

        File("${usual.absolutePath}-wal").delete()
        File("${usual.absolutePath}-journal").writeText("half a transaction")
        assertEquals(openElsewhere, resolve { "delete" })
        assertEquals("half a transaction", File("${usual.absolutePath}-journal").readText())
        assertTrue(usual.exists())
        assertFalse(protected.exists())
    }

    @Test
    fun `a finished journal file does not keep the database in the backup`() {
        usual.writeText("routes")
        // PERSIST mode ends a transaction by zeroing the journal's header.
        File("${usual.absolutePath}-journal").writeBytes(ByteArray(8_720))
        assertEquals(at(protected), resolve { "delete" })
        assertEquals("routes", protected.readText())
        assertEquals(emptyList<String>(), usual.parentFile!!.list()!!.toList())
    }

    @Test
    fun `a database that cannot be moved stays where it is and says so`() {
        usual.writeText("routes")
        // A file where the folder should be.
        noBackup.writeText("")
        assertEquals(at(usual, "rename_failed"), resolve())
        assertEquals("routes", usual.readText())
    }

    @Test
    fun `the log of a database that is gone is not applied to the moved one`() {
        usual.writeText("routes")
        noBackup.mkdirs()
        File("${protected.absolutePath}-wal").writeText("log of another database")
        assertEquals(at(protected), resolve())
        assertFalse(File("${protected.absolutePath}-wal").exists())
    }

    @Test
    fun `two databases are never merged or deleted`() {
        // Left by going back to an older version of the package for a while.
        usual.writeText("routes of the older version")
        noBackup.mkdirs()
        protected.writeText("routes")
        assertEquals(at(protected), resolve())
        assertEquals("routes of the older version", usual.readText())
        assertEquals("routes", protected.readText())
    }
}
