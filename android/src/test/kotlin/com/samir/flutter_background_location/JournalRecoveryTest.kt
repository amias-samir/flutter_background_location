package com.samir.flutter_background_location

import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class JournalRecoveryTest {
    @get:Rule
    val folder = TemporaryFolder()

    private val database get() = File(folder.root, "journal.db")
    private fun write(suffix: String, text: String) = File("${database.path}$suffix").writeText(text)
    private fun damaged(suffix: String = "") = File("${database.path}.damaged$suffix")

    @Test
    fun `a damaged journal and its log are kept and the path is free`() {
        write("", "rows")
        write("-wal", "log")
        write("-shm", "index")

        assertTrue(JournalRecovery.setAside(database))

        assertEquals("rows", damaged().readText())
        assertEquals("log", damaged("-wal").readText())
        assertEquals(2, folder.root.listFiles()!!.size)
    }

    @Test
    fun `a second damaged journal never takes the log of the first`() {
        write("", "first")
        write("-wal", "first log")
        JournalRecovery.setAside(database)
        write("", "second")

        assertTrue(JournalRecovery.setAside(database))

        assertEquals("second", damaged().readText())
        assertFalse(damaged("-wal").exists())
    }

    @Test
    fun `the damaged copy is deleted on request or after thirty days`() {
        write("", "rows")
        JournalRecovery.setAside(database)
        val setAsideAt = damaged().lastModified()

        JournalRecovery.deleteExpired(database, setAsideAt + JournalRecovery.KEEP_MS)
        assertTrue(damaged().exists())
        JournalRecovery.deleteExpired(database, setAsideAt + JournalRecovery.KEEP_MS + 1L)
        assertFalse(damaged().exists())
    }
}

class DamagedTableReaderTest {
    private fun kept(last: Long, isDamaged: (Long) -> Boolean): Pair<Set<Long>, Int> {
        val rows = sortedSetOf<Long>()
        var reads = 0
        DamagedTableReader.readAround(1L, last) { range ->
            reads += 1
            // As Android does: nothing of a range with one damaged row.
            check(range.none(isDamaged))
            rows += range
        }
        return rows to reads
    }

    @Test
    fun `every readable row is found around damaged ones`() {
        val damaged = (300L..340L) + 900L
        val (rows, reads) = kept(1_000L) { it in damaged }
        assertEquals((1L..1_000L).toSet() - damaged.toSet(), rows)
        assertTrue("reads $reads", reads < 200)
    }

    @Test
    fun `a healthy table is read at once and an empty one not at all`() {
        assertEquals(1, kept(1_000L) { false }.second)
        assertEquals(emptySet<Long>(), kept(0L) { false }.first)
    }

    @Test
    fun `a table that cannot be read at all gives up soon`() {
        val (rows, reads) = kept(1L shl 20) { true }
        assertEquals(emptySet<Long>(), rows)
        assertTrue(reads <= 2_000)
    }
}

class JournalRetryPolicyTest {
    @Test
    fun `a storage error is retried a few times within seconds`() {
        assertTrue(JournalRetryPolicy.isRetryable(RuntimeException("disk I/O error")))
        assertTrue(JournalRetryPolicy.isRetryable(IllegalStateException("not stored")))
        val total = (1..JournalRetryPolicy.maximumAttempts).sumOf { JournalRetryPolicy.delayMs(it)!! }
        assertTrue(total in 1_000L..10_000L)
        assertNull(JournalRetryPolicy.delayMs(JournalRetryPolicy.maximumAttempts + 1))
    }

    @Test
    fun `a full journal or an invalid fix is not retried`() {
        assertFalse(JournalRetryPolicy.isRetryable(PendingLocationCapacityException("full")))
        assertFalse(JournalRetryPolicy.isRetryable(IllegalArgumentException("invalid")))
    }
}

class ProviderSilenceWatchTest {
    private val minute = 60_000L

    @Test
    fun `a silent provider is asked again ever less often`() {
        val watch = ProviderSilenceWatch().apply { reset(0L) }
        val attempts = (1..600).filter { watch.shouldRequestAgain(it * minute, 5_000L) }
        assertEquals(listOf(5, 15, 35, 75, 135, 195), attempts.take(6))
    }

    @Test
    fun `a delivery starts the wait again`() {
        val watch = ProviderSilenceWatch().apply { reset(0L) }
        assertTrue(watch.shouldRequestAgain(5 * minute, 5_000L))
        watch.reset(6 * minute)
        assertFalse(watch.shouldRequestAgain(10 * minute, 5_000L))
        assertTrue(watch.shouldRequestAgain(11 * minute, 5_000L))
    }

    @Test
    fun `a slow profile waits for its own interval`() {
        val watch = ProviderSilenceWatch().apply { reset(0L) }
        assertFalse(watch.shouldRequestAgain(19 * minute, 2 * minute))
        assertTrue(watch.shouldRequestAgain(20 * minute, 2 * minute))
    }
}
