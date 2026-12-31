package com.samir.flutter_background_location

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class HeldBackFixesTest {
    private val fixes = HeldBackFixes()
    private val configuration = TrackingConfiguration.fromMap(
        mapOf(
            "desiredAccuracy" to "high",
            "movingIntervalMs" to 5_000,
            "stationaryIntervalMs" to 15_000,
            "samplingPolicyVersion" to 3,
        ),
    )

    private fun plan(profile: String, unwatched: Boolean) = LocationRequestPlan.forProfile(
        profile = profile,
        configuration = configuration,
        batteryLow = false,
        unwatched = unwatched,
    )

    private val hidden = plan(TrackingStateStore.PROFILE_MOVING, unwatched = true)

    @Test
    fun anAnswerBeforeThePositionsIsNotTheEnd() {
        fixes.onDelivery(listOf(98_000L, 99_000L, 100_000L))
        // Paused 21 s later: the flush is answered, its batch not here yet.
        assertTrue(fixes.mayBeOnTheirWay(hidden, nowMs = 121_400L))
        fixes.onDelivery((101L..121L).map { it * 1_000L })
        assertFalse(fixes.mayBeOnTheirWay(hidden, nowMs = 121_450L))
    }

    @Test
    fun aRecentPositionNeedsNoWaiting() {
        fixes.onDelivery(listOf(100_000L))
        assertFalse(fixes.mayBeOnTheirWay(hidden, nowMs = 101_900L))
        assertTrue(fixes.mayBeOnTheirWay(hidden, nowMs = 102_100L))
        // An older batch that comes late changes nothing.
        fixes.onDelivery(listOf(90_000L))
        assertFalse(fixes.mayBeOnTheirWay(hidden, nowMs = 101_900L))
    }

    @Test
    fun aStopIsJudgedByItsOwnInterval() {
        val stop = plan(TrackingStateStore.PROFILE_STATIONARY, unwatched = true)
        fixes.onDelivery(listOf(100_000L))
        assertFalse(
            fixes.mayBeOnTheirWay(stop, nowMs = 100_000L + stop.providerIntervalMs),
        )
    }

    @Test
    fun anotherCaptureStartsAnew() {
        fixes.onDelivery(listOf(100_000L))
        fixes.reset()
        assertTrue(fixes.mayBeOnTheirWay(hidden, nowMs = 100_100L))
    }

    @Test
    fun aProviderThatHoldsNothingBackIsNeverAwaited() {
        val direct = hidden.copy(maxUpdateDelayMs = 0L)
        assertFalse(fixes.mayBeOnTheirWay(direct, nowMs = 100_000L))
    }

    @Test
    fun onlyARequestThatMayHoldBackNeedsAFlush() {
        val shown = plan(TrackingStateStore.PROFILE_MOVING, unwatched = false)
        val stop = plan(TrackingStateStore.PROFILE_STATIONARY, unwatched = true)
        for (plan in listOf(hidden, shown, stop)) {
            assertTrue(fixes.mayBeHeldBack(plan))
            // As Play services from before 2023 are asked on Android 12.
            assertFalse(fixes.mayBeHeldBack(plan.copy(maxUpdateDelayMs = 0L)))
        }
        // Nobody knows what was asked before.
        assertTrue(fixes.mayBeHeldBack(null))
    }
}
