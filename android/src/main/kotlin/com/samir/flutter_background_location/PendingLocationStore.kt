package com.samir.flutter_background_location

import android.content.ContentValues
import android.content.Context
import android.database.Cursor
import android.database.DatabaseErrorHandler
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteDatabaseCorruptException
import android.database.sqlite.SQLiteException
import java.io.Closeable
import java.io.File
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit

internal data class PendingLocationPage(
    val events: List<Map<String, Any?>>,
    val nextCursor: String?,
    val hasMore: Boolean,
    val encodedBytes: Int,
    val remainingCount: Int,
) {
    fun toMap(): Map<String, Any?> = linkedMapOf(
        "events" to events,
        "nextCursor" to nextCursor,
        "hasMore" to hasMore,
        "encodedBytes" to encodedBytes,
        "remainingCount" to remainingCount,
    )
}

internal data class PendingLocationJournalStats(
    val pendingRows: Int,
    val pendingPayloadBytes: Long,
    val pageSizeBytes: Long,
    val pageCount: Long,
    val freelistPages: Long,
    val livePages: Long,
    val walBytes: Long,
    val unreadableRows: Int,
    val maintenanceResult: String,
) {
    val liveDatabaseBytes: Long
        get() = livePages * pageSizeBytes

    fun toMap(): Map<String, Any?> = linkedMapOf(
        "pendingRows" to pendingRows,
        "pendingPayloadBytes" to pendingPayloadBytes,
        "pageSizeBytes" to pageSizeBytes,
        "pageCount" to pageCount,
        "freelistPages" to freelistPages,
        "livePages" to livePages,
        "liveDatabaseBytes" to liveDatabaseBytes,
        "walBytes" to walBytes,
        "unreadableRows" to unreadableRows,
        "maintenanceResult" to maintenanceResult,
    )
}

/**
 * A small native hand-off journal for fixes captured while no Flutter engine is
 * listening. The database lives in noBackupFilesDir because coordinates are
 * sensitive and must not enter Android Auto Backup.
 *
 * Rows are deleted only through [acknowledge]. When the explicit safety bound
 * is reached, [enqueue] throws and capture is stopped rather than silently
 * discarding an unacknowledged fix. A row nobody can decode is moved to a table
 * of its own, where it no longer blocks the fixes behind it.
 *
 * The journal also counts every fix it was given, per capture generation, so
 * that Dart can tell whether each one arrived ([fixCounts]).
 */
internal class PendingLocationStore(context: Context) : Closeable {
    private val databaseFile = File(context.noBackupFilesDir, DATABASE_NAME)
    private val database: SQLiteDatabase

    // PendingLocationCoordinator owns the only store, so no other writer can
    // change the table behind these counters; diagnostics resynchronize them.
    private val counters = JournalCounters(MAX_PENDING_ROWS, MAX_DATABASE_BYTES)
    private var lastReclaimCheckAt = Long.MIN_VALUE / 2

    init {
        databaseFile.parentFile?.mkdirs()
        database = SQLiteDatabase.openDatabase(
            databaseFile.absolutePath,
            null,
            SQLiteDatabase.OPEN_READWRITE or SQLiteDatabase.CREATE_IF_NECESSARY,
            keepDamagedFile,
        )
        try {
            prepare()
        } catch (error: Exception) {
            runCatching { database.close() }
            throw error
        }
    }

    private fun prepare() {
        database.enableWriteAheadLogging()
        overwriteDeletedRows()
        database.execSQL("PRAGMA auto_vacuum = INCREMENTAL")
        database.execSQL(
            """
            CREATE TABLE IF NOT EXISTS $TABLE_PENDING_LOCATIONS (
                event_id TEXT PRIMARY KEY NOT NULL,
                track_id TEXT NOT NULL,
                captured_at INTEGER NOT NULL,
                payload TEXT NOT NULL,
                created_at INTEGER NOT NULL,
                journal_sequence INTEGER NOT NULL UNIQUE
            )
            """.trimIndent(),
        )
        migrateToSequenceSchema()
        database.execSQL(
            "CREATE UNIQUE INDEX IF NOT EXISTS pending_locations_sequence " +
                "ON $TABLE_PENDING_LOCATIONS($COLUMN_JOURNAL_SEQUENCE)",
        )
        database.execSQL(
            """
            CREATE TABLE IF NOT EXISTS $TABLE_FIX_COUNTS (
                capture_generation_id TEXT PRIMARY KEY NOT NULL,
                track_id TEXT NOT NULL,
                fix_count INTEGER NOT NULL
            )
            """.trimIndent(),
        )
        database.execSQL(
            """
            CREATE TABLE IF NOT EXISTS $TABLE_UNREADABLE_LOCATIONS (
                event_id TEXT PRIMARY KEY NOT NULL,
                track_id TEXT NOT NULL,
                payload TEXT NOT NULL,
                set_aside_at INTEGER NOT NULL
            )
            """.trimIndent(),
        )
        database.delete(
            TABLE_UNREADABLE_LOCATIONS,
            "$COLUMN_SET_ASIDE_AT < ?",
            arrayOf("${System.currentTimeMillis() - JournalRecovery.KEEP_MS}"),
        )
        database.version = JOURNAL_SCHEMA_VERSION
        loadCounters()
    }

