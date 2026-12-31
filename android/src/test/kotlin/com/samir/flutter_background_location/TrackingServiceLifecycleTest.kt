package com.samir.flutter_background_location

import com.samir.flutter_background_location.TrackingServiceLifecycle.CaptureStart
import com.samir.flutter_background_location.TrackingServiceLifecycle.FailedCommand
import com.samir.flutter_background_location.TrackingServiceLifecycle.WatchdogAction
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class TrackingServiceLifecycleTest {
    @Test
    fun `service remains started only during active capture`() {
        assertTrue(
            TrackingServiceLifecycle.shouldRemainStarted(
                captureStarted = true,
                trackingEnabled = true,
                isPaused = false,
                hasTrackId = true,
            ),
        )

        assertFalse(
            TrackingServiceLifecycle.shouldRemainStarted(
                captureStarted = false,
                trackingEnabled = true,
                isPaused = false,
                hasTrackId = true,
            ),
        )
        assertFalse(
            TrackingServiceLifecycle.shouldRemainStarted(
                captureStarted = false,
                trackingEnabled = false,
                isPaused = true,
                hasTrackId = true,
            ),
        )
        assertFalse(
            TrackingServiceLifecycle.shouldRemainStarted(
                captureStarted = false,
                trackingEnabled = false,
                isPaused = false,
                hasTrackId = false,
            ),
        )
    }
}

class BootRestoreDecisionTest {
    private fun decide(
        trackingEnabled: Boolean = true,
        isPaused: Boolean = false,
        state: String = TrackingStateStore.STATE_TRACKING,
        hasTrackId: Boolean = true,
        sdkInt: Int = 34,
        foreground: Boolean = true,
        background: Boolean = true,
    ) = TrackingServiceLifecycle.bootRestore(
        trackingEnabled = trackingEnabled,
        isPaused = isPaused,
        state = state,
        hasTrackId = hasTrackId,
        sdkInt = sdkInt,
        hasForegroundLocation = foreground,
        hasBackgroundLocation = background,
    )

    @Test
    fun `only a capturing route is restored`() {
        org.junit.Assert.assertEquals(TrackingServiceLifecycle.BootRestore.RESTORE, decide())
        org.junit.Assert.assertEquals(
            TrackingServiceLifecycle.BootRestore.SKIP,
            decide(trackingEnabled = false),
        )
        org.junit.Assert.assertEquals(TrackingServiceLifecycle.BootRestore.SKIP, decide(isPaused = true))
        org.junit.Assert.assertEquals(TrackingServiceLifecycle.BootRestore.SKIP, decide(hasTrackId = false))
        org.junit.Assert.assertEquals(
            TrackingServiceLifecycle.BootRestore.SKIP,
            decide(state = TrackingStateStore.STATE_INTERRUPTED),
        )
    }

    @Test
    fun `a pause or stop that had begun is never undone`() {
        org.junit.Assert.assertEquals(
            TrackingServiceLifecycle.BootRestore.SKIP,
            decide(state = TrackingStateStore.STATE_STOPPING),
        )
    }

    @Test
    fun `while-in-use permission interrupts instead of starting from boot`() {
        org.junit.Assert.assertEquals(
            TrackingServiceLifecycle.BootRestore.INTERRUPT,
            decide(sdkInt = 34, background = false),
        )
        org.junit.Assert.assertEquals(
            TrackingServiceLifecycle.BootRestore.INTERRUPT,
            decide(sdkInt = 29, background = false),
        )
        org.junit.Assert.assertEquals(
            TrackingServiceLifecycle.BootRestore.RESTORE,
            decide(sdkInt = 28, background = false),
        )
        org.junit.Assert.assertEquals(
            TrackingServiceLifecycle.BootRestore.INTERRUPT,
            decide(foreground = false),
        )
    }
}

class CaptureBlockerDecisionTest {
    private fun decide(
        locationServicesEnabled: Boolean = true,
        fine: Boolean = true,
        coarse: Boolean = true,
        saver: Boolean = false,
        screenOn: Boolean = true,
    ) = TrackingServiceLifecycle.captureBlocker(
        locationServicesEnabled = locationServicesEnabled,
        hasFineLocation = fine,
        hasCoarseLocation = coarse,
        batterySaverStopsLocation = saver,
        screenOn = screenOn,
    )

    @Test
    fun `missing access is named, the first cause to fix first`() {
        assertEquals(null, decide())
        assertEquals("location_services_disabled", decide(locationServicesEnabled = false))
        assertEquals(
            "location_services_disabled",
            decide(locationServicesEnabled = false, fine = false, coarse = false),
        )
        assertEquals("foreground_location_required", decide(fine = false, coarse = false))
        assertEquals("precise_location_required", decide(fine = false))
    }

