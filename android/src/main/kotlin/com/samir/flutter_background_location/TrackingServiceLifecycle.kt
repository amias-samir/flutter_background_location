package com.samir.flutter_background_location

/** Pure lifecycle policy shared by service restart and task-removal handling. */
internal object TrackingServiceLifecycle {
    fun shouldRemainStarted(
        captureStarted: Boolean,
        trackingEnabled: Boolean,
        isPaused: Boolean,
        hasTrackId: Boolean,
    ): Boolean =
        captureStarted && trackingEnabled && !isPaused && hasTrackId

    /**
     * Whether a route in this [state] records again by itself after its process
     * died. An interrupted one waits for the user, and one whose pause or stop
     * had begun for the app to finish that.
     */
    fun goesOnByItself(state: String): Boolean =
        state != TrackingStateStore.STATE_INTERRUPTED &&
            state != TrackingStateStore.STATE_STOPPING

    /**
     * Whether the notice that a route waits should sound now. Not while a
     * start is under way: access came back, and the route records again in
     * a moment. Not while somebody looks at the app either.
     */
    fun alertsWaiting(waiting: Boolean, starting: Boolean, appShown: Boolean): Boolean =
        waiting && !starting && !appShown

    /**
     * Whether a periodic activity reading may start the app's process after
     * Android killed it. Android waits before it starts a killed service
     * again, for minutes when memory is short, and a reading comes every few
     * seconds. Mostly that ends the wait. But Android 12 and 13 drop the
     * restart they have planned once the process runs in the background, and
     * then refuse ours, unless the app is exempt from battery optimization.
     * Transitions always may start it: Android lets them start the service.
     */
    fun readingMayStartApp(sdkInt: Int, isExemptFromBatteryOptimization: Boolean): Boolean =
        sdkInt !in API_S..API_TIRAMISU || isExemptFromBatteryOptimization

    /**
     * Whether the app may act on a Pause or Stop tapped in the notification.
     * Not while the phone is still ending the route: its last fixes and steps
     * would reach a route the app has closed already.
     */
    fun userActionIsDone(state: String, isTracking: Boolean): Boolean =
        !isTracking || state != TrackingStateStore.STATE_STOPPING

    /** What a boot or package-replaced broadcast does with a persisted route. */
    enum class BootRestore {
        /** No route was capturing; nothing to do. */
        SKIP,

        /** Start the service to resume capture. */
        RESTORE,

        /**
         * The route cannot be captured from the background, so it is marked
         * interrupted instead of starting a service that Android would refuse
         * (API 34+ throws on `startForeground`) or that would receive no fixes.
         */
        INTERRUPT,
    }

    /**
     * A location foreground service started from a boot broadcast runs in the
     * background, so it needs foreground location and, from API 29, background
     * location as well.
     */
    fun bootRestore(
        trackingEnabled: Boolean,
        isPaused: Boolean,
        state: String,
        hasTrackId: Boolean,
        sdkInt: Int,
        hasForegroundLocation: Boolean,
        hasBackgroundLocation: Boolean,
    ): BootRestore {
        if (!trackingEnabled || isPaused || !hasTrackId || !goesOnByItself(state)) {
            return BootRestore.SKIP
        }
        if (!hasForegroundLocation) return BootRestore.INTERRUPT
        if (sdkInt >= API_Q && !hasBackgroundLocation) return BootRestore.INTERRUPT
        return BootRestore.RESTORE
    }

    /**
     * Why capture cannot record now, or null; the first cause to fix comes
     * first. An approximate location is kilometres wide, so it blocks too.
     */
    fun captureBlocker(
        locationServicesEnabled: Boolean,
        hasFineLocation: Boolean,
        hasCoarseLocation: Boolean,
        batterySaverStopsLocation: Boolean,
        screenOn: Boolean,
    ): String? = when {
        !locationServicesEnabled -> CaptureBlocker.LOCATION_SERVICES_DISABLED
        !hasFineLocation && !hasCoarseLocation -> CaptureBlocker.FOREGROUND_LOCATION_REQUIRED
        !hasFineLocation -> CaptureBlocker.PRECISE_LOCATION_REQUIRED
        batterySaverStopsLocation && !screenOn -> CaptureBlocker.BATTERY_SAVER_STOPS_LOCATION
        else -> null
    }

