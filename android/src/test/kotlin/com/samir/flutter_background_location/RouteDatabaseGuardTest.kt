package com.samir.flutter_background_location

import java.io.Closeable
import java.io.File
import java.io.FileInputStream
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

/**
 * What Android does to a damaged database is played here by deleting the
 * files and telling so in the order Android does it; the emulator checks let
 * Android do it.
 */
class RouteDatabaseGuardTest {
    @get:Rule
    val folder = TemporaryFolder()

    private lateinit var database: File
    private lateinit var log: File
    private lateinit var damagedCopy: File

    // The newest file the guard opened under each name, and those whose name went.
    private val opened = mutableMapOf<String, FileInputStream>()
    private val nameless = mutableSetOf<FileInputStream>()
    private var damaged = true
    private var checks = 0
    private var watching = 0
    private var tell: ((NameChange) -> Unit)? = null
    private var whileWaiting: (() -> Unit)? = null
    private val background = ArrayDeque<() -> Unit>()
    private val settled = mutableListOf<String>()
    private val lost = mutableListOf<Boolean>()
    private val slept = mutableListOf<Long>()
    private val now = 1_800_000_000_000L

    private val guard = guard()

    private fun guard(watches: Boolean = true) = RouteDatabaseGuard(
        isDamaged = {
            checks += 1
            damaged
        },
        settle = { settled += it.name },
        open = { file -> FileInputStream(file).also { opened[file.name] = it } },
        isDeleted = { it in nameless },
        isStill = { stream, file -> stream !in nameless && opened[file.name] === stream },
        watch = { _, tell ->
            if (watches) {
                this.tell = tell
                watching += 1
                Closeable { watching -= 1 }
            } else {
                null
            }
        },
        inBackground = { background += it },
        rememberLost = { _, isLost -> lost += isLost },
        sleep = {
            slept += it
            whileWaiting?.also { whileWaiting = null }?.invoke()
        },
        nowMs = { now },
    )

    @Before
    fun setUp() {
        database = File(folder.newFolder("databases"), "routes.sqlite")
        database.writeText("every route")
        log = File("${database.absolutePath}-wal")
        damagedCopy = JournalRecovery.damagedFile(database)
    }

    private fun logOf(copy: File) = File("${copy.absolutePath}-wal")

    private fun files() = database.parentFile!!.list()!!.sorted()

    /** Says that Dart has still to read the copy. */
    private val unread get() = JournalRecovery.unreadMark(damagedCopy)

    /** The name goes; a file somebody has open stays. */
    private fun unlink(file: File) {
        assertTrue(file.delete())
        opened[file.name]?.let { nameless += it }
    }

    /** Android's handler: the database is open, and its name goes first. */
    private fun androidDeletes(told: Boolean = true) {
        val hadLog = log.exists()
        unlink(database)
        if (told) tell?.invoke(NameChange.DATABASE_GONE)
        if (!hadLog) return
        unlink(log)
        if (told) tell?.invoke(NameChange.LOG_GONE)
    }

    /** SQLite removes the log when the last connection closes. */
    private fun sqliteCloses() {
        if (!log.exists()) return
        unlink(log)
        tell?.invoke(NameChange.LOG_GONE)
    }

    /**
     * After a read outside a transaction Android's handler closes the
     * database before it deletes it, so the log goes first.
     */
    private fun androidClosesAndDeletes() {
        sqliteCloses()
        unlink(database)
        tell?.invoke(NameChange.DATABASE_GONE)
    }

    /** An app that deletes its own database closes it first, and says so. */
    private fun appDeletes() {
        guard.closed()
        androidClosesAndDeletes()
    }

    @Test
    fun `what Android deleted is written out as the damaged copy`() {
        guard.hold(database)
        androidDeletes()

        assertTrue(guard.rescue(database))
        assertEquals("every route", damagedCopy.readText())
        assertEquals(now, damagedCopy.lastModified())
        assertEquals(listOf(damagedCopy.name), settled)
        assertEquals(listOf(damagedCopy.name, unread.name), files())
        assertEquals(0, watching)
        // Written once: the file is closed and its place on the disk free.
        assertFalse(guard.rescue(database))
    }

    @Test
    fun `the log goes with it, for SQLite never folded it into the deleted file`() {
        log.writeText("the fixes since the last checkpoint")
        guard.hold(database)
        androidDeletes()

        assertTrue(guard.rescue(database))
        assertEquals("every route", damagedCopy.readText())
        assertEquals("the fixes since the last checkpoint", logOf(damagedCopy).readText())
        // Settling folds it in, which is SQLite's work.
        assertEquals(listOf(damagedCopy.name), settled)
        assertEquals(listOf(damagedCopy.name, logOf(damagedCopy).name, unread.name), files())
    }

