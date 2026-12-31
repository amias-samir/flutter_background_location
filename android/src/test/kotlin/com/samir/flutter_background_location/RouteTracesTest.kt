package com.samir.flutter_background_location

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** What the phone's preference files still say about a route, and until when. */
class RouteTracesTest {
    private val preferences = FakeSharedPreferences()
    private val store = testStateStore(preferences)

    private fun naming(route: String): Set<String> =
        preferences.all.filterValues { "$it".contains(route) }.keys

    private fun steps() = StepSnapshot("generation-a", 3_441L, StepCoverage.UNAVAILABLE)

    @Test
    fun `a route that ended is named by what Dart still has to take, and erasing it leaves nothing`() {
        store.begin("route-a", TrackingConfiguration.fromMap(null))
        store.beginCaptureGeneration("new_track", generationId = "generation-a")
        store.checkpointSteps(steps())
        assertTrue("active_track_id" in naming("route-a"))
        val action = store.recordPendingUserAction("route-a", "stop", "notification")
        store.finalizeSteps(steps())
        store.stop("user_completed")

        // The last steps and the tap in the notification wait for Dart.
        assertEquals(setOf("step_final", "pending_user_action_track_id"), naming("route-a"))
        assertTrue(store.acknowledgePendingUserAction(action["actionId"] as String))
        store.clearSteps("route-a")
        assertEquals(emptySet<String>(), naming("route-a"))
    }

    @Test
    fun `the days of the support report name no route`() {
        val measured = FakeSharedPreferences()
        val meter = CaptureMeter(measured)
        meter.note(recording = true, stopProfile = false, lowPower = false, nowMs = 0L, wallMs = 0L)
        meter.save(nowMs = 60_000L, wallMs = 60_000L)

        val stored = measured.all.values.joinToString()
        assertTrue(stored.all { it.isDigit() || it == ',' || it == ';' })
    }
}