    @Synchronized
    fun enqueue(event: Map<String, Any?>): Boolean {
        val eventId = event["eventId"] as? String
            ?: throw IllegalArgumentException("A pending fix requires an eventId.")
        val trackId = event["trackId"] as? String
            ?: throw IllegalArgumentException("A pending fix requires a trackId.")
        val capturedAt = (event["timestamp"] as? Number)?.toLong()
            ?: throw IllegalArgumentException("A pending fix requires a timestamp.")
        require(eventId.isNotBlank() && eventId.length <= MAX_IDENTIFIER_LENGTH)
        require(trackId.isNotBlank() && trackId.length <= MAX_IDENTIFIER_LENGTH)

        val payload = encode(event)
        // Bytes, as SQLite's length(CAST(payload AS BLOB)) counts them; the
        // counters used UTF-16 units and drifted on non-BMP text.
        val payloadBytes = payload.toByteArray(Charsets.UTF_8).size
        if (payloadBytes > MAX_PAYLOAD_BYTES) {
            throw PendingLocationCapacityException("A native location event exceeded its safety limit.")
        }

        if (isAtCapacity(performMaintenance = false)) {
            // A duplicate provider-fix identity is already durable, even when
            // the queue is full.
            if (contains(eventId)) return false
            if (isAtCapacity(performMaintenance = true)) {
                throw PendingLocationCapacityException(
                    "The native pending-location queue is full; reconnect the app to persist pending fixes.",
                )
            }
        }

        val sequence = counters.nextSequence()
        val values = ContentValues().apply {
            put(COLUMN_EVENT_ID, eventId)
            put(COLUMN_TRACK_ID, trackId)
            put(COLUMN_CAPTURED_AT, capturedAt)
            put(COLUMN_PAYLOAD, payload)
            put(COLUMN_CREATED_AT, System.currentTimeMillis())
            put(COLUMN_JOURNAL_SEQUENCE, sequence)
        }
        var inserted = false
        database.beginTransaction()
        try {
            // IGNORE reports a duplicate provider-fix identity as -1, which
            // keeps a flush/current-location overlap from being emitted twice
            // before Dart acknowledges the first row.
            val rowId = database.insertWithOnConflict(
                TABLE_PENDING_LOCATIONS,
                null,
                values,
                SQLiteDatabase.CONFLICT_IGNORE,
            )
            if (rowId == -1L && !contains(eventId)) {
                throw IllegalStateException("The native pending-location fix could not be stored.")
            }
            inserted = rowId != -1L
            if (inserted) countFix(trackId, event["captureGenerationId"] as? String)
            database.setTransactionSuccessful()
        } finally {
            database.endTransaction()
        }
        if (inserted) counters.recordInsert(sequence, payloadBytes)
        return inserted
    }

    /** Counts the fix the running transaction inserted. */
    private fun countFix(trackId: String, generationId: String?) {
        if (generationId.isNullOrBlank()) return
        val counted = database.compileStatement(
            "UPDATE $TABLE_FIX_COUNTS SET $COLUMN_FIX_COUNT = $COLUMN_FIX_COUNT + 1 " +
                "WHERE $COLUMN_CAPTURE_GENERATION_ID = ?",
        ).use { statement ->
            statement.bindString(1, generationId)
            statement.executeUpdateDelete()
        }
        if (counted > 0) return
        database.insertOrThrow(
            TABLE_FIX_COUNTS,
            null,
            ContentValues().apply {
                put(COLUMN_CAPTURE_GENERATION_ID, generationId)
                put(COLUMN_TRACK_ID, trackId)
                put(COLUMN_FIX_COUNT, 1L)
            },
        )
        database.execSQL(
            "DELETE FROM $TABLE_FIX_COUNTS WHERE rowid NOT IN " +
                "(SELECT rowid FROM $TABLE_FIX_COUNTS ORDER BY rowid DESC LIMIT $MAX_COUNTED_GENERATIONS)",
        )
    }

    /**
     * How many fixes of [trackId] the journal was ever given, per capture
     * generation, oldest first. Acknowledging a fix does not lower its count.
     */
    @Synchronized
    fun fixCounts(trackId: String): List<Map<String, Any?>> = database.query(
        TABLE_FIX_COUNTS,
        arrayOf(COLUMN_CAPTURE_GENERATION_ID, COLUMN_FIX_COUNT),
        "$COLUMN_TRACK_ID = ?",
        arrayOf(trackId),
        null,
        null,
        "rowid",
    ).use { rows ->
        buildList {
            while (rows.moveToNext()) {
                add(
                    linkedMapOf(
                        "captureGenerationId" to rows.getString(0),
                        "count" to rows.getLong(1),
                    ),
                )
            }
        }
    }

