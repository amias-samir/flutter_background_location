package com.samir.flutter_background_location

/**
 * Notices Play services that lose positions while they hold them back, which
 * would leave one point per batch. The recording then asks for no more
 * batches. The version known to do so ([handsOverOnlyTheNewest]) is never
 * asked for any.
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

    companion object {
        private const val SHORTEST_BATCH_MS = 10_000L
        private const val API_S = 31
        private const val PLAY_SERVICES_2023 = 230_000_000

        /**
         * Whether Play services of [version] pass on only the newest of the
         * positions GPS gives them at once, as it does since Android 12
         * whenever something may be held back: seen with 21.42, but not with
         * 25.08, nor with 20.24 on Android 7. When it was repaired is not
         * known; phones that still have one this old are rare.
         */
        fun handsOverOnlyTheNewest(sdkInt: Int, version: Int): Boolean =
            sdkInt >= API_S && version in 1 until PLAY_SERVICES_2023
    }
}
