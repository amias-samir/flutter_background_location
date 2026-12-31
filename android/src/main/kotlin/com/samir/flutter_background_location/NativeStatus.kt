package com.samir.flutter_background_location

/**
 * What the status reports for one native situation. Pure, so the table in
 * `test/fixtures/cross_language/native_status_v1.json` holds here and in Dart.
 */
internal data class NativeStatus(
    /** The Android-only detail behind [lifecycle]. */
    val actualState: String,
    val lifecycle: String,
    val isTracking: Boolean,
) {
    companion object {
        const val LIVE = "live"
        const val WAITING = "waiting"
        const val STOPPED = "stopped"

        /**
         * [waitingForAccess] is whether a [CaptureBlocker] keeps the route from
         * recording, and [startFresh] whether the start was asked for moments
         * ago, so its service may still be on the way.
         */
        fun of(
            captureAlive: Boolean,
            waitingForAccess: Boolean,
            serviceAlive: Boolean,
            trackingEnabled: Boolean,
            isPaused: Boolean,
            hasTrackId: Boolean,
            state: String,
            startFresh: Boolean,
        ): NativeStatus {
            val startRequested = state == TrackingStateStore.STATE_STARTING && startFresh
            val actualState = when {
                captureAlive -> LIVE
                isPaused -> TrackingStateStore.STATE_PAUSED
                state == TrackingStateStore.STATE_FAILED -> TrackingStateStore.STATE_FAILED
                !trackingEnabled || !hasTrackId -> STOPPED
                // Asked before the service: one that is still closing after an
                // interruption used to read as starting, and never changed.
                state == TrackingStateStore.STATE_INTERRUPTED ->
                    TrackingStateStore.STATE_INTERRUPTED
                serviceAlive && waitingForAccess -> WAITING
                serviceAlive || startRequested -> TrackingStateStore.STATE_STARTING
                else -> TrackingStateStore.STATE_INTERRUPTED
            }
            return NativeStatus(
                actualState = actualState,
                lifecycle = when (actualState) {
                    LIVE, WAITING -> TrackingStateStore.STATE_TRACKING
                    STOPPED -> TrackingStateStore.STATE_IDLE
                    else -> actualState
                },
                isTracking = when (actualState) {
                    LIVE, WAITING -> true
                    TrackingStateStore.STATE_STARTING -> startRequested
                    else -> false
                },
            )
        }
    }
}