    @Synchronized
    fun pending(): List<Map<String, Any?>> {
        val events = ArrayList<Map<String, Any?>>()
        val unreadable = ArrayList<Long>()
        database.query(
            TABLE_PENDING_LOCATIONS,
            arrayOf(COLUMN_JOURNAL_SEQUENCE, COLUMN_PAYLOAD),
            null,
            null,
            null,
            null,
            "$COLUMN_JOURNAL_SEQUENCE ASC",
        ).use { rows ->
            while (rows.moveToNext()) {
                val event = textAt(rows, 1)?.let(::decodeOrNull)
                if (event == null) unreadable += rows.getLong(0) else events += event
            }
        }
        setUnreadableAside(unreadable)
        return events
    }

    @Synchronized
    fun page(cursor: String?, maxRecords: Int, maxEncodedBytes: Int): PendingLocationPage {
        val afterSequence = when {
            cursor == null -> 0L
            cursor.toLongOrNull() == null || cursor.toLong() < 0L ->
                throw PendingLocationCursorException("The native journal cursor is invalid.")
            else -> cursor.toLong()
        }
        val recordLimit = maxRecords.coerceIn(1, MAX_PAGE_RECORDS)
        val byteLimit = maxEncodedBytes.coerceIn(MIN_PAGE_BYTES, MAX_PAGE_BYTES)
        val events = ArrayList<Map<String, Any?>>()
        val unreadable = ArrayList<Long>()
        var encodedBytes = 0
        var lastSequence = afterSequence

        // A page without events would end the hand-over, so one that found
        // only unreadable rows reads on behind them.
        do {
            val readFrom = lastSequence
            database.rawQuery(
                """
                SELECT $COLUMN_JOURNAL_SEQUENCE, $COLUMN_PAYLOAD
                FROM $TABLE_PENDING_LOCATIONS
                WHERE $COLUMN_JOURNAL_SEQUENCE > ?
                ORDER BY $COLUMN_JOURNAL_SEQUENCE ASC
                LIMIT ?
                """.trimIndent(),
                arrayOf(readFrom.toString(), recordLimit.toString()),
            ).use { rows ->
                while (rows.moveToNext()) {
                    val payload = textAt(rows, 1)
                    val payloadBytes = payload?.toByteArray(Charsets.UTF_8)?.size ?: 0
                    if (events.isNotEmpty() && encodedBytes + payloadBytes > byteLimit) break

                    lastSequence = rows.getLong(0)
                    val event = payload?.let(::decodeOrNull)
                    if (event == null) {
                        unreadable += lastSequence
                    } else {
                        events += event
                        encodedBytes += payloadBytes
                    }
                }
            }
        } while (events.isEmpty() && lastSequence > readFrom)
        setUnreadableAside(unreadable)

        val remaining = countAfter(lastSequence)
        return PendingLocationPage(
            events = events,
            nextCursor = if (events.isEmpty()) null else lastSequence.toString(),
            hasMore = remaining > 0,
            encodedBytes = encodedBytes,
            remainingCount = remaining,
        )
    }

    /** The text in [column], or null when it holds none. */
    private fun textAt(rows: Cursor, column: Int): String? = try {
        rows.getString(column)
    } catch (_: SQLiteException) {
        null
    }

    /**
     * The event of a row, or null when nobody can use it: the text no longer
     * parses, or lost the identity an acknowledgement needs.
     */
    private fun decodeOrNull(payload: String): Map<String, Any?>? = try {
        decode(payload).takeIf { it["eventId"] is String && it["trackId"] is String }
    } catch (_: Exception) {
        null
    }

    /**
     * Moves rows nobody can decode out of the queue, for 30 days or until
     * their route is erased. A full disk leaves them where they are; the next
     * page tries again.
     */
    private fun setUnreadableAside(sequences: List<Long>) {
        if (sequences.isEmpty()) return
        var movedLength = 0L
        try {
            database.beginTransaction()
            try {
                val now = System.currentTimeMillis()
                for (sequence in sequences) {
                    val row = arrayOf(sequence.toString())
                    movedLength += payloadLength("$COLUMN_JOURNAL_SEQUENCE = ?", row)
                    database.execSQL(
                        "INSERT OR REPLACE INTO $TABLE_UNREADABLE_LOCATIONS " +
                            "($COLUMN_EVENT_ID, $COLUMN_TRACK_ID, $COLUMN_PAYLOAD, $COLUMN_SET_ASIDE_AT) " +
                            "SELECT $COLUMN_EVENT_ID, $COLUMN_TRACK_ID, $COLUMN_PAYLOAD, ? " +
                            "FROM $TABLE_PENDING_LOCATIONS WHERE $COLUMN_JOURNAL_SEQUENCE = ?",
                        arrayOf<Any>(now, sequence),
                    )
                    database.delete(TABLE_PENDING_LOCATIONS, "$COLUMN_JOURNAL_SEQUENCE = ?", row)
                }
                database.setTransactionSuccessful()
            } finally {
                database.endTransaction()
            }
        } catch (error: SQLiteDatabaseCorruptException) {
            throw error
        } catch (_: SQLiteException) {
            return
        }
        counters.recordDelete(sequences.size, movedLength)
    }

