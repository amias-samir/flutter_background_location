package com.samir.flutter_background_location

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class FinalFixTest {
    @Test
    fun aStopThatDeliveredNothingForLongGetsOne() {
        assertTrue(FinalFix.isCalledFor(atStop = true, newestAgeMs = 40L * 60_000L, leftMs = 3_000L))
        // No position at all since the capture began at the place.
        assertTrue(FinalFix.isCalledFor(atStop = true, newestAgeMs = null, leftMs = 3_000L))
    }

    @Test
    fun aFreshPositionOrARouteOnTheMoveNeedsNone() {
        assertFalse(FinalFix.isCalledFor(atStop = true, newestAgeMs = 4_000L, leftMs = 3_000L))
        // While moving the stream delivers, and the flush brings what it held back.
        assertFalse(FinalFix.isCalledFor(atStop = false, newestAgeMs = 60_000L, leftMs = 3_000L))
    }

    @Test
    fun theWaitForHeldBackFixesLeavesTimeOrThereIsNoRequest() {
        assertFalse(FinalFix.isCalledFor(atStop = true, newestAgeMs = 60_000L, leftMs = 200L))
    }

    @Test
    fun theNewestPositionOfTheCaptureHasAnAge() {
        val fixes = HeldBackFixes()
        assertTrue(fixes.newestAgeMs(nowMs = 100_000L) == null)
        fixes.onDelivery(listOf(98_000L, 99_000L))
        assertTrue(fixes.newestAgeMs(nowMs = 130_000L) == 31_000L)
        fixes.reset()
        assertTrue(fixes.newestAgeMs(nowMs = 130_000L) == null)
    }
}
