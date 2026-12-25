package com.samir.flutter_background_location

import android.database.DatabaseErrorHandler
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteDatabaseCorruptException
import java.io.File

/**
 * Where the route database lives. Android backs up everything in the databases
 * folder; the no-backup folder is the only place a plugin can keep a file out
 * of it without asking every host for backup rules.
 *
 * An existing database is moved once. Any doubt keeps the file where it is:
 * a route in a backup is better than a route nobody finds again.
 *
 * A database SQLite can no longer read is set aside ([JournalRecovery]) and a
 * new one starts. Left in place, the opening code would let Android's default
 * handler delete it.
 */
internal object RouteDatabaseLocation {
    // One process can hold several Flutter engines, each opening the database.
    private val lock = Any()

    /**
     * Returns the file to open for the database whose usual place is [usual].
     * [settle] must fold the write-ahead log into the file it is given, leave
     * it closed, and throw when it cannot. [isDamaged] is whether SQLite can
     * no longer read a file.
     */
    fun resolve(
        usual: File,
        noBackupFolder: File,
        includeInBackup: Boolean,
        settle: (File) -> Unit = ::foldLogIntoDatabase,
        isDamaged: (File) -> Boolean = ::isUnreadable,
        nowMs: Long = System.currentTimeMillis(),
    ): File = synchronized(lock) {
        val protected = File(noBackupFolder, usual.name)
        val wanted = if (includeInBackup) usual else protected
        val other = if (includeInBackup) protected else usual
        wanted.parentFile?.mkdirs()
        for (file in listOf(wanted, other)) JournalRecovery.deleteExpired(file, nowMs)
        val current = if (!wanted.exists() && other.exists()) other else wanted
        if (current.exists() && isDamaged(current)) {
            // Beside the new database, so the copy follows the backup choice.
            JournalRecovery.setAside(current, replacement = wanted)
        }
        if (current == wanted || !current.exists()) return wanted
        try {
            settle(other)
            // SQLite deletes the log when the last connection closes. One that
            // is left belongs to a database somebody else still has open.
            if (sidecar(other, "-wal").exists()) return other
            if (sidecar(other, "-journal").length() > 0L) return other
            if (!other.renameTo(wanted)) return other
            for (suffix in listOf("-shm", "-journal")) sidecar(other, suffix).delete()
            wanted
        } catch (_: Exception) {
            if (other.exists()) other else wanted
        }
    }

    private fun sidecar(database: File, suffix: String): File =
        File("${database.absolutePath}$suffix")

    private fun foldLogIntoDatabase(database: File) {
        SQLiteDatabase.openDatabase(
            database.absolutePath,
            null,
            // Never creates a file, and adds no Android metadata to it.
            SQLiteDatabase.OPEN_READWRITE or SQLiteDatabase.NO_LOCALIZED_COLLATORS,
            keepDamagedFile,
        ).use { source ->
            source.rawQuery("PRAGMA wal_checkpoint(TRUNCATE)", null).use { it.moveToFirst() }
        }
    }

    private fun isUnreadable(database: File): Boolean = try {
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
