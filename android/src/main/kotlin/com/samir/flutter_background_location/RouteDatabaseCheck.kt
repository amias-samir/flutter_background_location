package com.samir.flutter_background_location

import android.content.Context
import android.content.SharedPreferences
import android.database.DatabaseErrorHandler
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteDatabaseCorruptException
import android.os.SystemClock
import java.io.File

/**
 * Looks for damage in the route database before a read stumbles over it:
 * Android's default handler, which the opening code uses, answers the first
 * damaged page by deleting the whole file.
 *
 * SQLite reads all of the file for it, so once a day is enough, and once more
 * after the phone was switched on: a battery that ran empty in the middle of
 * writing is the likeliest cause. Only a file of ordinary size is checked
 * while the app waits to open it.
 */
internal class RouteDatabaseCheck(
    private val lastCheckMs: (File) -> Long,
    private val remember: (File, Long) -> Unit,
    private val uptimeMs: () -> Long = SystemClock::elapsedRealtime,
    private val isHealthy: (File) -> Boolean? = ::quickCheck,
) {
    // By name, because the file can move into or out of the phone's backup.
    constructor(preferences: SharedPreferences) : this(
        lastCheckMs = { preferences.getLong(CHECKED_AT + it.name, 0L) },
        remember = { file, now -> preferences.edit().putLong(CHECKED_AT + file.name, now).apply() },
    )

    /** For a database that is about to be opened. */
    fun findsDamageBeforeOpening(database: File, nowMs: Long): Boolean =
        database.length() <= MAXIMUM_WAITING_BYTES && findsDamage(database, nowMs)

    /** False as well when it was checked lately, or cannot be told. */
    fun findsDamage(database: File, nowMs: Long): Boolean {
        // A clock that was set back checks again.
        val recently = 0L until minOf(INTERVAL_MS, uptimeMs())
        if (nowMs - lastCheckMs(database) in recently) return false
        return when (isHealthy(database)) {
            true -> {
                remember(database, nowMs)
                false
            }
            false -> true
            null -> false
        }
    }

    companion object {
        const val INTERVAL_MS = 24L * 60L * 60L * 1_000L

        /** Read and checked in about a third of a second. */
        const val MAXIMUM_WAITING_BYTES = 64L * 1_024L * 1_024L

        private const val PREFERENCES_NAME = "flutter_background_location_route_database"
        private const val CHECKED_AT = "checked_at:"

        fun of(context: Context) = RouteDatabaseCheck(
            context.applicationContext.getSharedPreferences(PREFERENCES_NAME, Context.MODE_PRIVATE),
        )

        private val keepDamagedFile = DatabaseErrorHandler { }

        /** Null when the file could not be checked: it is busy, or the phone is full. */
        private fun quickCheck(database: File): Boolean? = try {
            SQLiteDatabase.openDatabase(
                database.absolutePath,
                null,
                // Keeping the log on leaves the journal mode as it is.
                SQLiteDatabase.OPEN_READWRITE or SQLiteDatabase.NO_LOCALIZED_COLLATORS or
                    SQLiteDatabase.ENABLE_WRITE_AHEAD_LOGGING,
                keepDamagedFile,
            ).use { source ->
                source.rawQuery("PRAGMA quick_check(1)", null).use {
                    it.moveToFirst() && it.getString(0).equals("ok", ignoreCase = true)
                }
            }
        } catch (_: SQLiteDatabaseCorruptException) {
            false
        } catch (_: Exception) {
            null
        }
    }
}
