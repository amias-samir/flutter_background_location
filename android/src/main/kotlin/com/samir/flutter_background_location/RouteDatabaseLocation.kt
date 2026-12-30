package com.samir.flutter_background_location

import android.database.DatabaseErrorHandler
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteDatabaseCorruptException
import android.database.sqlite.SQLiteDatabaseLockedException
import java.io.File

/**
 * Where the route database lives. Android backs up everything in the databases
 * folder; the no-backup folder is the only place a plugin can keep a file out
 * of it without asking every host for backup rules.
 *
 * An existing database is moved once. Any doubt keeps the file where it is:
 * a route in a backup is better than a route nobody finds again.
 *
 * A database with damage is set aside ([JournalRecovery]) and a new one starts,
 * into which Dart copies what it can still read. Left in place, the opening
 * code would let Android's default handler delete it. Dart looks for the
 * damaged copies beside the database, so they go where it goes.
 */
internal object RouteDatabaseLocation {
    /** Somebody else has the database open, so its files may still change. */
    const val OPEN_ELSEWHERE = "open_elsewhere"

    /** Its log could not be folded into it. */
    const val LOG_NOT_SETTLED = "log_not_settled"

    /** The file system refused to move it. */
    const val RENAME_FAILED = "rename_failed"

    /** The [file] to open, and the [reason] when it is not where it should be. */
    data class Placement(val file: File, val reason: String? = null) {
        fun toMap(): Map<String, Any?> = linkedMapOf(
            "path" to file.absolutePath,
            "backupProtected" to (reason == null),
            "reason" to reason,
        )
    }

    // One process can hold several Flutter engines, each opening the database.
    // [RouteDatabaseGuard] takes the same lock for the files it keeps open.
    internal val lock = Any()

    /**
     * Finds the database whose usual place is [usual], and moves it when the
     * backup choice wants it elsewhere. [settle] must fold the log into the
     * file it is given, leave it closed, and return its journal mode: only the
     * last connection can turn the log off. [isDamaged] is whether SQLite can
     * no longer read a file. Both read the file, so not on the main thread.
     *
     * Never throws: the caller would open the usual place then, and hide the
     * routes that are in the other one.
     */
    fun resolve(
        usual: File,
        noBackupFolder: File,
        includeInBackup: Boolean,
        settle: (File) -> String = ::settleLog,
        isDamaged: (File) -> Boolean = ::isUnreadable,
        nowMs: Long = System.currentTimeMillis(),
        guard: RouteDatabaseGuard? = null,
    ): Placement = synchronized(lock) {
        val protected = File(noBackupFolder, usual.name)
        val wanted = if (includeInBackup) usual else protected
        val other = if (includeInBackup) protected else usual
        fun current() = if (!wanted.exists() && other.exists()) other else wanted
        try {
            wanted.parentFile?.mkdirs()
            for (file in listOf(wanted, other)) JournalRecovery.deleteExpired(file, nowMs)
            // What Android deleted while the app had it open comes back as
            // the damaged copy, before a new database takes its place.
            for (file in listOf(wanted, other)) guard?.rescue(file, replacement = wanted)
            // And what an app that ended in the middle of that had written.
            for (file in listOf(wanted, other)) guard?.adopt(file, replacement = wanted)
            val current = current()
            if (current.exists() && isDamaged(current)) {
                // Beside the new database, so the copy follows the backup choice.
                setAside(current, replacement = wanted, settle)
            }
            val obstacle = if (current == other && other.exists()) move(other, wanted, settle) else null
            val place = if (obstacle == null) wanted else other
            moveCopies(if (place == wanted) other else wanted, place)
            Placement(place, obstacle)
        } catch (_: Exception) {
            Placement(current(), LOG_NOT_SETTLED)
        }
    }

    /**
     * Moves the closed, damaged [database] aside; true when its place is free.
     * A database Android deleted at the damaged page is written out by
     * [guard] instead, and whatever has its place by now stays.
     */
    fun setAside(database: File, guard: RouteDatabaseGuard? = null): Boolean = synchronized(lock) {
        if (guard?.rescue(database) == true) return true
        guard?.release()
        if (!database.exists()) {
            // Deleted, and written out before or lost: nothing is left to
            // set aside, and the copies that are there stay what they are.
            for (suffix in sidecars) sidecar(database, suffix).delete()
            return true
        }
        setAside(database, replacement = database, ::settleLog)
    }