    /** What a capture start does with the [CaptureBlocker] in effect. */
    enum class CaptureStart {
        /** Nothing keeps the route from recording. */
        RECORD,

        /** The route waits, and records by itself once it can. */
        WAIT,

        /** The start fails, and the app that asked for it can say why. */
        FAIL,
    }

    /**
     * [firstStart] is whether the app just asked for this route to start. A
     * route that is resumed, restored or already waiting never fails because
     * of missing access.
     */
    fun captureStart(blocker: String?, firstStart: Boolean): CaptureStart = when {
        !CaptureBlocker.waits(blocker) -> CaptureStart.RECORD
        // An approximate location is something the user chose in Android's own
        // dialog, and can change there while the route waits.
        firstStart && blocker != CaptureBlocker.PRECISE_LOCATION_REQUIRED -> CaptureStart.FAIL
        else -> CaptureStart.WAIT
    }

    /** What becomes of the route when a command to the service fails. */
    enum class FailedCommand {
        /** It records or waits as before. */
        GO_ON,

        /** It ends as failed. */
        FAIL,

        /** Nothing records it any more, and the user can continue it. */
        INTERRUPT,

        /** There is none; only the service ends. */
        CLOSE,
    }

    /**
     * [endsRoute] is a pause or stop, which must take effect in any case, and
     * [firstStart] a start by the app. [live] is whether the service records
     * the route, waits for access or prepares to record.
     */
    fun failedCommand(
        endsRoute: Boolean,
        firstStart: Boolean,
        live: Boolean,
        routeActive: Boolean,
    ): FailedCommand = when {
        endsRoute -> FailedCommand.FAIL
        live -> FailedCommand.GO_ON
        firstStart -> FailedCommand.FAIL
        routeActive -> FailedCommand.INTERRUPT
        else -> FailedCommand.CLOSE
    }

    /** What the 15-minute check ([CaptureWatchdog]) does with a route. */
    enum class WatchdogAction {
        /** No route should be recording; the checks end. */
        END,

        /** The service records or waits; check again. */
        KEEP_WATCHING,

        /** The process died; start the service again. */
        RESTART,

        /** Only the user can go on: mark the route interrupted and say so. */
        ASK,
    }

    /**
     * [endedByUser] is whether the user ended the process, for example with
     * "Stop" in Android's list of active apps; recording then never comes
     * back by itself. Whether a service may start is Android's decision: from
     * Android 14 on it refuses most starts while Location is off, but not one
     * of a service it is about to restart itself.
     */
    fun watchdog(
        serviceAlive: Boolean,
        trackingEnabled: Boolean,
        isPaused: Boolean,
        state: String,
        hasTrackId: Boolean,
        endedByUser: Boolean,
        sdkInt: Int,
        hasForegroundLocation: Boolean,
        hasBackgroundLocation: Boolean,
    ): WatchdogAction {
        val restore = bootRestore(
            trackingEnabled = trackingEnabled,
            isPaused = isPaused,
            state = state,
            hasTrackId = hasTrackId,
            sdkInt = sdkInt,
            hasForegroundLocation = hasForegroundLocation,
            hasBackgroundLocation = hasBackgroundLocation,
        )
        return when {
            restore == BootRestore.SKIP -> WatchdogAction.END
            serviceAlive -> WatchdogAction.KEEP_WATCHING
            endedByUser || restore == BootRestore.INTERRUPT -> WatchdogAction.ASK
            else -> WatchdogAction.RESTART
        }
    }

    private const val API_Q = 29
    private const val API_S = 31
    private const val API_TIRAMISU = 33
}

/**
 * Retry policy for a failed fused-location request (REL-01). A Play services
 * update or a binder hiccup used to fail the route permanently; transient
 * failures are now retried with backoff and only an exhausted retry ends
 * capture, as a resumable interruption.
 */
