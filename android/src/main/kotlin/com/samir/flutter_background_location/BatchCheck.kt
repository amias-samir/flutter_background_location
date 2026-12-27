package com.samir.flutter_background_location

/**
 * Notices Play services that lose positions while they hold them back: seen
 * with 21.42, which hand over only the newest one. The route would get one
 * point per batch, so the recording then asks for no more batches.
 */
internal class BatchCheck {
    private var newestMs: Long? = null
    private var poorInARow = 0

    /** Whether this recording has seen batches that lacked positions. */
    @Volatile
    var losesPositions = false
        private set

    /**
     * Takes the times of one delivery's positions, one per second as asked
     * for. True when this delivery has just shown that they get lost.
     *
     * One poor delivery can be a tunnel. Two in a row can as well, and then
     * the phone only wakes more often than it had to.
     */
    @Synchronized
    fun onDelivery(timesMs: List<Long>, isBatch: Boolean): Boolean {
        val newest = timesMs.maxOrNull() ?: return false
        val spanMs = newest - (newestMs ?: newest)
        newestMs = newest
        if (losesPositions || !isBatch || spanMs < SHORTEST_BATCH_MS) return false
        val expected = spanMs / TurnCaptureSampler.PROVIDER_INTERVAL_MS
        poorInARow = if (timesMs.size * 3 < expected) poorInARow + 1 else 0
        losesPositions = poorInARow == 2
        return losesPositions
    }

    private companion object {
        const val SHORTEST_BATCH_MS = 10_000L
    }
}
