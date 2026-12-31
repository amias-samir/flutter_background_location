package com.samir.flutter_background_location

/**
 * In-memory capacity bookkeeping for the pending-location journal.
 *
 * The journal used to rescan every row (`COUNT(*)`, `SUM(length(payload))`,
 * `MAX(sequence)`) for each fix and each acknowledgement. These counters are
 * loaded once, updated after each committed write, and resynchronized by
 * diagnostics. Sequences only grow while the store is open, so a page cursor
 * is never overtaken by a reused sequence.
 */
internal class JournalCounters(
    private val maximumRows: Int,
    private val maximumPayloadLength: Long,
) {
    var rows: Int = 0
        private set
    var payloadLength: Long = 0L
        private set
    var lastSequence: Long = 0L
        private set

    /** Replaces the counters with values read from the table. */
    fun load(rows: Int, payloadLength: Long, maximumSequence: Long) {
        this.rows = rows.coerceAtLeast(0)
        this.payloadLength = payloadLength.coerceAtLeast(0L)
        lastSequence = maxOf(lastSequence, maximumSequence)
    }

    fun nextSequence(): Long = lastSequence + 1

    fun recordInsert(sequence: Long, payloadLength: Int) {
        rows += 1
        this.payloadLength += payloadLength
        lastSequence = maxOf(lastSequence, sequence)
    }

    fun recordDelete(rows: Int, payloadLength: Long) {
        this.rows = (this.rows - rows).coerceAtLeast(0)
        this.payloadLength = if (this.rows == 0) {
            0L
        } else {
            (this.payloadLength - payloadLength).coerceAtLeast(0L)
        }
    }

    /** Whether the row or payload bound is already reached. */
    fun isFull(): Boolean = rows >= maximumRows || payloadLength >= maximumPayloadLength

    /** The share of the row or payload bound in use, whichever is larger. */
    val fill: Double
        get() = maxOf(
            rows.toDouble() / maximumRows,
            payloadLength.toDouble() / maximumPayloadLength,
        )

    /**
     * Whether page counts are worth reading. A fix takes up to twice its
     * payload in the file, where two of them seldom fit one page, so the page
     * bound is far away while payloads use less than a third of it.
     */
    fun needsPageCheck(): Boolean = payloadLength >= maximumPayloadLength / 3
}

/**
 * Tells once when fixes the app has not saved have almost filled the journal,
 * which stops capture when it is full.
 */
internal class JournalPressure {
    enum class Change {
        /** The journal is nearly full. */
        WARN,

        /** The app has saved enough of them again. */
        CLEAR,
    }

    // Null until the first answer: a process that ended may have left its
    // warning on the screen.
    private var warned: Boolean? = null

    /** What a journal filled to [fill] (0 to 1) changes, or null. */
    fun onFill(fill: Double): Change? = when {
        warned != true && fill >= WARN_AT -> Change.WARN.also { warned = true }
        warned != false && fill < CLEAR_BELOW -> Change.CLEAR.also { warned = false }
        else -> null
    }

    /** The warning was taken off the screen; a journal still full warns again. */
    fun reset() {
        warned = false
    }

    companion object {
        const val WARN_AT = 0.8
        const val CLEAR_BELOW = 0.5
    }
}