    @Synchronized
    fun acknowledge(eventIds: Collection<String>): Int {
        val validIds = eventIds
            .asSequence()
            .filter { it.isNotBlank() && it.length <= MAX_IDENTIFIER_LENGTH }
            .distinct()
            .toList()
        if (validIds.isEmpty()) return 0

        var deleted = 0
        var deletedLength = 0L
        database.beginTransaction()
        try {
            validIds.chunked(MAX_SQL_ARGUMENTS).forEach { chunk ->
                val placeholders = List(chunk.size) { "?" }.joinToString(",")
                val arguments = chunk.toTypedArray()
                deletedLength += payloadLength("$COLUMN_EVENT_ID IN ($placeholders)", arguments)
                deleted += database.delete(
                    TABLE_PENDING_LOCATIONS,
                    "$COLUMN_EVENT_ID IN ($placeholders)",
                    arguments,
                )
            }
            database.setTransactionSuccessful()
        } finally {
            database.endTransaction()
        }
        counters.recordDelete(deleted, deletedLength)
        checkpointIfLarge()
        if (deleted > 0) reclaimFreePagesIfEmpty()
        return deleted
    }

    /** Deletes everything the journal knows of the explicitly selected track. */
    @Synchronized
    fun deleteTrack(trackId: String): Int {
        require(trackId.isNotBlank() && trackId.length <= MAX_IDENTIFIER_LENGTH) {
            "A valid trackId is required."
        }
        var deleted = 0
        var deletedLength = 0L
        database.beginTransaction()
        try {
            deletedLength = payloadLength("$COLUMN_TRACK_ID = ?", arrayOf(trackId))
            deleted = database.delete(
                TABLE_PENDING_LOCATIONS,
                "$COLUMN_TRACK_ID = ?",
                arrayOf(trackId),
            )
            for (table in listOf(TABLE_FIX_COUNTS, TABLE_UNREADABLE_LOCATIONS)) {
                database.delete(table, "$COLUMN_TRACK_ID = ?", arrayOf(trackId))
            }
            database.setTransactionSuccessful()
        } finally {
            database.endTransaction()
        }
        counters.recordDelete(deleted, deletedLength)
        // A damaged copy may still hold fixes of this route.
        JournalRecovery.deleteDamaged(databaseFile)
        // Erasing a route's evidence also shrinks the files, and empties the log.
        reclaimFreePagesIfEmpty(force = true)
        checkpointWal()
        return deleted
    }

    /**
     * Copies the fixes still readable in [damaged] into this journal, with
     * their sequence, and returns how many. The fix counts come along when
     * they can be read; without them, fixes the damage took go unnoticed.
     */
    @Synchronized
    fun salvageFrom(damaged: File): Int {
        if (!damaged.exists()) return 0
        val columns = arrayOf(
            COLUMN_EVENT_ID,
            COLUMN_TRACK_ID,
            COLUMN_CAPTURED_AT,
            COLUMN_PAYLOAD,
            COLUMN_CREATED_AT,
            COLUMN_JOURNAL_SEQUENCE,
        )
        var salvaged = 0
        runCatching {
            SQLiteDatabase.openDatabase(
                damaged.absolutePath,
                null,
                SQLiteDatabase.OPEN_READWRITE,
                keepDamagedFile,
            ).use { source ->
                runCatching { copyFixCounts(source) }
                // Android reads rows ahead in large windows, so one damaged page
                // fails every row around it, unless it is stepped around.
                DamagedTableReader.readAround(1L, highestRowId(source)) { range ->
                    source.query(
                        TABLE_PENDING_LOCATIONS,
                        columns,
                        "rowid BETWEEN ? AND ?",
                        arrayOf("${range.first}", "${range.last}"),
                        null,
                        null,
                        "rowid",
                    ).use { rows ->
                        while (salvaged < MAX_PENDING_ROWS && rows.moveToNext()) {
                            if (copyRow(rows)) salvaged += 1
                        }
                    }
                }
            }
        }
        loadCounters()
        return salvaged
    }

    /** The last row's page can be the damaged one; no journal comes near 2^20. */
    private fun highestRowId(source: SQLiteDatabase): Long = runCatching {
        source.rawQuery("SELECT max(rowid) FROM $TABLE_PENDING_LOCATIONS", null).use {
            if (it.moveToFirst()) it.getLong(0) else 0L
        }
    }.getOrDefault(1L shl 20)

    private fun copyFixCounts(source: SQLiteDatabase) {
        source.query(
            TABLE_FIX_COUNTS,
            arrayOf(COLUMN_CAPTURE_GENERATION_ID, COLUMN_TRACK_ID, COLUMN_FIX_COUNT),
            null,
            null,
            null,
            null,
            "rowid",
        ).use { rows ->
            while (rows.moveToNext()) {
                database.insertWithOnConflict(
                    TABLE_FIX_COUNTS,
                    null,
                    ContentValues().apply {
                        put(COLUMN_CAPTURE_GENERATION_ID, rows.getString(0))
                        put(COLUMN_TRACK_ID, rows.getString(1))
                        put(COLUMN_FIX_COUNT, rows.getLong(2))
                    },
                    SQLiteDatabase.CONFLICT_IGNORE,
                )
            }
        }
    }

