package com.samir.flutter_background_location

import java.io.File

/**
 * The files of a journal that SQLite can no longer read. Android's default
 * handler deletes such a database, and with it fixes that were never handed to
 * Dart. It is set aside instead, its readable fixes move to a fresh journal
 * ([PendingLocationStore.salvageFrom]), and recording continues.
 *
 * One damaged copy is kept, beside the journal, until a route's native data is
 * deleted or [KEEP_MS] has passed. A copy of the route database is kept until
 * Dart has read it to the end ([unreadMark]), and for [KEEP_MS] after that.
 */
internal object JournalRecovery {
    // [RouteDatabaseLocation] sets a damaged route database aside the same way.
    const val KEEP_MS = 30L * 24L * 60L * 60L * 1_000L

    // SQLite finds a database's log by name, so both files move together.
    private val sidecars = listOf("-wal", "-journal")

    fun damagedFile(database: File): File = File("${database.absolutePath}.damaged")

    /**
     * The copy from [number] copies before that one; only the route database
     * keeps them, and Dart knows their names.
     */
    fun olderFile(database: File, number: Int = 1): File =
        File("${database.absolutePath}.damaged-older${if (number == 1) "" else "-$number"}")

    /**
     * The older copies that are there, the newest first. A number can be
     * missing in between, when the app ended while the copies moved on.
     */
    fun olderFiles(database: File): List<File> {
        val first = olderFile(database).name
        return database.absoluteFile.parentFile?.list().orEmpty()
            .mapNotNull { name ->
                when {
                    name == first -> 1
                    name.startsWith("$first-") -> name.removePrefix("$first-").toIntOrNull()
                    else -> null
                }
            }
            .sorted()
            .map { olderFile(database, it) }
    }

    /**
     * Lies beside a copy of the route database from the moment it is set aside
     * until Dart has read every route out of it, and Dart deletes it then.
     * While it is there the copy does not get older: its routes are nowhere
     * else.
     */
    fun unreadMark(copy: File): File = File("${copy.absolutePath}.unread")

    /**
     * Moves [database] and its log aside, as the damaged copy of
     * [replacement]; true when the path is free again. [unread] is for a
     * database somebody still has to read.
     */
    fun setAside(database: File, replacement: File = database, unread: Boolean = false): Boolean {
        val damaged = damagedFile(replacement)
        deleteDamaged(replacement)
        // Before the copy: it is never there without its mark.
        if (unread && database.exists()) runCatching { unreadMark(damaged).createNewFile() }
        // Shared memory only indexes the log and is rebuilt from it.
        File("${database.absolutePath}-shm").delete()
        for (suffix in sidecars) {
            val sidecar = File("${database.absolutePath}$suffix")
            if (sidecar.exists() && !sidecar.renameTo(File("${damaged.absolutePath}$suffix"))) {
                sidecar.delete()
            }
        }
        if (!database.exists()) return true
        if (!database.renameTo(damaged)) {
            unreadMark(damaged).delete()
            return false
        }
        // The copy's age counts from now, not from the last write to it.
        damaged.setLastModified(System.currentTimeMillis())
        return true
    }

    /**
     * Makes room for the next copy. The copies before it move on, up to the
     * first place that is free or holds a copy whose routes were all read:
     * one nobody has read is never replaced.
     */
    fun keepOlder(database: File, replacement: File) {
        val damaged = damagedFile(database)
        if (!damaged.exists()) return
        val free = placeForOlder(replacement) { !it.exists() || !unreadMark(it).exists() }
        for (number in free downTo 2) {
            moveCopy(olderFile(replacement, number - 1), olderFile(replacement, number))
        }
        moveCopy(damaged, olderFile(replacement))
    }

    /** The first number whose place [isFree]. */
    private fun placeForOlder(database: File, isFree: (File) -> Boolean): Int =
        generateSequence(1) { it + 1 }.first { isFree(olderFile(database, it)) }

    /** Moves the copies beside [from] to [to], where none is replaced. */
    fun moveCopies(from: File, to: File) {
        if (from == to) return
        if (!damagedFile(to).exists()) moveCopy(damagedFile(from), damagedFile(to))
        for (copy in olderFiles(from)) {
            moveCopy(copy, olderFile(to, placeForOlder(to) { !it.exists() }))
        }
    }

    /** Moves a [copy] with its log; one that is already at [place] goes. */
    fun moveCopy(copy: File, place: File) {
        if (!copy.exists()) return
        deleteCopy(place)
        // The mark first, the copy last: wherever this ends, a copy nobody
        // has read has its mark.
        if (unreadMark(copy).exists()) runCatching { unreadMark(place).createNewFile() }
        for (suffix in sidecars + "") {
            File("${copy.absolutePath}$suffix").renameTo(File("${place.absolutePath}$suffix"))
        }
        if (!copy.exists()) unreadMark(copy).delete()
    }

    fun deleteDamaged(database: File) = deleteCopy(damagedFile(database))

    private fun deleteCopy(copy: File) {
        for (suffix in listOf("", "-shm") + sidecars) File("${copy.absolutePath}$suffix").delete()
        unreadMark(copy).delete()
    }

    fun deleteExpired(database: File, nowMs: Long) {
        for (copy in listOf(damagedFile(database)) + olderFiles(database)) {
            if (!copy.exists()) continue
            if (unreadMark(copy).exists()) {
                // Its time begins when it has been read.
                copy.setLastModified(nowMs)
            } else if (nowMs - copy.lastModified() > KEEP_MS) {
                deleteCopy(copy)
            }
        }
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