    /** Folds the log of a closed database into it. */
    internal fun settle(database: File) {
        settleLog(database)
    }

    private fun setAside(database: File, replacement: File, settle: (File) -> String): Boolean {
        // Dart may still have routes to read from the copy before this one.
        for (place in setOf(database, replacement)) JournalRecovery.keepOlder(place, replacement)
        if (!JournalRecovery.setAside(database, replacement, unread = true)) return false
        try {
            // Dart reads the copy without a log, which older versions of
            // SQLite cannot use in a file they may only read.
            settle(JournalRecovery.damagedFile(replacement))
        } catch (_: Exception) {
            // Too damaged for SQLite: its pages can still be read one by one.
        }
        return true
    }

    private fun moveCopies(from: File, to: File) {
        for (copy in listOf(JournalRecovery::damagedFile, JournalRecovery::olderFile)) {
            if (!copy(to).exists()) JournalRecovery.moveCopy(copy(from), copy(to))
        }
    }

    /**
     * Moves one closed file. None of its files is deleted before the rename,
     * so ending anywhere leaves the whole database in one of the two places.
     * Returns why it could not be moved, or null.
     */
    private fun move(from: File, to: File, settle: (File) -> String): String? {
        val journalMode = try {
            settle(from)
        } catch (_: Exception) {
            return LOG_NOT_SETTLED
        }
        if (!journalMode.equals(SETTLED_JOURNAL_MODE, ignoreCase = true) ||
            sidecar(from, "-wal").exists() ||
            isLiveJournal(sidecar(from, "-journal"))
        ) {
            return OPEN_ELSEWHERE
        }
        // Left by a database that is gone; SQLite would apply it to this one.
        for (suffix in sidecars) sidecar(to, suffix).delete()
        if (!from.renameTo(to)) return RENAME_FAILED
        for (suffix in sidecars) sidecar(from, suffix).delete()
        return null
    }

    /**
     * Whether a rollback journal belongs to a transaction that is not over.
     * Some journal modes end one by zeroing the header and keep the file.
     */
    private fun isLiveJournal(journal: File): Boolean = try {
        journal.length() > 0L && journal.inputStream().use { it.read() } > 0
    } catch (_: Exception) {
        true
    }

    private fun sidecar(database: File, suffix: String): File =
        File("${database.absolutePath}$suffix")

    private val sidecars = listOf("-wal", "-shm", "-journal")

    /** The mode without a log, in which a finished transaction leaves no file. */
    private const val SETTLED_JOURNAL_MODE = "delete"

    private fun settleLog(database: File): String = try {
        SQLiteDatabase.openDatabase(
            database.absolutePath,
            null,
            // Never creates a file, and adds no Android metadata to it.
            SQLiteDatabase.OPEN_READWRITE or SQLiteDatabase.NO_LOCALIZED_COLLATORS,
            keepDamagedFile,
        ).use { source ->
            source.rawQuery("PRAGMA wal_checkpoint(TRUNCATE)", null).use { it.moveToFirst() }
            source.rawQuery("PRAGMA journal_mode=DELETE", null).use {
                if (it.moveToFirst()) it.getString(0).orEmpty() else ""
            }
        }
    } catch (_: SQLiteDatabaseLockedException) {
        "locked"
    }

    fun isUnreadable(database: File): Boolean = try {
        SQLiteDatabase.openDatabase(
            database.absolutePath,
            null,
            // Keeping the log on leaves the journal mode as it is.
            SQLiteDatabase.OPEN_READWRITE or SQLiteDatabase.NO_LOCALIZED_COLLATORS or
                SQLiteDatabase.ENABLE_WRITE_AHEAD_LOGGING,
            keepDamagedFile,
        ).use { source ->
            source.rawQuery("SELECT count(*) FROM sqlite_master", null).use { it.moveToFirst() }
        }
        false
    } catch (_: SQLiteDatabaseCorruptException) {
        true
    } catch (_: Exception) {
        // Busy or out of space: the file may be fine.
        false
    }

    /** Android's default handler deletes a damaged database. */
    private val keepDamagedFile = DatabaseErrorHandler { }
}