    @Test
    fun `Battery Saver blocks only while the screen is off`() {
        assertEquals("battery_saver_stops_location", decide(saver = true, screenOn = false))
        assertEquals(null, decide(saver = true, screenOn = true))
        assertEquals(null, decide(saver = false, screenOn = false))
        assertEquals("precise_location_required", decide(fine = false, saver = true, screenOn = false))
    }

    @Test
    fun `capture waits for missing access, not for Battery Saver`() {
        assertTrue(CaptureBlocker.waits("location_services_disabled"))
        assertTrue(CaptureBlocker.waits("foreground_location_required"))
        assertTrue(CaptureBlocker.waits("precise_location_required"))
        assertFalse(CaptureBlocker.waits("battery_saver_stops_location"))
        assertFalse(CaptureBlocker.waits(null))
    }
}

class CaptureStartDecisionTest {
    @Test
    fun `a first start without access fails, as before`() {
        for (blocker in listOf("location_services_disabled", "foreground_location_required")) {
            assertEquals(CaptureStart.FAIL, TrackingServiceLifecycle.captureStart(blocker, firstStart = true))
        }
    }

    @Test
    fun `every other start without access waits`() {
        for (blocker in listOf(
            "location_services_disabled",
            "foreground_location_required",
            "precise_location_required",
        )) {
            assertEquals(CaptureStart.WAIT, TrackingServiceLifecycle.captureStart(blocker, firstStart = false))
        }
        // The user picked an approximate location in Android's own dialog.
        assertEquals(
            CaptureStart.WAIT,
            TrackingServiceLifecycle.captureStart("precise_location_required", firstStart = true),
        )
    }

    @Test
    fun `with access, or under Battery Saver, it records`() {
        for (firstStart in listOf(true, false)) {
            assertEquals(CaptureStart.RECORD, TrackingServiceLifecycle.captureStart(null, firstStart))
            assertEquals(
                CaptureStart.RECORD,
                TrackingServiceLifecycle.captureStart("battery_saver_stops_location", firstStart),
            )
        }
    }
}

class FailedCommandDecisionTest {
    private fun decide(
        endsRoute: Boolean = false,
        firstStart: Boolean = false,
        live: Boolean = false,
        routeActive: Boolean = true,
    ) = TrackingServiceLifecycle.failedCommand(endsRoute, firstStart, live, routeActive)

    @Test
    fun `a refused start or update never ends a running or waiting capture`() {
        assertEquals(FailedCommand.GO_ON, decide(live = true))
        assertEquals(FailedCommand.GO_ON, decide(live = true, firstStart = true))
    }

    @Test
    fun `a pause or stop always ends it`() {
        assertEquals(FailedCommand.FAIL, decide(endsRoute = true, live = true))
        assertEquals(FailedCommand.FAIL, decide(endsRoute = true))
    }

    @Test
    fun `without a capture only a first start fails`() {
        assertEquals(FailedCommand.FAIL, decide(firstStart = true))
        assertEquals(FailedCommand.INTERRUPT, decide())
        assertEquals(FailedCommand.CLOSE, decide(routeActive = false))
    }
}

class CaptureWatchdogDecisionTest {
    private fun decide(
        serviceAlive: Boolean = false,
        trackingEnabled: Boolean = true,
        isPaused: Boolean = false,
        state: String = TrackingStateStore.STATE_TRACKING,
        hasTrackId: Boolean = true,
        endedByUser: Boolean = false,
        sdkInt: Int = 34,
        foreground: Boolean = true,
        background: Boolean = true,
    ) = TrackingServiceLifecycle.watchdog(
        serviceAlive = serviceAlive,
        trackingEnabled = trackingEnabled,
        isPaused = isPaused,
        state = state,
        hasTrackId = hasTrackId,
        endedByUser = endedByUser,
        sdkInt = sdkInt,
        hasForegroundLocation = foreground,
        hasBackgroundLocation = background,
    )

    @Test
    fun `a route that died is recorded again`() {
        assertEquals(WatchdogAction.RESTART, decide())
        assertEquals(WatchdogAction.KEEP_WATCHING, decide(serviceAlive = true))
    }

    @Test
    fun `the checks end with the route`() {
        assertEquals(WatchdogAction.END, decide(trackingEnabled = false))
        assertEquals(WatchdogAction.END, decide(isPaused = true))
        assertEquals(WatchdogAction.END, decide(state = TrackingStateStore.STATE_INTERRUPTED))
        assertEquals(WatchdogAction.END, decide(hasTrackId = false))
        assertEquals(WatchdogAction.END, decide(serviceAlive = true, trackingEnabled = false))
    }

    @Test
    fun `a pause or stop that had begun when the process died is not undone`() {
        assertEquals(WatchdogAction.END, decide(state = TrackingStateStore.STATE_STOPPING))
    }

