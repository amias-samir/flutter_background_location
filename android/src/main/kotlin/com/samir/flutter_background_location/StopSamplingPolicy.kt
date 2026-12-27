package com.samir.flutter_background_location

/**
 * How often an adaptive route is sampled. Motion policy 2
 * ([StationaryPolicyV2]) says when a stop begins and what may end it; sampling
 * policy 3 ([adaptsStops]) saves energy around it without losing path:
 *
 * - A departure that turns out to be none (somebody picks up the phone, walks
 *   to the next room) goes back to the stop once [PATIENCE_MS] passed without
 *   more movement and a good, recent fix is still at the place.
 * - A measured speed at the place counts as movement at once, so a departure
 *   that begins inside the stop's radius is recorded from its start.
 * - From [LOW_POWER_AFTER_MS] on a stop needs no satellites. The first hint of
 *   movement asks for them again, before movement is certain. A phone whose
 *   satellites need too long keeps the ordinary rate at its stops.
 *
 * Shared with the Swift `StopSamplingPolicy` through
 * `test/fixtures/cross_language/stop_sampling_v1.json`. Pure Kotlin, confined
 * to the service's main thread; every time is on one clock. Which fixes belong
 * to a stop is decided in Dart and doesn't depend on it.
 */
internal class StopSamplingPolicy(
    private val motion: StationaryPolicyV2,
    private val adaptsStops: Boolean,
) {
    enum class Rate {
        MOVING,
        STOP,
        LOW_POWER,
        ;

        val isStop: Boolean get() = this != MOVING
    }

    var rate: Rate = Rate.MOVING
        private set

    /** Whether steps are counted, which notice movement that readings miss. */
    var countsSteps = false

    /** Why the profile last changed, a `REASON_` code of the motion policy. */
    val lastTransitionReason: String? get() = motion.lastTransitionReason

    // The stop just left while it may still turn out to be a false alarm.
    private var left: StationaryPolicyV2.Evidence? = null
    private var leftAtMs = 0L
    private var movementAtMs = 0L
    private var lastGoodFix: StationaryPolicyV2.Evidence? = null

    private var stopSinceMs = 0L
    private var alertUntilMs = Long.MIN_VALUE

    private data class StepReport(val atMs: Long, val total: Long)

    // The reports of the last window, and the one before it.
    private val stepReports = ArrayDeque<StepReport>()

    private var lowPowerEndedAtMs: Long? = null
    private var satellitesAskedAtMs: Long? = null
    private var slowWakes = 0
    private var satellitesWokeAfterMs: Long? = null

    fun onReading(reading: StationaryPolicyV2.Reading, nowMs: Long): Rate {
        motion.onReading(reading, nowMs)
        if (motion.isMovingReading(reading)) noteMovement(reading.recordedAtMs, nowMs)
        return review(nowMs)
    }

    /** Fused sensor evidence of movement. */
    fun onMovingEvidence(nowMs: Long): Rate {
        motion.onMovingEvidence(nowMs)
        noteMovement(nowMs, nowMs)
        return review(nowMs)
    }

    fun onActivityUnavailable(nowMs: Long): Rate {
        motion.onActivityUnavailable(nowMs)
        return review(nowMs)
    }

    /** The steps counted so far in this capture, [total]. */
    fun onSteps(total: Long, nowMs: Long): Rate {
        if (stepReports.isNotEmpty() && total < stepReports.last().total) stepReports.clear()
        while (stepReports.size > 1 && nowMs - stepReports[1].atMs > STEP_WINDOW_MS) {
            stepReports.removeFirst()
        }
        val moved = stepReports.isNotEmpty() &&
            total - stepReports.first().total >= STEPS_OF_MOVEMENT
        if (moved) stepReports.clear()
        stepReports.addLast(StepReport(nowMs, total))
        if (moved) noteMovement(nowMs, nowMs)
        return review(nowMs)
    }

    fun onFix(fix: StationaryPolicyV2.Fix, nowMs: Long): Rate {
        motion.onFix(fix)
        if (rate == Rate.LOW_POWER && looksGone(fix)) alertUntilMs = nowMs + ALERT_MS
        val evidence = motion.evidenceOf(fix)
        if (adaptsStops && evidence != null) {
            noteSatellites(fix)
            val moves = StationaryPolicyV2.dopplerConfirmsDeparture(fix.speed, fix.speedAccuracy)
            val accuracy = fix.accuracyMeters ?: Double.MAX_VALUE
            if (motion.profile == StationaryPolicyV2.Profile.STATIONARY) {
                val place = motion.place
                if (moves && place != null && accuracy <= SPEED_MAXIMUM_ACCURACY_METERS) {
                    motion.endForSpeed(fix.observedAtMs)
                }
            } else {
                if (accuracy <= GOOD_ACCURACY_METERS) lastGoodFix = evidence
                // Certainly gone: nothing to return to.
                left?.let { if (moves && !StationaryPolicyV2.isInside(it, evidence)) left = null }
            }
        }
        return review(nowMs)
    }

    /**
     * Whether fixes may arrive late: not at a stop, where the next one can be
     * the departure, and not while a departure may still be a false alarm.
     */
    fun toleratesBatches(nowMs: Long): Boolean =
        rate == Rate.MOVING && (left == null || nowMs - leftAtMs >= CERTAIN_AFTER_MS)

    /** Advances the rules that depend on time alone. */
    fun evaluate(nowMs: Long): Rate {
        motion.evaluate(nowMs)
        return review(nowMs)
    }

    /**
     * How long the satellites took after a low-power stop, once per answer;
     * null when nothing new is known.
     */
    fun takeSatelliteWake(): Long? = satellitesWokeAfterMs.also { satellitesWokeAfterMs = null }

    private fun noteMovement(atMs: Long, nowMs: Long) {
        if (rate == Rate.MOVING) movementAtMs = maxOf(movementAtMs, atMs)
        if (rate.isStop) alertUntilMs = nowMs + ALERT_MS
    }

    private fun review(nowMs: Long): Rate {
        val wasStop = rate.isStop
        if (wasStop && motion.profile == StationaryPolicyV2.Profile.MOVING) {
            // A departure seen in the fixes themselves is no false alarm.
            left = motion.leftPlace.takeIf {
                adaptsStops && motion.lastTransitionReason in REVOCABLE_REASONS
            }
            leftAtMs = nowMs
            movementAtMs = nowMs
            lastGoodFix = null
        } else if (motion.profile == StationaryPolicyV2.Profile.MOVING) {
            returnIfFalseAlarm(nowMs)
        }
        val stops = motion.profile == StationaryPolicyV2.Profile.STATIONARY
        if (stops && !wasStop) {
            left = null
            stopSinceMs = nowMs
            alertUntilMs = Long.MIN_VALUE
        }
        val next = when {
            !stops -> Rate.MOVING
            adaptsStops && slowWakes < SLOW_WAKES_ALLOWED &&
                nowMs - stopSinceMs >= LOW_POWER_AFTER_MS && nowMs >= alertUntilMs -> Rate.LOW_POWER
            else -> Rate.STOP
        }
        if (rate == Rate.LOW_POWER && next != Rate.LOW_POWER) lowPowerEndedAtMs = nowMs
        if (next == Rate.STOP) satellitesAskedAtMs = null
        if (wasStop && next == Rate.MOVING) {
            satellitesAskedAtMs = nowMs.takeIf { lowPowerEndedAtMs.let { it != null && nowMs - it <= ALERT_MS } }
        }
        rate = next
        return next
    }

    private fun returnIfFalseAlarm(nowMs: Long) {
        val place = left ?: return
        val patience = if (countsSteps) PATIENCE_MS else PATIENCE_WITHOUT_STEPS_MS
        if (nowMs - movementAtMs < patience) return
        val fix = lastGoodFix ?: return
        if (fix.observedAtMs <= movementAtMs || nowMs - fix.observedAtMs > RECENT_FIX_MS) return
        if (StationaryPolicyV2.isInside(place, fix)) motion.returnTo(place, nowMs)
    }

    /** A hint only, so also from a fix too coarse to end a stop. */
    private fun looksGone(fix: StationaryPolicyV2.Fix): Boolean {
        val place = motion.place ?: return false
        val accuracy = fix.accuracyMeters?.takeIf { it.isFinite() && !fix.mocked } ?: return false
        return StationaryPolicyV2.distanceMeters(place, fix.latitude, fix.longitude) >
            maxOf(LOW_POWER_DISTANCE_METERS, GONE_ACCURACY_FACTOR * accuracy)
    }

    /**
     * How long a departure waits for its first satellite fix. Only satellites
     * report how precise a speed is, and only the moving rate delivers a fix
     * without a distance to cover first.
     */
    private fun noteSatellites(fix: StationaryPolicyV2.Fix) {
        val askedAt = satellitesAskedAtMs ?: return
        if (fix.observedAtMs <= askedAt || fix.speedAccuracy == null) return
        satellitesAskedAtMs = null
        val wake = fix.observedAtMs - askedAt
        // More than a minute says that the place has no view of the sky, not
        // that the phone is slow.
        if (wake > ALERT_MS) return
        satellitesWokeAfterMs = wake
        slowWakes = if (wake > SLOW_WAKE_MS) slowWakes + 1 else 0
    }

    internal companion object {
        /** Sampling policy implemented here, checked by the quality ledger. */
        const val SAMPLING_POLICY_VERSION = 3

        /** Without more movement for this long, a departure may have been none. */
        const val PATIENCE_MS = 90_000L

        /** The same on a phone that counts no steps, which notices less. */
        const val PATIENCE_WITHOUT_STEPS_MS = 105_000L
        const val RECENT_FIX_MS = 20_000L

        /** A departure that is not undone for this long was one. */
        const val CERTAIN_AFTER_MS = 180_000L
        const val GOOD_ACCURACY_METERS = 30.0
        const val SPEED_MAXIMUM_ACCURACY_METERS = 20.0

        /** Fewer steps within [STEP_WINDOW_MS] are fidgeting. */
        const val STEPS_OF_MOVEMENT = 10L
        const val STEP_WINDOW_MS = 30_000L

        const val LOW_POWER_AFTER_MS = 600_000L

        /** The low-power request: one coarse fix a minute, after 50 m. */
        const val LOW_POWER_INTERVAL_MS = 60_000L
        const val LOW_POWER_DISTANCE_METERS = 50.0
        private const val GONE_ACCURACY_FACTOR = 1.5

        /** How long a hint of movement keeps the satellites on. */
        const val ALERT_MS = 60_000L
        const val SLOW_WAKE_MS = 10_000L

        /** So many slow answers in a row end low power for the capture. */
        const val SLOW_WAKES_ALLOWED = 2

        private val REVOCABLE_REASONS = setOf(
            StationaryPolicyV2.REASON_MOVING_READINGS,
            StationaryPolicyV2.REASON_MOVING_TRANSITION,
            StationaryPolicyV2.REASON_TRANSITION_EXIT,
            StationaryPolicyV2.REASON_MOVING_EVIDENCE,
            StationaryPolicyV2.REASON_SPEED_AT_STOP,
        )
    }
}
