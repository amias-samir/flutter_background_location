package com.samir.flutter_background_location

import org.json.JSONObject

internal data class TrackingConfiguration(
    val movingIntervalMs: Long = 5_000L,
    val movingDistanceFilterMeters: Float = 5f,
    val stationaryIntervalMs: Long = 20_000L,
    val stationaryDistanceFilterMeters: Float = 20f,
    val stationaryTimeoutMs: Long = 90_000L,
    val stationaryProbeDisplacementMeters: Float = 30f,
    val stationaryConfidenceThreshold: Int = 75,
    val movingConfidenceThreshold: Int = 60,
    val movingConfirmationCount: Int = 1,
    val activityRecognitionIntervalMs: Long = 5_000L,
    val captureIntent: String = "adaptive",
    val activityFreshnessThresholdMs: Long = 30_000L,
    val staleActivityFallback: String = "keepMovingProfile",
    val motionFusionMode: String = "platformActivityOnly",
    val unknownMotionFallback: String = "keepMovingProfile",
    val motionEvidenceFreshnessMs: Long = 30_000L,
    val sensorProbeDurationMs: Long = 4_000L,
    val sensorProbeCooldownMs: Long = 20_000L,
    val sensorProbeMaximumDurationPerHourMs: Long = 180_000L,
    val desiredAccuracy: String = "precised",
    // The host's preset. Medium asks the provider for `high`, so the two
    // differ; empty for a configuration persisted before the key was kept.
    val accuracy: String = "",
    val maximumAcceptedAccuracyMeters: Double = 20.0,
    // A configuration without the key predates turn capture and keeps
    // sampling without it; 0 is off.
    val turnCaptureDegrees: Float = 0f,
    // A configuration without the key predates motion policy 2 and keeps the
    // legacy state machine, so a route recording across an upgrade resumes
    // with the policy it started with.
    val motionPolicyVersion: Int = LEGACY_MOTION_POLICY_VERSION,
    // A configuration without the key predates sampling policy 2 and keeps
    // its provider request, so a route resumes with the sampling it started
    // with.
    val samplingPolicyVersion: Int = LEGACY_SAMPLING_POLICY_VERSION,
    val notificationChannelId: String = "active_location_tracking",
    val notificationChannelName: String = "Active location tracking",
    val notificationChannelDescription: String =
        "Shown while an active location track is being recorded.",
    val notificationTitle: String = "Location tracking active",
    val notificationText: String = "Recording location in the background",
    val notificationPauseLabel: String = "Pause",
    // Null when the host named none: the button then says what it does.
    val notificationStopLabel: String? = null,
    // Whether the notification's Stop ends a day of a Trip instead of the
    // route. Dart knows and says so with the settings.
    val notificationStopEndsDay: Boolean = false,
) {
    fun toJson(): String = JSONObject().apply {
        put(KEY_MOVING_INTERVAL, movingIntervalMs)
        put(KEY_MOVING_DISTANCE, movingDistanceFilterMeters.toDouble())
        put(KEY_STATIONARY_INTERVAL, stationaryIntervalMs)
        put(KEY_STATIONARY_DISTANCE, stationaryDistanceFilterMeters.toDouble())
        put(KEY_STATIONARY_TIMEOUT, stationaryTimeoutMs)
        put(KEY_STATIONARY_PROBE_DISTANCE, stationaryProbeDisplacementMeters.toDouble())
        put(KEY_STATIONARY_CONFIDENCE, stationaryConfidenceThreshold)
        put(KEY_MOVING_CONFIDENCE, movingConfidenceThreshold)
        put(KEY_MOVING_CONFIRMATION_COUNT, movingConfirmationCount)
        put(KEY_ACTIVITY_INTERVAL, activityRecognitionIntervalMs)
        put(KEY_CAPTURE_INTENT, captureIntent)
        put(KEY_ACTIVITY_FRESHNESS, activityFreshnessThresholdMs)
        put(KEY_STALE_ACTIVITY_FALLBACK, staleActivityFallback)
        put(KEY_MOTION_FUSION_MODE, motionFusionMode)
        put(KEY_UNKNOWN_MOTION_FALLBACK, unknownMotionFallback)
        put(KEY_MOTION_EVIDENCE_FRESHNESS, motionEvidenceFreshnessMs)
        put(KEY_SENSOR_PROBE_DURATION, sensorProbeDurationMs)
        put(KEY_SENSOR_PROBE_COOLDOWN, sensorProbeCooldownMs)
        put(KEY_SENSOR_PROBE_MAXIMUM_PER_HOUR, sensorProbeMaximumDurationPerHourMs)
        put(KEY_DESIRED_ACCURACY, desiredAccuracy)
        if (accuracy.isNotEmpty()) put(KEY_ACCURACY, accuracy)
        put(KEY_MAXIMUM_ACCEPTED_ACCURACY, maximumAcceptedAccuracyMeters)
        put(KEY_TURN_CAPTURE_DEGREES, turnCaptureDegrees.toDouble())
        put(KEY_MOTION_POLICY_VERSION, motionPolicyVersion)
        put(KEY_SAMPLING_POLICY_VERSION, samplingPolicyVersion)
        put(KEY_NOTIFICATION_CHANNEL_ID, notificationChannelId)
        put(KEY_NOTIFICATION_CHANNEL_NAME, notificationChannelName)
        put(KEY_NOTIFICATION_CHANNEL_DESCRIPTION, notificationChannelDescription)
        put(KEY_NOTIFICATION_TITLE, notificationTitle)
        put(KEY_NOTIFICATION_TEXT, notificationText)
        put(KEY_NOTIFICATION_PAUSE_LABEL, notificationPauseLabel)
        notificationStopLabel?.let { put(KEY_NOTIFICATION_STOP_LABEL, it) }
        put(KEY_NOTIFICATION_STOP_ENDS_DAY, notificationStopEndsDay)
    }.toString()

    /** Whether the moving profile records a fix at sharp turns. */
    val capturesTurns: Boolean
        get() = turnCaptureDegrees > 0f

    /** Whether motion policy 2 decides the moving/stationary profile. */
    val usesStationaryPolicyV2: Boolean
        get() = motionPolicyVersion >= 2 && captureIntent == "adaptive"

    /** Whether the phone's motion sensors are read, which the app has to ask for. */
    val usesMotionSensors: Boolean
        get() = motionFusionMode != "platformActivityOnly"

    /**
     * Whether sampling policy 2 applies: the moving profile of the High and
     * Precised presets samples an unfiltered 1 Hz stream, one fix per
     * interval or a turn. Medium and Low keep their distance filter.
     */
    val usesSamplingPolicyV2: Boolean
        get() = samplingPolicyVersion >= 2 && accuracy in UNFILTERED_PRESETS

    /**
     * Whether sampling policy 3 applies: policy 2 with stops that need less
     * energy ([StopSamplingPolicy]).
     */
    val usesSamplingPolicyV3: Boolean
        get() = samplingPolicyVersion >= StopSamplingPolicy.SAMPLING_POLICY_VERSION &&
            usesSamplingPolicyV2

    companion object {
        const val LEGACY_MOTION_POLICY_VERSION = 1

        /** Newest motion policy this build applies; newer values fall back to it. */
        const val CURRENT_MOTION_POLICY_VERSION = 2

        const val LEGACY_SAMPLING_POLICY_VERSION = 1

        /** Newest sampling policy this build applies; newer values fall back to it. */
        const val CURRENT_SAMPLING_POLICY_VERSION = 3

        private const val KEY_MOVING_INTERVAL = "movingIntervalMs"
        private const val KEY_MOVING_DISTANCE = "movingDistanceFilterMeters"
        private const val KEY_STATIONARY_INTERVAL = "stationaryIntervalMs"
        private const val KEY_STATIONARY_DISTANCE = "stationaryDistanceFilterMeters"
        private const val KEY_STATIONARY_TIMEOUT = "stationaryTimeoutMs"
        private const val KEY_STATIONARY_CONFIRMATION = "stationaryConfirmationMs"
        private const val KEY_STATIONARY_PROBE_DISTANCE = "stationaryProbeDisplacementMeters"
        private const val KEY_STATIONARY_CONFIDENCE = "stationaryConfidenceThreshold"
        private const val KEY_MOVING_CONFIDENCE = "movingConfidenceThreshold"
        private const val KEY_MOVING_CONFIRMATION_COUNT = "movingConfirmationCount"
        private const val KEY_ACTIVITY_INTERVAL = "activityRecognitionIntervalMs"
        private const val KEY_CAPTURE_INTENT = "captureIntent"
        private const val KEY_ACTIVITY_FRESHNESS = "activityFreshnessThresholdMs"
        private const val KEY_STALE_ACTIVITY_FALLBACK = "staleActivityFallback"
        private const val KEY_MOTION_FUSION_MODE = "motionFusionMode"
        private const val KEY_UNKNOWN_MOTION_FALLBACK = "unknownMotionFallback"
        private const val KEY_MOTION_EVIDENCE_FRESHNESS = "motionEvidenceFreshnessMs"
        private const val KEY_SENSOR_PROBE_DURATION = "sensorProbeDurationMs"
        private const val KEY_SENSOR_PROBE_COOLDOWN = "sensorProbeCooldownMs"
        private const val KEY_SENSOR_PROBE_MAXIMUM_PER_HOUR =
            "sensorProbeMaximumDurationPerHourMs"
        /** Presets sampling policy 2 changes; empty means an unknown one. */
        private val UNFILTERED_PRESETS = setOf("", "high", "precised")

        private const val KEY_ACCURACY = "accuracy"
        private const val KEY_DESIRED_ACCURACY = "desiredAccuracy"
        private const val KEY_MAXIMUM_ACCEPTED_ACCURACY = "maximumAcceptedAccuracyMeters"
        private const val KEY_TURN_CAPTURE_DEGREES = "turnCaptureDegrees"
        private const val KEY_MOTION_POLICY_VERSION = "motionPolicyVersion"
        private const val KEY_SAMPLING_POLICY_VERSION = "samplingPolicyVersion"
        private const val KEY_NOTIFICATION_CHANNEL_ID = "notificationChannelId"
        private const val KEY_NOTIFICATION_CHANNEL_NAME = "notificationChannelName"
        private const val KEY_NOTIFICATION_CHANNEL_DESCRIPTION = "notificationChannelDescription"
        private const val KEY_NOTIFICATION_TITLE = "notificationTitle"
        private const val KEY_NOTIFICATION_TEXT = "notificationText"
        private const val KEY_NOTIFICATION_PAUSE_LABEL = "notificationPauseLabel"
        private const val KEY_NOTIFICATION_STOP_LABEL = "notificationStopLabel"
        private const val KEY_NOTIFICATION_STOP_ENDS_DAY = "notificationStopEndsDay"

        fun fromMap(values: Map<*, *>?): TrackingConfiguration {
            if (values == null) return TrackingConfiguration()

            val defaults = TrackingConfiguration()
            return TrackingConfiguration(
                movingIntervalMs = values.long(KEY_MOVING_INTERVAL, defaults.movingIntervalMs)
                    .coerceAtLeast(1_000L),
                movingDistanceFilterMeters =
                    values.float(KEY_MOVING_DISTANCE, defaults.movingDistanceFilterMeters)
                        .coerceAtLeast(0f),
                stationaryIntervalMs =
                    values.long(KEY_STATIONARY_INTERVAL, defaults.stationaryIntervalMs)
                        .coerceAtLeast(5_000L),
                stationaryDistanceFilterMeters =
                    values.float(KEY_STATIONARY_DISTANCE, defaults.stationaryDistanceFilterMeters)
                        .coerceAtLeast(0f),
                stationaryTimeoutMs =
                    values.long(
                        KEY_STATIONARY_CONFIRMATION,
                        values.long(KEY_STATIONARY_TIMEOUT, defaults.stationaryTimeoutMs),
                    )
                        .coerceAtLeast(0L),
                stationaryProbeDisplacementMeters =
                    values.float(
                        KEY_STATIONARY_PROBE_DISTANCE,
                        defaults.stationaryProbeDisplacementMeters,
                    ).coerceAtLeast(0f),
                stationaryConfidenceThreshold =
                    values.int(KEY_STATIONARY_CONFIDENCE, defaults.stationaryConfidenceThreshold)
                        .coerceIn(0, 100),
                movingConfidenceThreshold =
                    values.int(KEY_MOVING_CONFIDENCE, defaults.movingConfidenceThreshold)
                        .coerceIn(0, 100),
                movingConfirmationCount =
                    values.int(KEY_MOVING_CONFIRMATION_COUNT, defaults.movingConfirmationCount)
                        .coerceAtLeast(1),
                activityRecognitionIntervalMs =
                    values.long(KEY_ACTIVITY_INTERVAL, defaults.activityRecognitionIntervalMs)
                        .coerceAtLeast(1_000L),
                captureIntent = values.string(KEY_CAPTURE_INTENT, defaults.captureIntent),
                activityFreshnessThresholdMs =
                    values.long(KEY_ACTIVITY_FRESHNESS, defaults.activityFreshnessThresholdMs)
                        .coerceAtLeast(1_000L),
                staleActivityFallback =
                    values.string(KEY_STALE_ACTIVITY_FALLBACK, defaults.staleActivityFallback),
                motionFusionMode =
                    values.string(KEY_MOTION_FUSION_MODE, defaults.motionFusionMode),
                unknownMotionFallback =
                    values.string(KEY_UNKNOWN_MOTION_FALLBACK, defaults.unknownMotionFallback),
                motionEvidenceFreshnessMs =
                    values.long(
                        KEY_MOTION_EVIDENCE_FRESHNESS,
                        defaults.motionEvidenceFreshnessMs,
                    ).coerceAtLeast(1_000L),
                sensorProbeDurationMs =
                    values.long(KEY_SENSOR_PROBE_DURATION, defaults.sensorProbeDurationMs)
                        .coerceIn(500L, 30_000L),
                sensorProbeCooldownMs =
                    values.long(KEY_SENSOR_PROBE_COOLDOWN, defaults.sensorProbeCooldownMs)
                        .coerceAtLeast(1_000L),
                sensorProbeMaximumDurationPerHourMs =
                    values.long(
                        KEY_SENSOR_PROBE_MAXIMUM_PER_HOUR,
                        defaults.sensorProbeMaximumDurationPerHourMs,
                    ).coerceIn(1_000L, 3_600_000L),
                desiredAccuracy = values.string(KEY_DESIRED_ACCURACY, defaults.desiredAccuracy),
                accuracy = values.string(KEY_ACCURACY, defaults.accuracy).lowercase(),
                maximumAcceptedAccuracyMeters = values.double(
                    KEY_MAXIMUM_ACCEPTED_ACCURACY,
                    defaults.maximumAcceptedAccuracyMeters,
                ).coerceAtLeast(1.0),
                turnCaptureDegrees = values.float(
                    KEY_TURN_CAPTURE_DEGREES,
                    defaults.turnCaptureDegrees,
                ).let { degrees -> if (degrees.isFinite()) degrees.coerceIn(0f, 180f) else 0f },
                motionPolicyVersion = values.int(
                    KEY_MOTION_POLICY_VERSION,
                    LEGACY_MOTION_POLICY_VERSION,
                ).let { version ->
                    if (version in LEGACY_MOTION_POLICY_VERSION..CURRENT_MOTION_POLICY_VERSION) {
                        version
                    } else {
                        CURRENT_MOTION_POLICY_VERSION
                    }
                },
                // Versions start at 1: an invalid value keeps today's sampling,
                // a newer one falls back to the newest this build applies.
                samplingPolicyVersion = values.int(
                    KEY_SAMPLING_POLICY_VERSION,
                    LEGACY_SAMPLING_POLICY_VERSION,
                ).coerceIn(LEGACY_SAMPLING_POLICY_VERSION, CURRENT_SAMPLING_POLICY_VERSION),
                notificationChannelId =
                    values.string(KEY_NOTIFICATION_CHANNEL_ID, defaults.notificationChannelId)
                        .ifBlank { defaults.notificationChannelId },
                notificationChannelName =
                    values.string(KEY_NOTIFICATION_CHANNEL_NAME, defaults.notificationChannelName)
                        .ifBlank { defaults.notificationChannelName },
                notificationChannelDescription = values.string(
                    KEY_NOTIFICATION_CHANNEL_DESCRIPTION,
                    defaults.notificationChannelDescription,
                ),
                notificationTitle =
                    values.string(KEY_NOTIFICATION_TITLE, defaults.notificationTitle)
                        .ifBlank { defaults.notificationTitle },
                notificationText =
                    values.string(KEY_NOTIFICATION_TEXT, defaults.notificationText)
                        .ifBlank { defaults.notificationText },
                notificationPauseLabel =
                    values.string(KEY_NOTIFICATION_PAUSE_LABEL, defaults.notificationPauseLabel)
                        .ifBlank { defaults.notificationPauseLabel },
                notificationStopLabel =
                    values.string(KEY_NOTIFICATION_STOP_LABEL, "").ifBlank { null },
                notificationStopEndsDay = values[KEY_NOTIFICATION_STOP_ENDS_DAY] == true,
            )
        }

        fun fromJson(value: String?): TrackingConfiguration {
            if (value.isNullOrBlank()) return TrackingConfiguration()
            return try {
                val json = JSONObject(value)
                fromMap(
                    buildMap<String, Any?> {
                        json.keys().forEach { key -> put(key, json.opt(key)) }
                    },
                )
            } catch (_: Exception) {
                TrackingConfiguration()
            }
        }

        private fun Map<*, *>.long(key: String, fallback: Long): Long =
            (this[key] as? Number)?.toLong() ?: fallback

        private fun Map<*, *>.float(key: String, fallback: Float): Float =
            (this[key] as? Number)?.toFloat() ?: fallback

        private fun Map<*, *>.double(key: String, fallback: Double): Double =
            (this[key] as? Number)?.toDouble() ?: fallback

        private fun Map<*, *>.int(key: String, fallback: Int): Int =
            (this[key] as? Number)?.toInt() ?: fallback

        private fun Map<*, *>.string(key: String, fallback: String): String =
            this[key]?.toString() ?: fallback
    }
}
