package com.samir.flutter_background_location

/**
 * The last fix of a route that is paused or ended at a stop.
 *
 * At a stop the phone reports a position only after 10 m, or 50 m without
 * satellites. On a table none comes for as long as the stop lasts, so the
 * stop ended at its last fix, up to 40 minutes before the tap, or was never
 * recorded when no fix followed its first five minutes. One fix asked for
 * before the capture ends says that the phone is still at the place; Dart
 * then extends or records the stop by its own rules.
 *
 * It is a request of its own, removed after its answer, never
 * `getCurrentLocation`: older Play services keep that one's rate for the rest
 * of the capture.
 */
internal object FinalFix {
    /** A position this new says where the phone is; none is asked for. */
    const val FRESH_MS = 10_000L

    /** Less time than this is not worth a request. */
    const val SHORTEST_WAIT_MS = 500L

    /**
     * Whether to ask for it. [atStop] is the stop's sampling, [newestAgeMs]
     * the age of the newest position of this capture (null without one),
     * [leftMs] what is left of the time a pause or stop may take.
     */
    fun isCalledFor(atStop: Boolean, newestAgeMs: Long?, leftMs: Long): Boolean =
        atStop && leftMs >= SHORTEST_WAIT_MS && (newestAgeMs == null || newestAgeMs > FRESH_MS)
}
