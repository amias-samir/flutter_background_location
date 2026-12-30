package com.samir.flutter_background_location

import java.io.File
import java.io.RandomAccessFile
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class RouteDatabaseCheckTest {
    @get:Rule
    val folder = TemporaryFolder()

    private lateinit var database: File
    private val lastCheckMs = mutableMapOf<String, Long>()
    private var uptimeMs = 30 * RouteDatabaseCheck.INTERVAL_MS
    private var healthy: Boolean? = true
    private var checks = 0
    private var limitMs: Long? = null
    private val now = 1_800_000_000_000L

    private val check = RouteDatabaseCheck(
        lastCheckMs = { lastCheckMs[it.name] ?: 0L },
        remember = { file, now -> lastCheckMs[file.name] = now },
        uptimeMs = { uptimeMs },
    ) { _, limit ->
        checks += 1
        limitMs = limit
        healthy
    }

    @Before
    fun setUp() {
        database = folder.newFile("routes.sqlite")
    }

    @Test
    fun `a healthy database is checked once a day`() {
        assertFalse(check.findsDamageBeforeOpening(database, now))
        assertFalse(check.findsDamage(database, now + RouteDatabaseCheck.INTERVAL_MS - 1))
        assertEquals(1, checks)
        assertFalse(check.findsDamage(database, now + RouteDatabaseCheck.INTERVAL_MS))
        assertEquals(2, checks)
    }

    @Test
    fun `every database is checked for itself`() {
        assertFalse(check.findsDamage(database, now))
        healthy = false
        assertTrue(check.findsDamage(folder.newFile("other.sqlite"), now))
        assertFalse(check.findsDamage(database, now))
    }

    @Test
    fun `a phone that was switched on again checks again`() {
        assertFalse(check.findsDamage(database, now))
        uptimeMs = 60_000L
        assertFalse(check.findsDamage(database, now + 59_999L))
        assertEquals(1, checks)
        // Switched on after the check: it ran 10 minutes ago, the phone for one.
        healthy = false
        assertTrue(check.findsDamage(database, now + 600_000L))
    }

    @Test
    fun `damage is found again until the file is replaced`() {
        healthy = false
        assertTrue(check.findsDamage(database, now))
        assertTrue(check.findsDamage(database, now + 1))
    }

    @Test
    fun `a busy database is neither damaged nor checked`() {
        healthy = null
        assertFalse(check.findsDamage(database, now))
        healthy = false
        assertTrue(check.findsDamage(database, now + 1))
    }

    @Test
    fun `a large database is checked before it opens too`() {
        healthy = false
        RandomAccessFile(database, "rw").use { it.setLength(65L * 1_024L * 1_024L) }
        assertTrue(check.findsDamageBeforeOpening(database, now))
        assertEquals(1, checks)
    }

    @Test
    fun `only the check before opening has a time limit`() {
        check.findsDamageBeforeOpening(database, now)
        assertEquals(RouteDatabaseCheck.WAITING_LIMIT_MS, limitMs)
        check.findsDamage(database, now + RouteDatabaseCheck.INTERVAL_MS)
        assertEquals(null, limitMs)
    }

    @Test
    fun `a check that ran out of time is done again after the opening`() {
        healthy = null
        assertFalse(check.findsDamageBeforeOpening(database, now))
        healthy = false
        assertTrue(check.findsDamage(database, now + 1))
        assertEquals(2, checks)
    }

    @Test
    fun `a clock that was set back checks again`() {
        check.findsDamage(database, now)
        check.findsDamage(database, now - 60_000L)
        assertEquals(2, checks)
    }
}