    @Test
    fun `a database deleted while it was open is kept whatever a check finds`() {
        log.writeText("log")
        damaged = false
        guard.hold(database)
        androidDeletes()

        assertTrue(guard.rescue(database))
        assertEquals("every route", damagedCopy.readText())
        // Not even asked: the check does not find every damage a read stumbles over.
        assertEquals(0, checks)
    }

    @Test
    fun `a database Android closed before it deleted it is kept whatever a check finds`() {
        log.writeText("log")
        damaged = false
        guard.hold(database)
        androidClosesAndDeletes()

        assertTrue(guard.rescue(database))
        assertEquals("every route", damagedCopy.readText())
        // SQLite folded the log into the file when it closed.
        assertEquals(listOf(damagedCopy.name, unread.name), files())
        assertEquals(0, checks)
    }

    @Test
    fun `a database is kept from before the app opens it`() {
        damaged = false
        // The file is placed; the app opens it next.
        guard.hold(database, opened = false)
        assertEquals(emptyList<Boolean>(), lost)
        androidClosesAndDeletes()

        assertTrue(guard.rescue(database))
        assertEquals("every route", damagedCopy.readText())
    }

    @Test
    fun `what happened to the last database is forgotten only when the app has the new one open`() {
        guard.hold(database, opened = false)
        assertEquals(emptyList<Boolean>(), lost)
        guard.hold(database)
        assertEquals(listOf(false), lost)
    }

    @Test
    fun `a database is in use until everybody who opened it has closed it`() {
        damaged = false
        val first = Any()
        val second = Any()
        guard.hold(database, first)
        guard.hold(database, second)
        guard.closed(first)
        androidClosesAndDeletes()

        assertTrue(guard.rescue(database))
        assertEquals(0, checks)
    }

    @Test
    fun `closing a database that is deleted already changes nothing`() {
        damaged = false
        guard.hold(database)
        // The app closes what is left after the errors, before anybody asked.
        androidClosesAndDeletes()
        guard.closed()

        assertTrue(guard.rescue(database))
        assertEquals(0, checks)
    }

    @Test
    fun `closing another database changes nothing`() {
        damaged = false
        guard.hold(database)
        guard.closed(database = File(database.parentFile, "other.sqlite"))
        androidClosesAndDeletes()

        assertTrue(guard.rescue(database))
    }

    @Test
    fun `a database the app deleted itself stays deleted`() {
        log.writeText("log")
        damaged = false
        guard.hold(database)
        appDeletes()

        assertFalse(guard.rescue(database))
        assertEquals(emptyList<String>(), files())
        assertEquals(false, lost.last())
        assertEquals(1, checks)
    }

    @Test
    fun `a closed database that was deleted is kept when it is damaged`() {
        log.writeText("log")
        guard.hold(database)
        // As when the damage shows while the app opens it once more.
        appDeletes()

        assertTrue(guard.rescue(database))
        assertEquals("every route", damagedCopy.readText())
        // SQLite folded the log into the file when it closed.
        assertEquals(listOf(damagedCopy.name, unread.name), files())
    }

    @Test
    fun `an older log is never written out with the database`() {
        log.writeText("before the erase")
        guard.hold(database)
        // Erasing empties the log by making a new one.
        sqliteCloses()
        log.writeText("since the erase")
        tell!!(NameChange.LOG_MADE)
        androidDeletes()

        assertTrue(guard.rescue(database))
        assertEquals("since the erase", logOf(damagedCopy).readText())
    }

    @Test
    fun `a log that went and did not come back is not kept`() {
        log.writeText("before the erase")
        guard.hold(database)
        sqliteCloses()
        androidDeletes()

        assertTrue(guard.rescue(database))
        assertFalse(logOf(damagedCopy).exists())
        // Still open as far as the app said: kept without a check.
        assertEquals(0, checks)
    }

    @Test
    fun `a log made after the database went belongs to the next database`() {
        log.writeText("its own log")
        guard.hold(database)
        androidDeletes()
        // The app opened a new database in its place.
        database.writeText("new")
        log.writeText("the log of the new one")
        tell!!(NameChange.LOG_MADE)

        assertTrue(guard.rescue(database))
        assertEquals("every route", damagedCopy.readText())
        assertEquals("its own log", logOf(damagedCopy).readText())
        assertEquals("the log of the new one", log.readText())
    }

    @Test
    fun `the log a database gets after it was opened is kept too`() {
        guard.hold(database)
        log.writeText("made at the first write")
        tell!!(NameChange.LOG_MADE)
        androidDeletes()

        assertTrue(guard.rescue(database))
        assertEquals("made at the first write", logOf(damagedCopy).readText())
    }