internal object ProviderRetryPolicy {
    /** Delays before each retry; about two minutes in total. */
    private val delaysMs = longArrayOf(2_000L, 5_000L, 15_000L, 30_000L, 60_000L)

    val maximumAttempts: Int get() = delaysMs.size

    /**
     * Status codes of `ApiException` that describe a temporary state of Play
     * services rather than a permanent refusal (`CommonStatusCodes` and
     * `ConnectionResult.SERVICE_UPDATING`).
     */
    private val transientStatusCodes = setOf(
        7, // NETWORK_ERROR
        8, // INTERNAL_ERROR
        13, // ERROR
        14, // INTERRUPTED
        15, // TIMEOUT
        17, // API_NOT_CONNECTED
        18, // SERVICE_UPDATING
        19, // REMOTE_EXCEPTION
        20, // CONNECTION_SUSPENDED_DURING_CALL
        21, // RECONNECTION_TIMED_OUT_DURING_UPDATE
        22, // RECONNECTION_TIMED_OUT
    )

    /**
     * Whether a failure may be retried. [statusCode] is the `ApiException`
     * status, or null for any other exception. A revoked permission is never
     * transient.
     */
    fun isTransient(statusCode: Int?, securityFailure: Boolean): Boolean {
        if (securityFailure) return false
        return statusCode == null || statusCode in transientStatusCodes
    }

    /** Delay before retry number [attempt] (from 1), or null when exhausted. */
    fun delayMs(attempt: Int): Long? = delaysMs.getOrNull(attempt - 1)

    private const val UPDATE_SETTLES_MS = 2L * 60L * 1_000L

    /**
     * When to repeat the requests of a capture that starts now, in
     * milliseconds. Play services delete everything an app asked for when it
     * is updated, also what its new version has asked for a moment before.
     */
    fun repeatsAfterUpdateMs(nowMs: Long, appUpdatedAtMs: Long): List<Long> =
        if (nowMs - appUpdatedAtMs in 0L until UPDATE_SETTLES_MS) {
            listOf(5_000L, 30_000L)
        } else {
            emptyList()
        }

    /** Status message of a route a phone without Google Play services cannot record. */
    const val PLAY_SERVICES_UNAVAILABLE = "google_play_services_unavailable"

    /**
     * `ConnectionResult` codes of a phone where Google Play services is
     * missing, disabled or not genuine. No retry can help there; an update in
     * progress is temporary.
     */
    private val missingPlayServices = setOf(
        1, // SERVICE_MISSING
        3, // SERVICE_DISABLED
        9, // SERVICE_INVALID
    )

    fun isPlayServicesMissing(connectionResult: Int): Boolean =
        connectionResult in missingPlayServices
}

/**
 * Notices a location request that stopped delivering without an error, as
 * happens when Play services restarts and loses it. It is asked for again
 * after a long silence, then ever less often: a phone indoors is silent for
 * good reasons.
 */
internal class ProviderSilenceWatch {
    private var quietSinceMs = 0L
    private var attempts = 0

    /** Capture started, or the provider delivered. */
    @Synchronized
    fun reset(nowMs: Long) {
        quietSinceMs = nowMs
        attempts = 0
    }

    /** Whether to request locations again now; counts as an attempt when so. */
    @Synchronized
    fun shouldRequestAgain(nowMs: Long, expectedIntervalMs: Long): Boolean {
        val first = maxOf(FIRST_WAIT_MS, expectedIntervalMs * EXPECTED_INTERVALS)
        val wait = minOf(first shl minOf(attempts, MAX_DOUBLINGS), maxOf(first, MAX_WAIT_MS))
        if (nowMs - quietSinceMs < wait) return false
        quietSinceMs = nowMs
        attempts += 1
        return true
    }

    companion object {
        const val FIRST_WAIT_MS = 5L * 60L * 1_000L
        const val MAX_WAIT_MS = 60L * 60L * 1_000L
        private const val EXPECTED_INTERVALS = 10L
        private const val MAX_DOUBLINGS = 10
    }
}