    @Test
    fun `the user's own stop is asked about, never undone`() {
        assertEquals(WatchdogAction.ASK, decide(endedByUser = true))
        // They have opened the app since, and it records again.
        assertEquals(WatchdogAction.KEEP_WATCHING, decide(serviceAlive = true, endedByUser = true))
    }

    @Test
    fun `a restart Android would refuse is not tried`() {
        assertEquals(WatchdogAction.ASK, decide(foreground = false))
        assertEquals(WatchdogAction.ASK, decide(background = false))
        assertEquals(WatchdogAction.RESTART, decide(sdkInt = 28, background = false))
    }
}

class UserActionHandoverTest {
    private fun isDone(state: String, isTracking: Boolean) =
        TrackingServiceLifecycle.userActionIsDone(state = state, isTracking = isTracking)

    @Test
    fun `the app gets a tapped pause or stop once the route's last fixes are in`() {
        assertFalse(isDone(TrackingStateStore.STATE_STOPPING, isTracking = true))
        assertTrue(isDone(TrackingStateStore.STATE_PAUSED, isTracking = false))
        assertTrue(isDone(TrackingStateStore.STATE_IDLE, isTracking = false))
        assertTrue(isDone(TrackingStateStore.STATE_FAILED, isTracking = false))
    }

    @Test
    fun `a process that died meanwhile keeps nothing back`() {
        assertTrue(isDone(TrackingStateStore.STATE_STOPPING, isTracking = false))
    }

    @Test
    fun `an action the app never applied is still told while the route records`() {
        assertTrue(isDone(TrackingStateStore.STATE_TRACKING, isTracking = true))
    }
}

class ProviderRetryPolicyTest {
    @Test
    fun `missing play services is told apart from an update`() {
        for (code in listOf(1, 3, 9)) assertTrue(ProviderRetryPolicy.isPlayServicesMissing(code))
        for (code in listOf(0, 2, 18)) assertFalse(ProviderRetryPolicy.isPlayServicesMissing(code))
    }

    @Test
    fun `play services updates and binder failures are retried`() {
        assertTrue(ProviderRetryPolicy.isTransient(statusCode = 18, securityFailure = false))
        assertTrue(ProviderRetryPolicy.isTransient(statusCode = 17, securityFailure = false))
        assertTrue(ProviderRetryPolicy.isTransient(statusCode = 8, securityFailure = false))
        assertTrue(ProviderRetryPolicy.isTransient(statusCode = null, securityFailure = false))
    }

    @Test
    fun `permanent refusals and revoked permission are not retried`() {
        assertFalse(ProviderRetryPolicy.isTransient(statusCode = 10, securityFailure = false))
        assertFalse(ProviderRetryPolicy.isTransient(statusCode = 16, securityFailure = false))
        assertFalse(ProviderRetryPolicy.isTransient(statusCode = null, securityFailure = true))
    }

    /** There they make Android forget the restart it has planned; elsewhere they bring it on. */
    @Test
    fun `periodic readings do not start the app on Android 12 and 13`() {
        for (sdk in 21..36) {
            assertEquals(
                sdk !in 31..33,
                TrackingServiceLifecycle.readingMayStartApp(sdk, isExemptFromBatteryOptimization = false),
            )
            assertTrue(
                TrackingServiceLifecycle.readingMayStartApp(sdk, isExemptFromBatteryOptimization = true),
            )
        }
    }

    @Test
    fun `requests are repeated only soon after an update of the app`() {
        val now = 1_800_000_000_000L
        assertEquals(
            listOf(5_000L, 30_000L),
            ProviderRetryPolicy.repeatsAfterUpdateMs(now, appUpdatedAtMs = now - 300L),
        )
        for (updatedAt in listOf(now - 3_600_000L, now + 60_000L, 0L)) {
            assertEquals(
                emptyList<Long>(),
                ProviderRetryPolicy.repeatsAfterUpdateMs(now, updatedAt),
            )
        }
    }

    @Test
    fun `the waiting notice sounds only for a route that waits unseen`() {
        fun alerts(waiting: Boolean = true, starting: Boolean = false, appShown: Boolean = false) =
            TrackingServiceLifecycle.alertsWaiting(waiting, starting, appShown)

        assertTrue(alerts())
        // Access is back and the capture starts in a moment.
        assertFalse(alerts(starting = true))
        assertFalse(alerts(appShown = true))
        assertFalse(alerts(waiting = false))
    }

    @Test
    fun `retries back off and end after about two minutes`() {
        var total = 0L
        for (attempt in 1..ProviderRetryPolicy.maximumAttempts) {
            val delay = ProviderRetryPolicy.delayMs(attempt)
            org.junit.Assert.assertNotNull(delay)
            total += delay!!
        }
        org.junit.Assert.assertNull(ProviderRetryPolicy.delayMs(ProviderRetryPolicy.maximumAttempts + 1))
        assertTrue(total in 90_000L..150_000L)
    }
}