    @Test
    fun `asking again finds the log SQLite made in between`() {
        log.writeText("first")
        guard.hold(database)
        // Told late: the app asks before the folder's thread came to it.
        unlink(log)
        log.writeText("second")
        guard.hold(database)
        androidDeletes()

        assertTrue(guard.rescue(database))
        assertEquals("second", logOf(damagedCopy).readText())
        assertEquals(0, watching)
    }

    @Test
    fun `what the folder has not told yet is waited for`() {
        log.writeText("log")
        guard.hold(database)
        androidDeletes(told = false)
        whileWaiting = {
            tell!!(NameChange.DATABASE_GONE)
            tell!!(NameChange.LOG_GONE)
        }

        assertTrue(guard.rescue(database))
        assertEquals("log", logOf(damagedCopy).readText())
        assertEquals(1, slept.size)
    }

    @Test
    fun `a log nobody can vouch for stays out`() {
        log.writeText("log")
        guard.hold(database)
        androidDeletes(told = false)

        assertTrue(guard.rescue(database))
        assertEquals(RouteDatabaseGuard.TOLD_MS, slept.sum())
        assertFalse(logOf(damagedCopy).exists())
        assertEquals("every route", damagedCopy.readText())
    }

    @Test
    fun `without a watcher no log is kept`() {
        val blind = guard(watches = false)
        log.writeText("log")
        blind.hold(database)
        unlink(database)
        unlink(log)

        assertTrue(blind.rescue(database))
        assertEquals(listOf(damagedCopy.name, unread.name), files())
        assertEquals(emptyList<Long>(), slept)
    }

    @Test
    fun `a database that is still there is left alone`() {
        guard.hold(database)

        assertFalse(guard.rescue(database))
        assertFalse(damagedCopy.exists())
        // And still kept for the day it is deleted.
        androidDeletes()
        assertTrue(guard.rescue(database))
    }

    @Test
    fun `nothing is kept of a database nobody opened`() {
        unlink(database)
        assertFalse(guard.rescue(database))
        guard.hold(database)
        assertEquals(0, watching)
    }

    @Test
    fun `the copy from before becomes the older one`() {
        damagedCopy.writeText("routes of last week")
        guard.hold(database)
        androidDeletes()

        assertTrue(guard.rescue(database))
        assertEquals("every route", damagedCopy.readText())
        assertEquals("routes of last week", JournalRecovery.olderFile(database).readText())
    }

    @Test
    fun `the folder tells, and the app hears it once the copy is there`() {
        var heard: String? = null
        guard.addListener { heard = damagedCopy.takeIf { it.exists() }?.readText() }
        guard.hold(database)
        androidDeletes()

        assertEquals(1, background.size)
        background.removeFirst()()
        assertEquals("every route", heard)
        // At once: an app that ends a moment later has the copy.
        assertEquals(emptyList<Long>(), slept)
        // Lost until it was written: an app that ends in between says so.
        assertEquals(listOf(false, true, false), lost)
    }

    @Test
    fun `an app that noticed by itself is not told again`() {
        var heard = 0
        guard.addListener { heard += 1 }
        guard.hold(database)
        androidDeletes()
        assertTrue(guard.rescue(database))

        background.removeFirst()()
        assertEquals(0, heard)
        assertEquals(listOf(false, false), lost)
        assertEquals(emptyList<Long>(), slept)
    }

    @Test
    fun `a file by that name that is deleted beside an open database changes nothing`() {
        guard.hold(database)
        tell!!(NameChange.DATABASE_GONE)
        assertEquals(0, background.size)
        assertFalse(damagedCopy.exists())
        assertEquals(emptyList<Long>(), slept)
    }

    @Test
    fun `what could not be written is reported lost and tried again`() {
        log.writeText("log")
        guard.hold(database)
        androidDeletes()
        // Something that cannot be replaced lies where the copy is written.
        val obstacle = File("${damagedCopy.absolutePath}.copying")
        File(obstacle, "kept").apply { parentFile!!.mkdirs() }.writeText("x")

        assertFalse(guard.rescue(database))
        assertEquals(true, lost.last())
        assertFalse(damagedCopy.exists())

        obstacle.deleteRecursively()
        assertTrue(guard.rescue(database))
        assertEquals("every route", damagedCopy.readText())
        assertEquals("log", logOf(damagedCopy).readText())
        assertEquals(false, lost.last())
    }

    private fun unfinished(suffix: String) = File("${damagedCopy.absolutePath}$suffix")

