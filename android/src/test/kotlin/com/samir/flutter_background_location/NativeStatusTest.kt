package com.samir.flutter_background_location

import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** The status table both sides share, and the persisted state behind it. */
class NativeStatusTest {
    private val store = testStateStore()

    @After
    fun noServiceRuns() {
        LocationTrackingService.isServiceAliveNow = false
        LocationTrackingService.isCaptureAliveNow = false
    }

    @Test
    fun `every situation of the shared table is reported as agreed`() {
        val cases = JSONObject(
            javaClass.getResource("/native_status_v1.json")!!.readText(),
        ).getJSONArray("cases")
        assertTrue(cases.length() > 0)
        for (index in 0 until cases.length()) {
            val case = cases.getJSONObject(index)
            val input = case.getJSONObject("input")
            val expected = case.getJSONObject("expected")
            assertEquals(
                case.getString("name"),
                NativeStatus(
                    actualState = expected.getString("actualState"),
                    lifecycle = expected.getString("lifecycle"),
                    isTracking = expected.getBoolean("isTracking"),
                ),
                NativeStatus.of(
                    captureAlive = input.getBoolean("captureAlive"),
                    waitingForAccess = input.getBoolean("waitingForAccess"),
                    serviceAlive = input.getBoolean("serviceAlive"),
                    trackingEnabled = input.getBoolean("trackingEnabled"),
                    isPaused = input.getBoolean("isPaused"),
                    hasTrackId = input.getBoolean("hasTrackId"),
                    state = input.getString("state"),
                    startFresh = input.getBoolean("startFresh"),
                ),
            )
        }
    }

    @Test
    fun `an interrupted route is interrupted while its service still closes`() {
        LocationTrackingService.isServiceAliveNow = true
        store.begin("route-a", TrackingConfiguration.fromMap(null))
        store.interrupt("Android could not restore tracking.")

        assertEquals("interrupted", store.nativeStatus().lifecycle)
        assertFalse(store.isActuallyTracking())
    }

    @Test
    fun `a route waiting for location access still counts as tracking`() {
        LocationTrackingService.isServiceAliveNow = true
        store.begin("route-a", TrackingConfiguration.fromMap(null))
        store.markState(TrackingStateStore.STATE_TRACKING, TrackingStateStore.PROFILE_IDLE)
        store.beginCaptureBlock(CaptureBlocker.LOCATION_SERVICES_DISABLED)

        assertEquals("waiting", store.nativeStatus().actualState)
        assertEquals("tracking", store.nativeStatus().lifecycle)
        assertTrue(store.isActuallyTracking())
    }

    @Test
    fun `a waiting route whose process died is interrupted`() {
        store.begin("route-a", TrackingConfiguration.fromMap(null))
        store.markState(TrackingStateStore.STATE_TRACKING, TrackingStateStore.PROFILE_IDLE)
        store.beginCaptureBlock(CaptureBlocker.LOCATION_SERVICES_DISABLED)

        assertEquals("interrupted", store.nativeStatus().lifecycle)
        assertFalse(store.isActuallyTracking())
    }
}