    /** Copies one row of a damaged journal, unless it is there already. */
    private fun copyRow(row: Cursor): Boolean {
        val payload = textAt(row, 3).orEmpty()
        if (decodeOrNull(payload) == null) {
            database.insertWithOnConflict(
                TABLE_UNREADABLE_LOCATIONS,
                null,
                ContentValues().apply {
                    put(COLUMN_EVENT_ID, row.getString(0))
                    put(COLUMN_TRACK_ID, row.getString(1))
                    put(COLUMN_PAYLOAD, payload)
                    put(COLUMN_SET_ASIDE_AT, System.currentTimeMillis())
                },
                SQLiteDatabase.CONFLICT_IGNORE,
            )
            return false
        }
        val values = ContentValues().apply {
            put(COLUMN_EVENT_ID, row.getString(0))
            put(COLUMN_TRACK_ID, row.getString(1))
            put(COLUMN_CAPTURED_AT, row.getLong(2))
            put(COLUMN_PAYLOAD, payload)
            put(COLUMN_CREATED_AT, row.getLong(4))
            put(COLUMN_JOURNAL_SEQUENCE, row.getLong(5))
        }
        return database.insertWithOnConflict(
            TABLE_PENDING_LOCATIONS,
            null,
            values,
            SQLiteDatabase.CONFLICT_IGNORE,
        ) != -1L
    }

    /** Unacknowledged rows, from the in-memory counter. */
    @Synchronized
    fun count(): Int = counters.rows

    /** How full the journal is, from 0 to 1, by the bound it is closest to. */
    @Synchronized
    fun fill(): Double {
        val counted = counters.fill
        if (!counters.needsPageCheck()) return counted
        return maxOf(counted, liveDatabaseBytes().toDouble() / MAX_DATABASE_BYTES)
    }

    @Synchronized
    fun stats(performMaintenance: Boolean = false): PendingLocationJournalStats {
        val maintenanceResult =
            if (performMaintenance) checkpointWal() else MAINTENANCE_NOT_RUN
        val pageSize = pragmaLong("page_size").coerceAtLeast(1L)
        val pageCount = pragmaLong("page_count").coerceAtLeast(0L)
        val freelistPages = pragmaLong("freelist_count").coerceAtLeast(0L)
            .coerceAtMost(pageCount)
        val livePages = (pageCount - freelistPages).coerceAtLeast(0L)
        loadCounters()
        return PendingLocationJournalStats(
            pendingRows = counters.rows,
            pendingPayloadBytes = counters.payloadLength,
            pageSizeBytes = pageSize,
            pageCount = pageCount,
            freelistPages = freelistPages,
            livePages = livePages,
            walBytes = walBytes(),
            unreadableRows = unreadableRows(),
            maintenanceResult = maintenanceResult,
        )
    }

    /**
     * [integrityTrusted]: this process verified this exact file and closed it
     * unchanged since ([JournalCheckCache]), so the full scan is skipped.
     */
    @Synchronized
    fun diagnostic(
        performMaintenance: Boolean = false,
        integrityTrusted: Boolean = false,
    ): Map<String, Any?> {
        val integrity = if (integrityTrusted) "ok" else quickCheck()
        return linkedMapOf(
            "platform" to "android",
            "healthy" to (integrity == "ok"),
            "opened" to true,
            "databaseName" to DATABASE_NAME,
            "integrityCheck" to integrity,
            "integrityCheckSkipped" to integrityTrusted,
            "stats" to stats(performMaintenance).toMap(),
            "damagedJournalSetAsideAt" to JournalRecovery.damagedFile(databaseFile)
                .lastModified().takeIf { it > 0L },
            "usableSpaceBytes" to (databaseFile.parentFile?.usableSpace ?: databaseFile.usableSpace),
        )
    }

    private fun countAfter(sequence: Long): Int = database.rawQuery(
        "SELECT COUNT(*) FROM $TABLE_PENDING_LOCATIONS WHERE $COLUMN_JOURNAL_SEQUENCE > ?",
        arrayOf(sequence.toString()),
    ).use { cursor ->
        if (cursor.moveToFirst()) cursor.getInt(0) else 0
    }

    @Synchronized
    override fun close() {
        if (database.isOpen) database.close()
    }

    private fun unreadableRows(): Int =
        database.rawQuery("SELECT COUNT(*) FROM $TABLE_UNREADABLE_LOCATIONS", null).use { cursor ->
            if (cursor.moveToFirst()) cursor.getInt(0) else 0
        }

    /**
     * Whether another row would exceed a safety bound. Row and payload limits
     * come from the counters; page counts are read only once the payload is
     * large enough to matter ([JournalCounters.needsPageCheck]).
     */
    private fun isAtCapacity(performMaintenance: Boolean): Boolean {
        if (counters.isFull()) return true
        if (!counters.needsPageCheck()) return false
        if (performMaintenance) checkpointWal()
        return liveDatabaseBytes() >= MAX_DATABASE_BYTES
    }

    private fun liveDatabaseBytes(): Long {
        val pageCount = pragmaLong("page_count").coerceAtLeast(0L)
        val freelistPages = pragmaLong("freelist_count").coerceIn(0L, pageCount)
        return (pageCount - freelistPages) * pragmaLong("page_size").coerceAtLeast(1L)
    }

