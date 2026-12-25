package com.samir.flutter_background_location

import java.io.File

/**
 * The files of a journal that SQLite can no longer read. Android's default
 * handler deletes such a database, and with it fixes that were never handed to
 * Dart. It is set aside instead, its readable fixes move to a fresh journal
 * ([PendingLocationStore.salvageFrom]), and recording continues.
 *
 * One damaged copy is kept, beside the journal, until a route's native data is
 * deleted or [KEEP_MS] has passed.
 */
internal object JournalRecovery {
    // [RouteDatabaseLocation] sets a damaged route database aside the same way.
    const val KEEP_MS = 30L * 24L * 60L * 60L * 1_000L

    // SQLite finds a database's log by name, so both files move together.
    private val sidecars = listOf("-wal", "-journal")

    fun damagedFile(database: File): File = File("${database.absolutePath}.damaged")

    /**
     * Moves [database] and its log aside, as the damaged copy of
     * [replacement]; true when the path is free again.
     */
    fun setAside(database: File, replacement: File = database): Boolean {
        val damaged = damagedFile(replacement)
        deleteDamaged(replacement)
        // Shared memory only indexes the log and is rebuilt from it.
        File("${database.absolutePath}-shm").delete()
        for (suffix in sidecars) {
            val sidecar = File("${database.absolutePath}$suffix")
            if (sidecar.exists() && !sidecar.renameTo(File("${damaged.absolutePath}$suffix"))) {
                sidecar.delete()
            }
        }
        if (!database.exists()) return true
        if (!database.renameTo(damaged)) return false
        // The copy's age counts from now, not from the last write to it.
        damaged.setLastModified(System.currentTimeMillis())
        return true
    }

    fun deleteDamaged(database: File) {
        val damaged = damagedFile(database)
        for (suffix in listOf("", "-shm") + sidecars) File("${damaged.absolutePath}$suffix").delete()
    }

    fun deleteExpired(database: File, nowMs: Long) {
        val damaged = damagedFile(database)
        if (damaged.exists() && nowMs - damaged.lastModified() > KEEP_MS) deleteDamaged(database)
    }
}

/**
 * Reads the rows of a damaged table around the pages nobody can read.
 */
internal object DamagedTableReader {
    // Enough to step around many damaged pages; a table whose root is damaged
    // fails everywhere and must not keep the caller waiting.
    private const val MAXIMUM_FAILURES = 2_000

    /**
     * Calls [read] for the row IDs from [first] to [last], in order. A range
     * that throws is halved until the rows that cannot be read stand alone, so
     * [read] can see a row twice.
     */
    fun readAround(first: Long, last: Long, read: (LongRange) -> Unit) {
        val waiting = ArrayDeque(listOf(first..last))
        var failures = 0
        while (failures < MAXIMUM_FAILURES) {
            val range = waiting.removeFirstOrNull() ?: return
            try {
                read(range)
            } catch (_: Exception) {
                failures += 1
                if (range.first >= range.last) continue
                val middle = range.first + (range.last - range.first) / 2
                waiting.addFirst(middle + 1..range.last)
                waiting.addFirst(range.first..middle)
            }
        }
    }
}

/**
 * Retry policy for a fix the journal could not store. A single I/O error used
 * to end the route; it is tried again, in order, before capture stops. A full
 * journal or an invalid fix fails the same way every time.
 */
internal object JournalRetryPolicy {
    private val delaysMs = longArrayOf(100L, 1_000L, 3_000L)

    val maximumAttempts: Int get() = delaysMs.size

    fun isRetryable(error: Exception): Boolean =
        error !is PendingLocationCapacityException && error !is IllegalArgumentException

    /** Delay before retry number [attempt] (from 1), or null when exhausted. */
    fun delayMs(attempt: Int): Long? = delaysMs.getOrNull(attempt - 1)
}
