package com.samir.flutter_background_location

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** Whether the user is told that a route ended by itself. */
class UnaskedEndTest {
    private val store = testStateStore(FakeSharedPreferences()).apply {
        begin("route-a", TrackingConfiguration.fromMap(null))
    }

    @Test
    fun `a start that fails at once is only the app's to report`() {
        assertFalse(store.hadRecorded())

        store.beginCaptureGeneration("new_track", timestamp = 100_000L)
        assertFalse(store.hadRecorded(now = 101_000L))
    }

    @Test
    fun `a route that had recorded, or tried for a while, is reported`() {
        store.beginCaptureGeneration("new_track", timestamp = 100_000L)
        assertTrue(store.hadRecorded(now = 130_000L))

        store.markProviderCallback(100_500L)
        assertTrue(store.hadRecorded(now = 101_000L))

        store.beginCaptureGeneration("process_recovery", timestamp = 200_000L)
        assertTrue(store.hadRecorded(now = 200_100L))
    }
}

/** A pause or stop whose process died before the route had ended. */
class UnfinishedStopTest {
    private val store = testStateStore(FakeSharedPreferences()).apply {
        begin("route-a", TrackingConfiguration.fromMap(null))
    }

    @Test
    fun `an activity reading does not start the route again`() {
        val generation = store.nextActivityRecognitionGeneration()
        assertTrue(store.acceptsActivityRecognitionEvent("route-a", generation))

        store.markState(TrackingStateStore.STATE_STOPPING, TrackingStateStore.PROFILE_MOVING)
        assertFalse(store.acceptsActivityRecognitionEvent("route-a", generation))
    }

    @Test
    fun `the readings of an ended route can still be ended`() {
        assertNull(store.newestActivityRecognitionGeneration)
        store.nextActivityRecognitionGeneration()
        val newest = store.nextActivityRecognitionGeneration()

        for (end in listOf({ store.interrupt("stopped") }, { store.pause() }, { store.stop(null) })) {
            end()
            assertNull(store.activityRecognitionGeneration)
            assertEquals(newest, store.newestActivityRecognitionGeneration)
        }
    }
}

/** What kept a route from recording, as its status and its next fix tell it. */
class CaptureBlockTest {
    private val preferences = FakeSharedPreferences()
    private val store = testStateStore(preferences).apply {
        begin("route-a", TrackingConfiguration.fromMap(null))
    }

    @Test
    fun `the first fix after a blockage names it, also in a new process`() {
        store.beginCaptureBlock(CaptureBlocker.LOCATION_SERVICES_DISABLED, timestamp = 1_000L)

        val restarted = testStateStore(preferences)
        assertEquals("location_services_disabled", restarted.captureBlocker)
        assertEquals(1_000L, restarted.captureBlockedSince)

        restarted.endCaptureBlock()
        assertNull(restarted.captureBlocker)
        assertNull(restarted.captureBlockedSince)
        assertEquals("location_services_disabled", restarted.takeCaptureBlockedBy(9_000L))
        assertNull(restarted.takeCaptureBlockedBy(10_000L))
    }

    @Test
    fun `a fix from before the blockage leaves it to the first one after`() {
        store.beginCaptureBlock(CaptureBlocker.BATTERY_SAVER_STOPS_LOCATION, timestamp = 5_000L)
        store.endCaptureBlock()

        assertNull(store.takeCaptureBlockedBy(4_999L))
        assertEquals("battery_saver_stops_location", store.takeCaptureBlockedBy(8_000L))
        assertNull(store.takeCaptureBlockedBy(9_000L))
    }

    @Test
    fun `every fix names a blocker that is still in effect`() {
        store.beginCaptureBlock(CaptureBlocker.BATTERY_SAVER_STOPS_LOCATION, timestamp = 1_000L)

        assertEquals("battery_saver_stops_location", store.takeCaptureBlockedBy(2_000L))
        assertEquals("battery_saver_stops_location", store.takeCaptureBlockedBy(3_000L))
    }

    @Test
    fun `one blockage keeps its beginning when its cause changes`() {
        store.beginCaptureBlock(CaptureBlocker.LOCATION_SERVICES_DISABLED, timestamp = 1_000L)
        store.beginCaptureBlock(CaptureBlocker.FOREGROUND_LOCATION_REQUIRED, timestamp = 2_000L)

        assertEquals("foreground_location_required", store.captureBlocker)
        assertEquals(1_000L, store.captureBlockedSince)
    }

    @Test
    fun `Battery Saver does not hide that access was missing`() {
        store.beginCaptureBlock(CaptureBlocker.LOCATION_SERVICES_DISABLED, timestamp = 1_000L)
        store.endCaptureBlock()
        store.beginCaptureBlock(CaptureBlocker.BATTERY_SAVER_STOPS_LOCATION, timestamp = 2_000L)

        assertEquals("location_services_disabled", store.takeCaptureBlockedBy(3_000L))
    }

    @Test
    fun `a fix that was not journaled leaves the blocker to the next one`() {
        store.beginCaptureBlock(CaptureBlocker.PRECISE_LOCATION_REQUIRED, timestamp = 1_000L)
        store.endCaptureBlock()
        val code = store.takeCaptureBlockedBy(2_000L)!!
        store.returnCaptureBlockedBy(code)

        assertEquals("precise_location_required", store.takeCaptureBlockedBy(3_000L))
    }

    @Test
    fun `continuing the route keeps its blocker, another route has none`() {
        store.beginCaptureBlock(CaptureBlocker.LOCATION_SERVICES_DISABLED, timestamp = 1_000L)
        store.interrupt("Android could not restore tracking.")
        assertNull(store.captureBlocker)

        // The app continues an interrupted route by starting it again.
        store.begin("route-a", TrackingConfiguration.fromMap(null))
        assertNull(store.captureBlocker)
        assertEquals("location_services_disabled", store.takeCaptureBlockedBy(2_000L))

        store.beginCaptureBlock(CaptureBlocker.LOCATION_SERVICES_DISABLED, timestamp = 3_000L)
        store.begin("route-b", TrackingConfiguration.fromMap(null))
        assertNull(store.captureBlocker)
        assertNull(store.takeCaptureBlockedBy(4_000L))
    }
}
