package com.samir.flutter_background_location

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class BatchCheckTest {
    private val check = BatchCheck()
    private var now = 1_000_000L

    /** A delivery [seconds] after the last one, with that many positions. */
    private fun deliver(seconds: Int, positions: Int, isBatch: Boolean = true): Boolean {
        now += seconds * 1_000L
        return check.onDelivery(List(positions) { now - it * 1_000L }, isBatch)
    }

    @Test
    fun wholeBatchesAreFine() {
        repeat(20) { assertFalse(deliver(seconds = 30, positions = 30)) }
        // GPS that manages only every second one.
        repeat(20) { assertFalse(deliver(seconds = 30, positions = 15)) }
        assertFalse(check.losesPositions)
    }

    @Test
    fun onlyTheNewestPositionOfTwoBatchesEndsThem() {
        deliver(seconds = 0, positions = 1)
        assertFalse(deliver(seconds = 17, positions = 1))
        assertTrue(deliver(seconds = 17, positions = 1))
        assertTrue(check.losesPositions)
        // Said once.
        assertFalse(deliver(seconds = 17, positions = 1))
    }

    @Test
    fun aShortTunnelDoesNot() {
        deliver(seconds = 30, positions = 30)
        assertFalse(deliver(seconds = 60, positions = 4))
        assertFalse(deliver(seconds = 30, positions = 30))
        assertFalse(deliver(seconds = 60, positions = 4))
        assertFalse(check.losesPositions)
    }

    @Test
    fun onlyBatchesCount() {
        deliver(seconds = 0, positions = 1)
        repeat(5) { deliver(seconds = 20, positions = 1, isBatch = false) }
        repeat(5) { deliver(seconds = 5, positions = 1) }
        check.onDelivery(emptyList(), isBatch = true)
        assertFalse(check.losesPositions)
    }

    @Test
    fun onlyTheVersionKnownToLosePositionsIsNeverAskedForBatches() {
        assertTrue(BatchCheck.handsOverOnlyTheNewest(sdkInt = 31, version = 214_218_053))
        // The same phone after an update of Play services.
        assertFalse(BatchCheck.handsOverOnlyTheNewest(sdkInt = 31, version = 250_834_035))
        assertFalse(BatchCheck.handsOverOnlyTheNewest(sdkInt = 24, version = 202_414_022))
        // Not installed, or not known.
        assertFalse(BatchCheck.handsOverOnlyTheNewest(sdkInt = 34, version = 0))
    }
}