    @Test
    fun `what an app that ended had written out becomes the damaged copy`() {
        unlink(database)
        unfinished(".copying").writeText("the pages it got to")
        logOf(unfinished(".copying")).writeText("and some of the log")

        assertTrue(guard.adopt(database))
        assertEquals("the pages it got to", damagedCopy.readText())
        assertEquals("and some of the log", logOf(damagedCopy).readText())
        assertEquals(listOf(damagedCopy.name, logOf(damagedCopy).name, unread.name), files())
        assertEquals(listOf(damagedCopy.name), settled)
        assertEquals(now, damagedCopy.lastModified())
        // Once.
        assertFalse(guard.adopt(database))
    }

    @Test
    fun `what was written of a database the app may have deleted itself is dropped`() {
        unlink(database)
        unfinished(".checking").writeText("the pages it got to")
        File("${unfinished(".checking").absolutePath}-journal").writeText("left by the check")

        assertFalse(guard.adopt(database))
        assertEquals(emptyList<String>(), files())
    }

    @Test
    fun `an unfinished copy waits while the deleted database is still open here`() {
        guard.hold(database)
        androidDeletes()
        unfinished(".copying").writeText("half")

        assertFalse(guard.adopt(database))
        assertTrue(guard.rescue(database))
        assertEquals("every route", damagedCopy.readText())
        assertFalse(JournalRecovery.olderFile(database).exists())
    }

    @Test
    fun `placing the database takes over what an app that ended had written out`() {
        val noBackup = File(folder.root, "no_backup").apply { mkdirs() }
        val protected = File(noBackup, database.name)
        File("${JournalRecovery.damagedFile(protected).absolutePath}.copying").writeText("the pages it got to")

        val placed = RouteDatabaseLocation.resolve(
            usual = database.also { it.delete() },
            noBackupFolder = noBackup,
            includeInBackup = false,
            settle = { "delete" },
            isDamaged = { false },
            guard = guard,
        )
        assertEquals(protected, placed.file)
        assertEquals("the pages it got to", JournalRecovery.damagedFile(protected).readText())
        assertTrue(JournalRecovery.unreadMark(JournalRecovery.damagedFile(protected)).exists())
    }

    @Test
    fun `a new database at the same place is the one kept from then on`() {
        log.writeText("old log")
        guard.hold(database)
        // Set aside on purpose and replaced: the open file is the old one.
        opened.clear()
        database.writeText("routes since")
        log.writeText("log since")
        guard.hold(database)
        assertEquals(1, watching)

        androidDeletes()
        assertTrue(guard.rescue(database))
        assertEquals("routes since", damagedCopy.readText())
        assertEquals("log since", logOf(damagedCopy).readText())
    }

    @Test
    fun `a deleted database nobody asked about is written out before the next one is kept`() {
        guard.hold(database)
        androidDeletes()
        // The app opened a new, empty database in its place.
        database.writeText("new")

        guard.hold(database)
        assertEquals("every route", damagedCopy.readText())
        assertEquals("new", database.readText())
    }

    @Test
    fun `setting aside what Android deleted brings it back and leaves the new database`() {
        guard.hold(database)
        androidDeletes()
        database.writeText("new")

        assertTrue(RouteDatabaseLocation.setAside(database, guard))
        assertEquals("every route", damagedCopy.readText())
        assertEquals("new", database.readText())
        assertFalse(JournalRecovery.olderFile(database).exists())
    }

    @Test
    fun `setting aside after the folder had it written out leaves the copies as they are`() {
        JournalRecovery.olderFile(database).writeText("routes of last week")
        guard.hold(database)
        androidDeletes()
        // The folder was faster than the app.
        background.removeFirst()()
        assertEquals("every route", damagedCopy.readText())
        File("${database.absolutePath}-journal").writeText("left behind")

        assertTrue(RouteDatabaseLocation.setAside(database, guard))
        assertEquals("every route", damagedCopy.readText())
        assertEquals("routes of last week", JournalRecovery.olderFile(database).readText())
        assertEquals(
            listOf(damagedCopy.name, JournalRecovery.olderFile(database).name, unread.name),
            files(),
        )
    }

    @Test
    fun `placing the database brings back what Android deleted since it was opened`() {
        val noBackup = File(folder.root, "no_backup")
        val protected = File(noBackup, database.name)
        noBackup.mkdirs()
        protected.writeText("every route")
        guard.hold(protected)
        unlink(protected)
        tell!!(NameChange.DATABASE_GONE)

        val placed = RouteDatabaseLocation.resolve(
            usual = database.also { it.delete() },
            noBackupFolder = noBackup,
            includeInBackup = false,
            settle = { "delete" },
            isDamaged = { false },
            guard = guard,
        )
        assertEquals(protected, placed.file)
        assertFalse(protected.exists())
        assertEquals("every route", JournalRecovery.damagedFile(protected).readText())
    }
}