    private fun loadCounters() {
        database.rawQuery(
            "SELECT COUNT(*), COALESCE(SUM(length(CAST($COLUMN_PAYLOAD AS BLOB))), 0), " +
                "COALESCE(MAX($COLUMN_JOURNAL_SEQUENCE), 0) FROM $TABLE_PENDING_LOCATIONS",
            null,
        ).use { cursor ->
            if (cursor.moveToFirst()) {
                counters.load(cursor.getInt(0), cursor.getLong(1), cursor.getLong(2))
            }
        }
    }

    /** So that an erased route is gone from the file. */
    private fun overwriteDeletedRows() {
        // A query outside a transaction may run on a connection that only reads.
        database.beginTransactionNonExclusive()
        try {
            database.rawQuery("PRAGMA secure_delete = ON", null).use { it.moveToFirst() }
            database.setTransactionSuccessful()
        } finally {
            database.endTransaction()
        }
    }

    private fun payloadLength(where: String, arguments: Array<String>): Long =
        database.rawQuery(
            "SELECT COALESCE(SUM(length(CAST($COLUMN_PAYLOAD AS BLOB))), 0) FROM $TABLE_PENDING_LOCATIONS WHERE $where",
            arguments,
        ).use { cursor ->
            if (cursor.moveToFirst()) cursor.getLong(0) else 0L
        }

    /**
     * A passive checkpoint once the WAL is large. SQLite also checkpoints
     * automatically; truncating on every drained ack cost an fsync per fix,
     * so truncation is left to maintenance and close.
     */
    private fun checkpointIfLarge() {
        if (walBytes() < WAL_CHECKPOINT_BYTES) return
        database.rawQuery("PRAGMA wal_checkpoint(PASSIVE)", null).use { it.moveToFirst() }
    }

    private fun contains(eventId: String): Boolean = database.query(
        TABLE_PENDING_LOCATIONS,
        arrayOf(COLUMN_EVENT_ID),
        "$COLUMN_EVENT_ID = ?",
        arrayOf(eventId),
        null,
        null,
        null,
        "1",
    ).use { it.moveToFirst() }

    private fun migrateToSequenceSchema() {
        val columns = mutableSetOf<String>()
        database.rawQuery("PRAGMA table_info($TABLE_PENDING_LOCATIONS)", null).use { cursor ->
            val nameIndex = cursor.getColumnIndexOrThrow("name")
            while (cursor.moveToNext()) columns += cursor.getString(nameIndex)
        }
        if (COLUMN_JOURNAL_SEQUENCE in columns) return

        database.beginTransaction()
        try {
            database.execSQL(
                "ALTER TABLE $TABLE_PENDING_LOCATIONS ADD COLUMN $COLUMN_JOURNAL_SEQUENCE INTEGER",
            )
            var sequence = 1L
            database.rawQuery(
                "SELECT rowid FROM $TABLE_PENDING_LOCATIONS " +
                    "ORDER BY $COLUMN_CAPTURED_AT ASC, $COLUMN_CREATED_AT ASC, rowid ASC",
                null,
            ).use { cursor ->
                while (cursor.moveToNext()) {
                    database.execSQL(
                        "UPDATE $TABLE_PENDING_LOCATIONS SET $COLUMN_JOURNAL_SEQUENCE = ? WHERE rowid = ?",
                        arrayOf(sequence, cursor.getLong(0)),
                    )
                    sequence += 1L
                }
            }
            database.setTransactionSuccessful()
        } finally {
            database.endTransaction()
        }
    }

    private fun pragmaLong(name: String): Long = database.rawQuery(
        "PRAGMA $name",
        null,
    ).use { cursor ->
        if (cursor.moveToFirst()) cursor.getLong(0) else 0L
    }

    private fun checkpointWal(): String {
        val wal = File("${databaseFile.absolutePath}-wal")
        if (!wal.exists() || wal.length() == 0L) return "wal_empty"
        return database.rawQuery("PRAGMA wal_checkpoint(TRUNCATE)", null).use { cursor ->
            if (!cursor.moveToFirst()) return@use "wal_checkpoint_no_result"
            val busy = cursor.getInt(0)
            val logFrames = cursor.getInt(1)
            val checkpointedFrames = cursor.getInt(2)
            "wal_checkpoint_truncate_busy_${busy}_log_${logFrames}_checkpointed_$checkpointedFrames"
        }
    }

    /**
     * Returns free pages to the file system once the journal is empty.
     * `auto_vacuum = INCREMENTAL` only takes effect on a database created with
     * it (Android writes `android_metadata` at open, before the PRAGMA), so a
     * journal that never got it is vacuumed once, while it holds no rows, to
     * switch modes. Throttled: an empty journal after an acknowledgement is
     * the steady state while Dart keeps up.
     */
    private fun reclaimFreePagesIfEmpty(force: Boolean = false) {
        if (counters.rows != 0) return
        val now = android.os.SystemClock.elapsedRealtime()
        if (!force && now - lastReclaimCheckAt < RECLAIM_CHECK_INTERVAL_MS) return
        lastReclaimCheckAt = now
        runCatching {
            if (!force && pragmaLong("freelist_count") < RECLAIM_MINIMUM_FREE_PAGES) return
            if (pragmaLong("auto_vacuum") == AUTO_VACUUM_INCREMENTAL) {
                database.rawQuery("PRAGMA incremental_vacuum", null).use { cursor ->
                    while (cursor.moveToNext()) Unit
                }
            } else {
                database.execSQL("PRAGMA auto_vacuum = INCREMENTAL")
                database.execSQL("VACUUM")
            }
        }
    }

    private fun quickCheck(): String = database.rawQuery(
        "PRAGMA quick_check(1)",
        null,
    ).use { cursor ->
        if (cursor.moveToFirst()) cursor.getString(0) ?: "empty_result" else "no_result"
    }

    private fun walBytes(): Long = File("${databaseFile.absolutePath}-wal").length()

    private fun encode(event: Map<String, Any?>): String = JournalPayloadCodec.encode(event)

    private fun decode(payload: String): Map<String, Any?> = JournalPayloadCodec.decode(payload)

    companion object {
        // Declared before its first use: older Kotlin frontends reject a
        // forward reference to a const in an initializer.
        private const val DATABASE_NAME = "flutter_background_location_pending.db"

        val databaseNameForDiagnostics: String = DATABASE_NAME

        fun databaseFile(context: Context): File = File(context.noBackupFilesDir, DATABASE_NAME)

        /** Android's default handler deletes a damaged database; see [JournalRecovery]. */
        private val keepDamagedFile = DatabaseErrorHandler { }

        private const val TABLE_PENDING_LOCATIONS = "pending_locations"
        private const val TABLE_FIX_COUNTS = "journaled_fix_counts"
        private const val TABLE_UNREADABLE_LOCATIONS = "unreadable_locations"
        private const val COLUMN_EVENT_ID = "event_id"
        private const val COLUMN_TRACK_ID = "track_id"
        private const val COLUMN_CAPTURED_AT = "captured_at"
        private const val COLUMN_PAYLOAD = "payload"
        private const val COLUMN_CREATED_AT = "created_at"
        private const val COLUMN_JOURNAL_SEQUENCE = "journal_sequence"
        private const val COLUMN_CAPTURE_GENERATION_ID = "capture_generation_id"
        private const val COLUMN_FIX_COUNT = "fix_count"
        private const val COLUMN_SET_ASIDE_AT = "set_aside_at"
        private const val MAX_COUNTED_GENERATIONS = 200
        private const val MAX_IDENTIFIER_LENGTH = 256
        private const val MAX_PAYLOAD_BYTES = 64 * 1024
        private const val MAX_PENDING_ROWS = 25_000
        private const val MAX_DATABASE_BYTES = 64L * 1024L * 1024L
        private const val MIN_PAGE_BYTES = MAX_PAYLOAD_BYTES
        // Leaves conservative headroom for StandardMessageCodec map/list keys.
        private const val MAX_PAGE_BYTES = 900 * 1024
        private const val MAX_PAGE_RECORDS = 250
        private const val JOURNAL_SCHEMA_VERSION = 3
        private const val MAX_SQL_ARGUMENTS = 500
        private const val WAL_CHECKPOINT_BYTES = 4L * 1024L * 1024L
        private const val MAINTENANCE_NOT_RUN = "not_run"
        private const val AUTO_VACUUM_INCREMENTAL = 2L
        private const val RECLAIM_MINIMUM_FREE_PAGES = 256L
        private const val RECLAIM_CHECK_INTERVAL_MS = 10L * 60L * 1000L
    }
}

internal class PendingLocationCapacityException(message: String) : IllegalStateException(message)
internal class PendingLocationCursorException(message: String) : IllegalArgumentException(message)

internal object PendingLocationCoordinator {
    // Declared before its first use, as above.
    private const val MAX_QUEUED_TASKS = 512

    private val executor = ThreadPoolExecutor(
        1,
        1,
        0L,
        TimeUnit.MILLISECONDS,
        ArrayBlockingQueue(MAX_QUEUED_TASKS),
        { runnable -> Thread(runnable, "fbl-pending-locations").apply { isDaemon = true } },
        ThreadPoolExecutor.AbortPolicy(),
    )
    private val lock = Any()
    private var store: PendingLocationStore? = null

    // Touched only on the executor thread.
    private val checkCache = JournalCheckCache()

    fun execute(
        context: Context,
        onFailure: (Exception) -> Unit = {},
        action: (PendingLocationStore) -> Unit,
    ): Boolean {
        return executeForResult(
            context = context,
            onSuccess = {},
            onFailure = onFailure,
        ) { store ->
            action(store)
        }
    }

    fun <T> executeForResult(
        context: Context,
        onSuccess: (T) -> Unit,
        onFailure: (Exception) -> Unit = {},
        action: (PendingLocationStore) -> T,
    ): Boolean {
        val appContext = context.applicationContext
        return try {
            executor.execute {
                try {
                    val value = try {
                        action(storeFor(appContext))
                    } catch (error: SQLiteDatabaseCorruptException) {
                        // Every read and write would fail from here on, and
                        // with it every opening of the app.
                        replaceDamaged(appContext)
                        action(storeFor(appContext))
                    }
                    onSuccess(value)
                } catch (error: Exception) {
                    // Whatever failed, the next start checks the file again.
                    checkCache.forget()
                    onFailure(error)
                }
            }
            true
        } catch (_: RejectedExecutionException) {
            false
        }
    }

    /**
     * Journals one fix; [onStored] tells whether it was new and how full the
     * journal is now ([PendingLocationStore.fill]). A failed write is retried
     * on a reopened file ([JournalRetryPolicy]) while later fixes wait behind
     * it, so their order holds.
     */
    fun enqueue(
        context: Context,
        event: Map<String, Any?>,
        onFailure: (Exception) -> Unit,
        onStored: (inserted: Boolean, journalFill: Double) -> Unit,
    ): Boolean {
        val appContext = context.applicationContext
        return try {
            executor.execute {
                var attempt = 0
                while (true) {
                    val stored = try {
                        storeFor(appContext).enqueue(event)
                    } catch (error: Exception) {
                        checkCache.forget()
                        val delay = JournalRetryPolicy.delayMs(++attempt)
                            ?.takeIf { JournalRetryPolicy.isRetryable(error) }
                        if (delay == null) {
                            onFailure(error)
                            return@execute
                        }
                        if (error is SQLiteDatabaseCorruptException) {
                            runCatching { replaceDamaged(appContext) }
                        } else {
                            closeStore()
                        }
                        Thread.sleep(delay)
                        continue
                    }
                    onStored(stored, runCatching { storeFor(appContext).fill() }.getOrDefault(0.0))
                    return@execute
                }
            }
            true
        } catch (_: RejectedExecutionException) {
            false
        }
    }

    /**
     * [trustVerifiedFile]: capture start may skip the full integrity scan of a
     * file this process verified and closed unchanged (REL-05 B9). Host
     * diagnostics leave it false and always scan.
     *
     * [repairDamaged]: capture start replaces a damaged journal instead of
     * refusing every route from then on; host diagnostics only report it.
     */
    fun diagnose(
        context: Context,
        performMaintenance: Boolean = false,
        trustVerifiedFile: Boolean = false,
        repairDamaged: Boolean = false,
        onDiagnostic: (Map<String, Any?>) -> Unit,
    ): Boolean {
        val appContext = context.applicationContext
        return try {
            executor.execute {
                val diagnostic = try {
                    val trusted = trustVerifiedFile && synchronized(lock) { store == null } &&
                        checkCache.canSkip(
                            JournalFileIdentity.of(PendingLocationStore.databaseFile(appContext)),
                        )
                    var checked = try {
                        storeFor(appContext).diagnostic(performMaintenance, integrityTrusted = trusted)
                    } catch (error: SQLiteDatabaseCorruptException) {
                        if (!repairDamaged) throw error
                        null
                    }
                    if (repairDamaged && checked?.get("healthy") != true) {
                        replaceDamaged(appContext)
                        checked = storeFor(appContext).diagnostic(performMaintenance)
                    }
                    if (checked?.get("healthy") == true) checkCache.markVerified() else checkCache.forget()
                    checked!!
                } catch (error: Exception) {
                    checkCache.forget()
                    failureDiagnostic(error)
                }
                onDiagnostic(diagnostic)
            }
            true
        } catch (_: RejectedExecutionException) {
            false
        }
    }

    fun closeAsync(context: Context): Boolean {
        val appContext = context.applicationContext
        return try {
            executor.execute {
                val closed = synchronized(lock) {
                    val open = store
                    open?.close()
                    store = null
                    open != null
                }
                if (closed) {
                    checkCache.onClosed(
                        JournalFileIdentity.of(PendingLocationStore.databaseFile(appContext)),
                    )
                }
            }
            true
        } catch (_: RejectedExecutionException) {
            false
        }
    }

    private fun storeFor(context: Context): PendingLocationStore =
        synchronized(lock) {
            store ?: PendingLocationStore(context).also {
                store = it
                checkCache.onOpened()
                JournalRecovery.deleteExpired(
                    PendingLocationStore.databaseFile(context),
                    System.currentTimeMillis(),
                )
            }
        }

    private fun closeStore() = synchronized(lock) {
        runCatching { store?.close() }
        store = null
    }

    /** Sets the damaged journal aside and moves its readable fixes to a new one. */
    private fun replaceDamaged(context: Context) {
        checkCache.forget()
        closeStore()
        val file = PendingLocationStore.databaseFile(context)
        if (!JournalRecovery.setAside(file)) {
            throw IllegalStateException("The damaged native journal could not be set aside.")
        }
        storeFor(context).salvageFrom(JournalRecovery.damagedFile(file))
    }

    private fun failureDiagnostic(error: Exception): Map<String, Any?> = linkedMapOf(
        "platform" to "android",
        "healthy" to false,
        "opened" to false,
        "databaseName" to PendingLocationStore.databaseNameForDiagnostics,
        "errorType" to error.javaClass.simpleName,
        "errorMessage" to
            (error.message?.takeIf { DiagnosticsMode.full } ?: "Native journal initialization failed."),
    )
}
