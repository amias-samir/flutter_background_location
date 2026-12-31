package com.samir.flutter_background_location

import android.content.Context
import android.content.SharedPreferences
import android.location.LocationManager
import android.os.Build
import android.os.PowerManager
import java.util.UUID
import org.json.JSONException
import org.json.JSONObject

internal class TrackingStateStore internal constructor(
    private val appContext: Context,
    private val preferences: SharedPreferences,
) {
    constructor(context: Context) : this(
        context.applicationContext,
        context.applicationContext.getSharedPreferences(PREFERENCES_NAME, Context.MODE_PRIVATE),
    )

    @Volatile
    private var latestProviderCallbackAt =
        preferences.getLong(KEY_LAST_PROVIDER_CALLBACK_AT, 0L).takeIf { it > 0L }
    private var persistedProviderCallbackAt = latestProviderCallbackAt

    val activeTrackId: String?
        get() = preferences.getString(KEY_TRACK_ID, null)?.takeIf { it.isNotBlank() }

    val trackingEnabled: Boolean
        get() = preferences.getBoolean(KEY_TRACKING_ENABLED, false)

    val isPaused: Boolean
        get() = preferences.getBoolean(KEY_PAUSED, false)

    val state: String
        get() = preferences.getString(KEY_STATE, STATE_IDLE) ?: STATE_IDLE

    val profile: String
        get() = preferences.getString(KEY_PROFILE, PROFILE_IDLE) ?: PROFILE_IDLE

    val serviceStartedAt: Long?
        get() = preferences.getLong(KEY_SERVICE_STARTED_AT, 0L).takeIf { it > 0L }

    val serviceHeartbeatAt: Long?
        get() = preferences.getLong(KEY_SERVICE_HEARTBEAT_AT, 0L).takeIf { it > 0L }

    val captureGenerationId: String?
        get() = preferences.getString(KEY_CAPTURE_GENERATION_ID, null)
            ?.takeIf { it.isNotBlank() }

    val nativeSessionStartedAt: Long?
        get() = preferences.getLong(KEY_NATIVE_SESSION_STARTED_AT, 0L).takeIf { it > 0L }

    val captureStartReason: String?
        get() = preferences.getString(KEY_CAPTURE_START_REASON, null)
            ?.takeIf { it.isNotBlank() }

    val lastProviderCallbackAt: Long?
        get() = latestProviderCallbackAt

    val lastProfileTransitionAt: Long?
        get() = preferences.getLong(KEY_LAST_PROFILE_TRANSITION_AT, 0L).takeIf { it > 0L }

    /** Coordinate-free reason for the last moving/stationary profile change. */
    val lastProfileTransitionReason: String?
        get() = preferences.getString(KEY_LAST_PROFILE_TRANSITION_REASON, null)
            ?.takeIf { it.isNotBlank() }

    val stationaryExitProbeRequestedAt: Long?
        get() = preferences.getLong(KEY_STATIONARY_EXIT_PROBE_REQUESTED_AT, 0L)
            .takeIf { it > 0L }

    val stationaryExitProbeCompletedAt: Long?
        get() = preferences.getLong(KEY_STATIONARY_EXIT_PROBE_COMPLETED_AT, 0L)
            .takeIf { it > 0L }

    val stationaryExitProbeOutcome: String?
        get() = preferences.getString(KEY_STATIONARY_EXIT_PROBE_OUTCOME, null)
            ?.takeIf { it.isNotBlank() }

    val stationaryExitFlushOutcome: String?
        get() = preferences.getString(KEY_STATIONARY_EXIT_FLUSH_OUTCOME, null)
            ?.takeIf { it.isNotBlank() }

    /** The [CaptureBlocker] that keeps the active route from recording, or null. */
    val captureBlocker: String?
        get() = preferences.getString(KEY_CAPTURE_BLOCKER, null)
            ?.takeIf { it.isNotBlank() }

    /** When the uninterrupted blockage began, also when its cause changed since. */
    val captureBlockedSince: Long?
        get() = preferences.getLong(KEY_CAPTURE_BLOCKED_SINCE, 0L).takeIf { it > 0L }

    /** The blocker the next journaled fix names; see [takeCaptureBlockedBy]. */
    private val captureBlockedBy: String?
        get() = preferences.getString(KEY_CAPTURE_BLOCKED_BY, null)
            ?.takeIf { it.isNotBlank() }

    /** The last sign of life of the process that records the active route. */
    val lastSeenAliveAt: Long?
        get() = listOfNotNull(serviceHeartbeatAt, lastProviderCallbackAt).maxOrNull()

    /**
     * Whether the user has to hear that the route ended by itself: it had been
     * recording. A start that fails at once tells the app that asked for it.
     */
    fun hadRecorded(now: Long = System.currentTimeMillis()): Boolean {
        val startedAt = nativeSessionStartedAt ?: return false
        return captureStartReason != CaptureSessionEvidence.REASON_NEW_TRACK ||
            lastProviderCallbackAt != null ||
            now - startedAt >= FAILED_START_MS
    }

    val configuration: TrackingConfiguration
        get() = TrackingConfiguration.fromJson(preferences.getString(KEY_CONFIGURATION, null))

    val activityRecognitionGeneration: Long?
        get() = preferences.getLong(KEY_ACTIVITY_RECOGNITION_GENERATION, 0L)
            .takeIf { it > 0L }

    /** Kept when the route ends, so that its readings can still be ended. */
    val newestActivityRecognitionGeneration: Long?
        get() = preferences.getLong(KEY_ACTIVITY_RECOGNITION_GENERATION_COUNTER, 0L)
            .takeIf { it > 0L }

    val sessionControlToken: String?
        get() = preferences.getString(KEY_SESSION_CONTROL_TOKEN, null)
            ?.takeIf { it.isNotBlank() }

    val commandRevision: Long
        get() = preferences.getLong(KEY_COMMAND_REVISION, 0L).coerceAtLeast(0L)

    val lastCommandId: String?
        get() = preferences.getString(KEY_LAST_COMMAND_ID, null)
            ?.takeIf { it.isNotBlank() }

    fun claimSessionControl(sessionControlToken: String) {
        require(sessionControlToken.isNotBlank()) { "Session-control token must not be empty." }
        val existing = this.sessionControlToken
        val editor = preferences.edit()
            .putString(KEY_SESSION_CONTROL_TOKEN, sessionControlToken)
        if (existing != sessionControlToken) {
            editor.putLong(KEY_COMMAND_REVISION, 0L)
                .remove(KEY_LAST_COMMAND_ID)
        }
        editor.commitOrThrow("claim native session control")
    }

    fun recordCommandResult(
        sessionControlToken: String,
        commandId: String,
        revision: Long,
    ) {
        require(revision > 0L) { "Command revision must be positive." }
        preferences.edit()
            .putString(KEY_SESSION_CONTROL_TOKEN, sessionControlToken)
            .putString(KEY_LAST_COMMAND_ID, commandId)
            .putLong(KEY_COMMAND_REVISION, revision)
            .commitOrThrow("record native command result")
    }

    fun begin(trackId: String, configuration: TrackingConfiguration) {
        val now = System.currentTimeMillis()
        // The app continues an interrupted route by starting it again; its next
        // fix still says what kept the phone from recording.
        val continues = activeTrackId == trackId
        preferences.edit()
            .clearActiveCaptureEvidence()
            .putString(KEY_TRACK_ID, trackId)
            .putString(KEY_CONFIGURATION, configuration.toJson())
            .putBoolean(KEY_TRACKING_ENABLED, true)
            .putBoolean(KEY_PAUSED, false)
            .putString(KEY_STATE, STATE_STARTING)
            .putString(KEY_PROFILE, PROFILE_MOVING)
            .putLong(KEY_SERVICE_STARTED_AT, now)
            .putLong(KEY_LAST_PROFILE_TRANSITION_AT, now)
            .putBoolean(KEY_HEARTBEAT_CAPTURE_ACTIVE, false)
            .clearCaptureBlock()
            .apply { if (!continues) forgetCaptureBlockedBy() }
            .remove(KEY_SERVICE_HEARTBEAT_AT)
            .remove(KEY_MESSAGE)
            .commitOrThrow("begin tracking")
        latestProviderCallbackAt = null
        persistedProviderCallbackAt = null
    }

    fun resume() {
        val now = System.currentTimeMillis()
        preferences.edit()
            .clearActiveCaptureEvidence()
            .putBoolean(KEY_TRACKING_ENABLED, true)
            .putBoolean(KEY_PAUSED, false)
            .putString(KEY_STATE, STATE_STARTING)
            .putString(KEY_PROFILE, PROFILE_MOVING)
            .putLong(KEY_SERVICE_STARTED_AT, now)
            .putLong(KEY_LAST_PROFILE_TRANSITION_AT, now)
            .putBoolean(KEY_HEARTBEAT_CAPTURE_ACTIVE, false)
            .clearCaptureBlock()
            .remove(KEY_SERVICE_HEARTBEAT_AT)
            .remove(KEY_MESSAGE)
            .commitOrThrow("resume tracking")
        latestProviderCallbackAt = null
        persistedProviderCallbackAt = null
    }

    fun markState(
        state: String,
        profile: String,
        message: String? = null,
        timestamp: Long = System.currentTimeMillis(),
        transitionReason: String? = null,
    ) {
        val profileChanged = this.profile != profile
        preferences.edit()
            .putString(KEY_STATE, state)
            .putString(KEY_PROFILE, profile)
            .apply {
                if (profileChanged) {
                    putLong(KEY_LAST_PROFILE_TRANSITION_AT, timestamp)
                    if (transitionReason == null) {
                        remove(KEY_LAST_PROFILE_TRANSITION_REASON)
                    } else {
                        putString(KEY_LAST_PROFILE_TRANSITION_REASON, transitionReason)
                    }
                }
            }
            .apply {
                if (message == null) remove(KEY_MESSAGE) else putString(KEY_MESSAGE, message)
            }
            .persistWhenPossible()
    }

    /** Commits a new capture boundary before the first native request is installed. */
    fun beginCaptureGeneration(
        startReason: String,
        timestamp: Long = System.currentTimeMillis(),
        generationId: String = UUID.randomUUID().toString(),
    ): CaptureSessionEvidence {
        val evidence = CaptureSessionEvidence.create(
            startReason = startReason,
            startedAt = timestamp,
            generationId = generationId,
        )
        preferences.edit()
            .endUnflushedStepCheckpoint(evidence.generationId)
            .putString(KEY_CAPTURE_GENERATION_ID, evidence.generationId)
            .putLong(KEY_NATIVE_SESSION_STARTED_AT, evidence.startedAt)
            .putString(KEY_CAPTURE_START_REASON, evidence.startReason)
            .putLong(KEY_LAST_PROFILE_TRANSITION_AT, evidence.startedAt)
            .remove(KEY_LAST_PROFILE_TRANSITION_REASON)
            .remove(KEY_LAST_PROVIDER_CALLBACK_AT)
            .remove(KEY_STATIONARY_EXIT_PROBE_REQUESTED_AT)
            .remove(KEY_STATIONARY_EXIT_PROBE_COMPLETED_AT)
            .remove(KEY_STATIONARY_EXIT_PROBE_OUTCOME)
            .remove(KEY_STATIONARY_EXIT_FLUSH_OUTCOME)
            .remove(KEY_LAST_LOCATION_REQUEST_FAILURE_AT)
            .remove(KEY_LAST_LOCATION_REQUEST_FAILURE)
            .commitOrThrow("begin native capture generation")
        latestProviderCallbackAt = null
        persistedProviderCallbackAt = null
        return evidence
    }

    /** Records coordinate-free provider health without forcing a disk write for every fix. */
    @Synchronized
    fun markProviderCallback(timestamp: Long = System.currentTimeMillis()) {
        if (timestamp <= 0L) return
        val latest = latestProviderCallbackAt
        if (latest != null && timestamp < latest) return
        latestProviderCallbackAt = timestamp
        val lastPersisted = persistedProviderCallbackAt
        if (lastPersisted != null && timestamp >= lastPersisted &&
            timestamp - lastPersisted < PROVIDER_CALLBACK_PERSIST_INTERVAL_MS
        ) {
            return
        }
        preferences.edit()
            .putLong(KEY_LAST_PROVIDER_CALLBACK_AT, timestamp)
            .apply()
        persistedProviderCallbackAt = timestamp
    }

    /**
     * The running generation's steps, saved every heartbeat so a process
     * death leaves them behind. Asynchronous, like the heartbeat.
     */
    fun checkpointSteps(snapshot: StepSnapshot, trackId: String? = activeTrackId) {
        preferences.edit()
            .putString(KEY_STEP_CHECKPOINT, StepRecordCodec.encode(StepRecord(trackId, snapshot)))
            .apply()
    }

    /**
     * An ended generation's final steps, durable before capture stops.
     * [trackId] is the route it recorded.
     */
    fun finalizeSteps(snapshot: StepSnapshot, trackId: String? = activeTrackId) {
        preferences.edit()
            .putString(KEY_STEP_FINAL, StepRecordCodec.encode(StepRecord(trackId, snapshot)))
            .remove(KEY_STEP_CHECKPOINT)
            .commitOrThrow("persist final steps")
    }

    /**
     * `{trackId, captureGenerationId, stepCount, stepCoverage}` of the newest
     * ended generation: its final flush, or the checkpoint its process left
     * behind (`ended_unflushed`). Kept until a newer generation ends, so it
     * names the route it belongs to: another one can be active by then.
     */
    fun stepFinal(
        serviceAlive: Boolean = LocationTrackingService.isServiceAliveNow,
    ): Map<String, Any?>? {
        // Without a service, the generation behind the checkpoint has ended.
        val record = unflushedSteps()?.takeUnless { serviceAlive }
            ?: StepRecordCodec.decode(preferences.getString(KEY_STEP_FINAL, null))
        return record?.let(StepRecordCodec::toStatusMap)
    }

    /** The newest checkpoint, as the final of a generation whose process died. */
    private fun unflushedSteps(): StepRecord? =
        StepRecordCodec.decode(preferences.getString(KEY_STEP_CHECKPOINT, null))?.let {
            val coverage = it.snapshot.coverage.copy(state = StepCoverage.STATE_ENDED_UNFLUSHED)
            it.copy(snapshot = it.snapshot.copy(coverage = coverage))
        }

    /**
     * Capture ends with no live step count: a checkpoint left behind belongs
     * to a generation whose process died, and becomes its final now.
     */
    fun endUnflushedSteps() {
        if (!preferences.contains(KEY_STEP_CHECKPOINT)) return
        preferences.edit()
            .endUnflushedStepCheckpoint(newGenerationId = null)
            .commitOrThrow("end unflushed steps")
    }

    /** Forgets the steps of a route whose native data is erased. */
    fun clearSteps(trackId: String) {
        val editor = preferences.edit()
        var found = false
        for (key in listOf(KEY_STEP_FINAL, KEY_STEP_CHECKPOINT)) {
            if (StepRecordCodec.decode(preferences.getString(key, null))?.trackId == trackId) {
                editor.remove(key)
                found = true
            }
        }
        if (found) editor.commitOrThrow("clear steps")
    }

    fun markLocationRequestFailure(
        message: String,
        timestamp: Long = System.currentTimeMillis(),
    ) {
        preferences.edit()
            .putLong(KEY_LAST_LOCATION_REQUEST_FAILURE_AT, timestamp)
            .putString(KEY_LAST_LOCATION_REQUEST_FAILURE, message)
            .persistWhenPossible()
    }

    fun markStationaryExitProbeRequested(timestamp: Long = System.currentTimeMillis()) {
        preferences.edit()
            .putLong(KEY_STATIONARY_EXIT_PROBE_REQUESTED_AT, timestamp)
            .remove(KEY_STATIONARY_EXIT_PROBE_COMPLETED_AT)
            .putString(KEY_STATIONARY_EXIT_PROBE_OUTCOME, PROBE_OUTCOME_PENDING)
            .remove(KEY_STATIONARY_EXIT_FLUSH_OUTCOME)
            .persistWhenPossible()
    }

    fun markStationaryExitFlushOutcome(outcome: String) {
        require(outcome.isNotBlank())
        preferences.edit()
            .putString(KEY_STATIONARY_EXIT_FLUSH_OUTCOME, outcome)
            .persistWhenPossible()
    }

    fun markStationaryExitProbeCompleted(
        outcome: String,
        timestamp: Long = System.currentTimeMillis(),
    ) {
        require(outcome.isNotBlank())
        preferences.edit()
            .putLong(KEY_STATIONARY_EXIT_PROBE_COMPLETED_AT, timestamp)
            .putString(KEY_STATIONARY_EXIT_PROBE_OUTCOME, outcome)
            .persistWhenPossible()
    }

    fun updateConfiguration(configuration: TrackingConfiguration) {
        preferences.edit()
            .putString(KEY_CONFIGURATION, configuration.toJson())
            .commitOrThrow("update tracking configuration")
    }

    fun pause() {
        preferences.edit()
            .putBoolean(KEY_TRACKING_ENABLED, false)
            .putBoolean(KEY_PAUSED, true)
            .putString(KEY_STATE, STATE_PAUSED)
            .putString(KEY_PROFILE, PROFILE_PAUSED)
            .putBoolean(KEY_HEARTBEAT_CAPTURE_ACTIVE, false)
            .remove(KEY_SERVICE_HEARTBEAT_AT)
            .remove(KEY_ACTIVITY_RECOGNITION_GENERATION)
            .clearCaptureBlock()
            .remove(KEY_MESSAGE)
            .commitOrThrow("pause tracking")
    }

    fun stop(reason: String?) {
        preferences.edit()
            .clearActiveCaptureEvidence()
            .putBoolean(KEY_TRACKING_ENABLED, false)
            .putBoolean(KEY_PAUSED, false)
            .putString(KEY_STATE, STATE_IDLE)
            .putString(KEY_PROFILE, PROFILE_IDLE)
            .putString(KEY_MESSAGE, reason)
            .remove(KEY_TRACK_ID)
            .remove(KEY_CONFIGURATION)
            .remove(KEY_SERVICE_STARTED_AT)
            .putBoolean(KEY_HEARTBEAT_CAPTURE_ACTIVE, false)
            .remove(KEY_SERVICE_HEARTBEAT_AT)
            .remove(KEY_ACTIVITY_RECOGNITION_GENERATION)
            .clearCaptureBlock()
            .forgetCaptureBlockedBy()
            .commitOrThrow("stop tracking")
        latestProviderCallbackAt = null
        persistedProviderCallbackAt = null
    }

    fun fail(message: String) {
        preferences.edit()
            .putBoolean(KEY_TRACKING_ENABLED, false)
            .putBoolean(KEY_PAUSED, false)
            .putString(KEY_STATE, STATE_FAILED)
            .putString(KEY_PROFILE, PROFILE_IDLE)
            .putString(KEY_MESSAGE, message)
            .putBoolean(KEY_HEARTBEAT_CAPTURE_ACTIVE, false)
            .remove(KEY_SERVICE_HEARTBEAT_AT)
            .remove(KEY_ACTIVITY_RECOGNITION_GENERATION)
            .clearCaptureBlock()
            .commitOrThrow("fail tracking")
    }

    fun interrupt(message: String) {
        preferences.edit()
            .putBoolean(KEY_TRACKING_ENABLED, true)
            .putBoolean(KEY_PAUSED, false)
            .putString(KEY_STATE, STATE_INTERRUPTED)
            .putString(KEY_PROFILE, PROFILE_PAUSED)
            .putString(KEY_MESSAGE, message)
            .putBoolean(KEY_HEARTBEAT_CAPTURE_ACTIVE, false)
            .remove(KEY_SERVICE_HEARTBEAT_AT)
            .remove(KEY_ACTIVITY_RECOGNITION_GENERATION)
            .clearCaptureBlock()
            .commitOrThrow("interrupt tracking")
    }

    /**
     * Names why the active route cannot record. Kept on disk, so the first fix
     * after it can say so even when the process was killed meanwhile
     * ([takeCaptureBlockedBy]).
     */
    @Synchronized
    fun beginCaptureBlock(code: String, timestamp: Long = System.currentTimeMillis()) {
        val editor = preferences.edit()
            .putString(KEY_CAPTURE_BLOCKER, code)
            // One blockage, also when its cause changes on the way.
            .putLong(KEY_CAPTURE_BLOCKED_SINCE, captureBlockedSince ?: timestamp)
        val blockedBy = captureBlockedBy
        if (blockedBy == null) {
            editor.putString(KEY_CAPTURE_BLOCKED_BY, code)
                .putLong(KEY_CAPTURE_BLOCKED_FROM, timestamp)
        } else if (CaptureBlocker.waits(code) || !CaptureBlocker.waits(blockedBy)) {
            // Missing access explains a silence better than Battery Saver does.
            editor.putString(KEY_CAPTURE_BLOCKED_BY, code)
        }
        editor.persistWhenPossible()
    }

    /** Nothing keeps the route from recording any more. */
    @Synchronized
    fun endCaptureBlock() {
        if (captureBlocker == null) return
        preferences.edit().clearCaptureBlock().persistWhenPossible()
    }

    /**
     * The blocker in effect at some time since the previous journaled fix, for
     * a fix captured at [capturedAt] that is being journaled now. A fix from
     * before the blockage, delivered late, leaves it to the first one after.
     * While the blocker lasts, every fix names it: under Battery Saver single
     * ones still arrive.
     */
    @Synchronized
    fun takeCaptureBlockedBy(capturedAt: Long): String? {
        val code = captureBlockedBy ?: return null
        if (capturedAt < preferences.getLong(KEY_CAPTURE_BLOCKED_FROM, 0L)) return null
        if (captureBlocker == null) {
            preferences.edit().forgetCaptureBlockedBy().persistWhenPossible()
        }
        return code
    }

    /** The fix that named [code] was not journaled; the next one names it. */
    @Synchronized
    fun returnCaptureBlockedBy(code: String) {
        if (captureBlockedBy != null) return
        preferences.edit().putString(KEY_CAPTURE_BLOCKED_BY, code).persistWhenPossible()
    }

    fun nextActivityRecognitionGeneration(): Long {
        val generation = (preferences.getLong(KEY_ACTIVITY_RECOGNITION_GENERATION_COUNTER, 0L) + 1L)
            .takeIf { it > 0L }
            ?: 1L
        preferences.edit()
            .putLong(KEY_ACTIVITY_RECOGNITION_GENERATION_COUNTER, generation)
            .putLong(KEY_ACTIVITY_RECOGNITION_GENERATION, generation)
            .persistWhenPossible()
        return generation
    }

    fun clearActivityRecognitionGeneration() {
        preferences.edit()
            .remove(KEY_ACTIVITY_RECOGNITION_GENERATION)
            .persistWhenPossible()
    }

    fun acceptsActivityRecognitionEvent(trackId: String?, generation: Long): Boolean {
        if (trackId.isNullOrBlank() || generation <= 0L) return false
        return trackingEnabled &&
            !isPaused &&
            TrackingServiceLifecycle.goesOnByItself(state) &&
            activeTrackId == trackId &&
            activityRecognitionGeneration == generation
    }

    /**
     * Persists the service producer's most recent proof of life. The in-process
     * flags remain the authoritative live signal; this timestamp makes a hard
     * OEM/process kill observable after a later process launch.
     */
    fun markServiceHeartbeat(captureActive: Boolean, timestamp: Long = System.currentTimeMillis()) {
        preferences.edit()
            .putLong(KEY_SERVICE_HEARTBEAT_AT, timestamp)
            .putBoolean(KEY_HEARTBEAT_CAPTURE_ACTIVE, captureActive)
            .apply()
    }

    /**
     * Records that the device began shutting down during capture, so the gap
     * before the next boot can be explained. Synchronous: shutdown leaves no
     * time for an asynchronous write.
     */
    fun markShutdownObserved(timestamp: Long = System.currentTimeMillis()) {
        preferences.edit().putLong(KEY_LAST_SHUTDOWN_OBSERVED_AT, timestamp).commit()
    }

    fun markServiceStopped() {
        preferences.edit()
            .putBoolean(KEY_HEARTBEAT_CAPTURE_ACTIVE, false)
            .remove(KEY_SERVICE_HEARTBEAT_AT)
            .persistWhenPossible()
    }

    /**
     * Notification actions can arrive while Dart is detached. Keep the action
     * independently of the active-track fields so stop() cannot erase the
     * track identity before Dart has reconciled its durable track record.
     */
    fun recordPendingUserAction(
        trackId: String,
        action: String,
        reason: String,
        timestamp: Long = System.currentTimeMillis(),
    ): Map<String, Any?> {
        val current = pendingUserAction()
        if (current?.get("trackId") == trackId && current["action"] == action) {
            return current
        }

        val actionId = UUID.randomUUID().toString()
        // commit() is intentional: the service may stop immediately after a
        // notification command, so this handoff must be on disk first.
        preferences.edit()
            .putString(KEY_PENDING_ACTION_ID, actionId)
            .putString(KEY_PENDING_ACTION_TRACK_ID, trackId)
            .putString(KEY_PENDING_ACTION, action)
            .putString(KEY_PENDING_ACTION_REASON, reason)
            .putLong(KEY_PENDING_ACTION_TIMESTAMP, timestamp)
            .commitOrThrow("record pending notification action")
        return pendingUserAction() ?: linkedMapOf(
            "actionId" to actionId,
            "trackId" to trackId,
            "action" to action,
            "reason" to reason,
            "timestamp" to timestamp,
        )
    }

    fun pendingUserAction(): Map<String, Any?>? {
        val actionId = preferences.getString(KEY_PENDING_ACTION_ID, null)
            ?.takeIf { it.isNotBlank() }
            ?: return null
        val trackId = preferences.getString(KEY_PENDING_ACTION_TRACK_ID, null)
            ?.takeIf { it.isNotBlank() }
            ?: return null
        val action = preferences.getString(KEY_PENDING_ACTION, null)
            ?.takeIf { it.isNotBlank() }
            ?: return null
        return linkedMapOf(
            "actionId" to actionId,
            "trackId" to trackId,
            "action" to action,
            "reason" to preferences.getString(KEY_PENDING_ACTION_REASON, null),
            "timestamp" to preferences.getLong(KEY_PENDING_ACTION_TIMESTAMP, 0L)
                .takeIf { it > 0L },
        )
    }

    fun acknowledgePendingUserAction(actionId: String): Boolean {
        val pending = pendingUserAction() ?: return false
        if (pending["actionId"] != actionId) return false
        return preferences.edit()
            .remove(KEY_PENDING_ACTION_ID)
            .remove(KEY_PENDING_ACTION_TRACK_ID)
            .remove(KEY_PENDING_ACTION)
            .remove(KEY_PENDING_ACTION_REASON)
            .remove(KEY_PENDING_ACTION_TIMESTAMP)
            .commit()
    }

    /**
     * Whether the route records, waits for access, or was started moments ago,
     * so callers can pause or stop it at once. False once the producer never
     * came or was killed.
     */
    fun isActuallyTracking(now: Long = System.currentTimeMillis()): Boolean =
        nativeStatus(now).isTracking

    internal fun nativeStatus(now: Long = System.currentTimeMillis()): NativeStatus {
        val serviceAlive = LocationTrackingService.isServiceAliveNow
        return NativeStatus.of(
            captureAlive = serviceAlive && LocationTrackingService.isCaptureAliveNow,
            waitingForAccess = CaptureBlocker.waits(captureBlocker),
            serviceAlive = serviceAlive,
            trackingEnabled = trackingEnabled,
            isPaused = isPaused,
            hasTrackId = activeTrackId != null,
            state = state,
            startFresh = serviceStartedAt?.let {
                now >= it && now - it <= SERVICE_START_GRACE_MS
            } == true,
        )
    }

    fun statusMap(): Map<String, Any?> {
        val now = System.currentTimeMillis()
        val locationServicesEnabled = isLocationServiceEnabled(appContext)
        val trackingRequested = trackingEnabled && !isPaused && activeTrackId != null
        val serviceAlive = LocationTrackingService.isServiceAliveNow
        val captureAlive = serviceAlive && LocationTrackingService.isCaptureAliveNow
        val status = nativeStatus(now)
        // Without a service nothing records, whatever the phone allows.
        val blocker = captureBlocker.takeIf { serviceAlive && trackingRequested }
        val heartbeatAt = serviceHeartbeatAt
        val heartbeatFresh = heartbeatAt != null &&
            now >= heartbeatAt &&
            now - heartbeatAt <= SERVICE_HEARTBEAT_STALE_AFTER_MS
        val heartbeatCaptureActive =
            preferences.getBoolean(KEY_HEARTBEAT_CAPTURE_ACTIVE, false)
        val motionState = when (profile) {
            PROFILE_STATIONARY -> "stationary"
            PROFILE_MOVING -> "moving"
            else -> "unknown"
        }
        return linkedMapOf(
            "platform" to "android",
            "lifecycle" to status.lifecycle,
            "nativeLifecycle" to status.lifecycle,
            "state" to state,
            "actualState" to status.actualState,
            "isTracking" to status.isTracking,
            "trackingRequested" to trackingRequested,
            "serviceAlive" to serviceAlive,
            "captureAlive" to captureAlive,
            "captureBlocker" to blocker,
            "captureBlockedSince" to blocker?.let { captureBlockedSince },
            "captureGenerationId" to captureGenerationId,
            "stepCount" to LocationTrackingService.stepCount(captureGenerationId),
            "stepCoverage" to LocationTrackingService.stepCoverage(captureGenerationId),
            "stepFinal" to stepFinal(serviceAlive),
            "nativeSessionStartedAt" to nativeSessionStartedAt,
            "captureStartReason" to captureStartReason,
            "serviceHeartbeatAt" to heartbeatAt,
            "lastShutdownObservedAt" to preferences.getLong(KEY_LAST_SHUTDOWN_OBSERVED_AT, 0L)
                .takeIf { it > 0L },
            "heartbeatFresh" to heartbeatFresh,
            "heartbeatCaptureActive" to heartbeatCaptureActive,
            "lastProviderCallbackAt" to lastProviderCallbackAt,
            "lastProfileTransitionAt" to lastProfileTransitionAt,
            "profileTransitionReason" to lastProfileTransitionReason,
            "stationaryExitProbeRequestedAt" to stationaryExitProbeRequestedAt,
            "stationaryExitProbeCompletedAt" to stationaryExitProbeCompletedAt,
            "stationaryExitProbeOutcome" to stationaryExitProbeOutcome,
            "stationaryExitFlushOutcome" to stationaryExitFlushOutcome,
            "lastLocationRequestFailureAt" to preferences.getLong(
                KEY_LAST_LOCATION_REQUEST_FAILURE_AT,
                0L,
            ).takeIf { it > 0L },
            "lastLocationRequestFailure" to preferences.getString(
                KEY_LAST_LOCATION_REQUEST_FAILURE,
                null,
            ),
            "isPaused" to isPaused,
            "trackId" to activeTrackId,
            "lastLocation" to TrackingEventBus.lastLocation,
            "lastActivity" to TrackingEventBus.lastActivity,
            "trackingProfile" to profile,
            "samplingProfile" to profile,
            "batteryMode" to profile,
            "motionState" to motionState,
            "motionEvidence" to TrackingEventBus.lastMotionEvidence,
            "lastPointAt" to TrackingEventBus.lastLocation?.get("timestamp"),
            "serviceStartedAt" to serviceStartedAt,
            "pendingUserAction" to pendingUserAction().takeIf {
                TrackingServiceLifecycle.userActionIsDone(state, status.isTracking)
            },
            "commandRevision" to commandRevision,
            "message" to preferences.getString(KEY_MESSAGE, null),
            "mockDetectionAvailable" to MOCK_DETECTION_AVAILABLE,
            "locationServicesEnabled" to locationServicesEnabled,
            "locationServiceEnabled" to locationServicesEnabled,
            "batteryOptimizationIgnored" to isBatteryOptimizationIgnored(appContext),
            "timestamp" to now,
        )
    }

    fun emitCurrentStatus() {
        TrackingEventBus.emitStatus(statusMap())
    }

    /**
     * For evidence and profile state that capture does not depend on. The
     * value is current in memory at once and reaches disk when it can, so a
     * full disk never throws into a capture callback.
     */
    private fun SharedPreferences.Editor.persistWhenPossible() = apply()

    /** For lifecycle state that a restart acts on. */
    private fun SharedPreferences.Editor.commitOrThrow(operation: String) {
        if (!commit()) {
            throw IllegalStateException("Could not durably persist $operation.")
        }
    }

    /**
     * A checkpoint of another generation was never finalized: its process
     * died. Its last heartbeat becomes that generation's final.
     */
    private fun SharedPreferences.Editor.endUnflushedStepCheckpoint(
        newGenerationId: String?,
    ): SharedPreferences.Editor {
        if (!preferences.contains(KEY_STEP_CHECKPOINT)) return this
        val ended = unflushedSteps() ?: return remove(KEY_STEP_CHECKPOINT)
        if (ended.snapshot.generationId == newGenerationId) return this
        // It names its own route: another one may be starting right now.
        return putString(KEY_STEP_FINAL, StepRecordCodec.encode(ended))
            .remove(KEY_STEP_CHECKPOINT)
    }

    /** The next journaled fix still names the blocker ([takeCaptureBlockedBy]). */
    private fun SharedPreferences.Editor.clearCaptureBlock(): SharedPreferences.Editor =
        remove(KEY_CAPTURE_BLOCKER).remove(KEY_CAPTURE_BLOCKED_SINCE)

    private fun SharedPreferences.Editor.forgetCaptureBlockedBy(): SharedPreferences.Editor =
        remove(KEY_CAPTURE_BLOCKED_BY).remove(KEY_CAPTURE_BLOCKED_FROM)

    private fun SharedPreferences.Editor.clearActiveCaptureEvidence(): SharedPreferences.Editor =
        remove(KEY_CAPTURE_GENERATION_ID)
            .remove(KEY_NATIVE_SESSION_STARTED_AT)
            .remove(KEY_CAPTURE_START_REASON)
            .remove(KEY_LAST_PROVIDER_CALLBACK_AT)
            .remove(KEY_LAST_PROFILE_TRANSITION_AT)
            .remove(KEY_LAST_PROFILE_TRANSITION_REASON)
            .remove(KEY_STATIONARY_EXIT_PROBE_REQUESTED_AT)
            .remove(KEY_STATIONARY_EXIT_PROBE_COMPLETED_AT)
            .remove(KEY_STATIONARY_EXIT_PROBE_OUTCOME)
            .remove(KEY_STATIONARY_EXIT_FLUSH_OUTCOME)
            .remove(KEY_LAST_LOCATION_REQUEST_FAILURE_AT)
            .remove(KEY_LAST_LOCATION_REQUEST_FAILURE)

    companion object {
        const val STATE_IDLE = "idle"
        const val STATE_STARTING = "starting"
        const val STATE_TRACKING = "tracking"
        const val STATE_STATIONARY = "stationary"
        const val STATE_PAUSED = "paused"
        const val STATE_STOPPING = "stopping"
        const val STATE_FAILED = "failed"
        const val STATE_INTERRUPTED = "interrupted"

        const val PROFILE_IDLE = "idle"
        const val PROFILE_MOVING = "moving"
        const val PROFILE_STATIONARY = "stationary"
        const val PROFILE_PAUSED = "paused"

        // Location.isFromMockProvider is available from API 18; this plugin's
        // minSdk is 21. The signal is useful evidence, not proof of authenticity.
        const val MOCK_DETECTION_AVAILABLE = true

        private const val PREFERENCES_NAME = "flutter_background_location_state"
        private const val KEY_TRACK_ID = "active_track_id"
        private const val KEY_TRACKING_ENABLED = "tracking_enabled"
        private const val KEY_PAUSED = "tracking_paused"
        private const val KEY_STATE = "tracking_state"
        private const val KEY_PROFILE = "tracking_profile"
        private const val KEY_CONFIGURATION = "tracking_configuration"
        private const val KEY_SERVICE_STARTED_AT = "service_started_at"
        private const val KEY_SERVICE_HEARTBEAT_AT = "service_heartbeat_at"
        private const val KEY_LAST_SHUTDOWN_OBSERVED_AT = "last_shutdown_observed_at"
        private const val KEY_HEARTBEAT_CAPTURE_ACTIVE = "heartbeat_capture_active"
        private const val KEY_CAPTURE_GENERATION_ID = "capture_generation_id"
        private const val KEY_NATIVE_SESSION_STARTED_AT = "native_session_started_at"
        private const val KEY_CAPTURE_START_REASON = "capture_start_reason"
        private const val KEY_LAST_PROVIDER_CALLBACK_AT = "last_provider_callback_at"
        private const val KEY_LAST_PROFILE_TRANSITION_AT = "last_profile_transition_at"
        private const val KEY_LAST_PROFILE_TRANSITION_REASON = "last_profile_transition_reason"
        private const val KEY_STATIONARY_EXIT_PROBE_REQUESTED_AT =
            "stationary_exit_probe_requested_at"
        private const val KEY_STATIONARY_EXIT_PROBE_COMPLETED_AT =
            "stationary_exit_probe_completed_at"
        private const val KEY_STATIONARY_EXIT_PROBE_OUTCOME =
            "stationary_exit_probe_outcome"
        private const val KEY_STATIONARY_EXIT_FLUSH_OUTCOME =
            "stationary_exit_flush_outcome"
        private const val KEY_LAST_LOCATION_REQUEST_FAILURE_AT =
            "last_location_request_failure_at"
        private const val KEY_LAST_LOCATION_REQUEST_FAILURE =
            "last_location_request_failure"
        private const val KEY_MESSAGE = "status_message"
        private const val KEY_ACTIVITY_RECOGNITION_GENERATION =
            "activity_recognition_generation"
        private const val KEY_ACTIVITY_RECOGNITION_GENERATION_COUNTER =
            "activity_recognition_generation_counter"
        private const val KEY_PENDING_ACTION_ID = "pending_user_action_id"
        private const val KEY_PENDING_ACTION_TRACK_ID = "pending_user_action_track_id"
        private const val KEY_PENDING_ACTION = "pending_user_action"
        private const val KEY_PENDING_ACTION_REASON = "pending_user_action_reason"
        private const val KEY_PENDING_ACTION_TIMESTAMP = "pending_user_action_timestamp"
        private const val KEY_SESSION_CONTROL_TOKEN = "session_control_token"
        private const val KEY_COMMAND_REVISION = "command_revision"
        private const val KEY_LAST_COMMAND_ID = "last_command_id"
        private const val KEY_CAPTURE_BLOCKER = "capture_blocker"
        private const val KEY_CAPTURE_BLOCKED_SINCE = "capture_blocked_since"
        private const val KEY_CAPTURE_BLOCKED_BY = "capture_blocked_by"
        private const val KEY_CAPTURE_BLOCKED_FROM = "capture_blocked_from"
        private const val KEY_STEP_CHECKPOINT = "step_checkpoint"
        private const val KEY_STEP_FINAL = "step_final"
        private const val SERVICE_START_GRACE_MS = 90_000L
        private const val SERVICE_HEARTBEAT_STALE_AFTER_MS = 180_000L
        private const val PROVIDER_CALLBACK_PERSIST_INTERVAL_MS = 15_000L

        /** A capture that ended this soon, without a location, never recorded. */
        private const val FAILED_START_MS = 30_000L
        private const val PROBE_OUTCOME_PENDING = "pending"

        fun isLocationServiceEnabled(context: Context): Boolean {
            val manager = context.getSystemService(Context.LOCATION_SERVICE) as LocationManager
            return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                manager.isLocationEnabled
            } else {
                @Suppress("DEPRECATION")
                manager.isProviderEnabled(LocationManager.GPS_PROVIDER) ||
                    manager.isProviderEnabled(LocationManager.NETWORK_PROVIDER)
            }
        }

        fun isBatteryOptimizationIgnored(context: Context): Boolean {
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return true
            val manager = context.getSystemService(Context.POWER_SERVICE) as PowerManager
            return manager.isIgnoringBatteryOptimizations(context.packageName)
        }
    }
}

/** A generation's steps and the route it recorded; null in records of older builds. */
internal data class StepRecord(val trackId: String?, val snapshot: StepSnapshot)

/** JSON for the persisted step checkpoint and final; no Android types. */
internal object StepRecordCodec {
    fun encode(record: StepRecord): String = JSONObject().apply {
        val snapshot = record.snapshot
        put("trackId", record.trackId ?: JSONObject.NULL)
        put("captureGenerationId", snapshot.generationId)
        put("stepCount", snapshot.steps ?: JSONObject.NULL)
        put(
            "stepCoverage",
            JSONObject().apply {
                val coverage = snapshot.coverage
                put("state", coverage.state)
                put("countedThrough", coverage.countedThrough ?: JSONObject.NULL)
                put("lastRiseAt", coverage.lastRiseAt ?: JSONObject.NULL)
                put("uncountedMs", coverage.uncountedMs)
                put("sensor", coverage.sensor ?: JSONObject.NULL)
                put("reregistrations", coverage.reregistrations)
            },
        )
    }.toString()

    fun decode(text: String?): StepRecord? {
        if (text.isNullOrBlank()) return null
        return try {
            val json = JSONObject(text)
            val generationId = json.stringOrNull("captureGenerationId")
                ?.takeIf { it.isNotBlank() }
                ?: return null
            val coverage = json.optJSONObject("stepCoverage")
            StepRecord(
                trackId = json.stringOrNull("trackId")?.takeIf { it.isNotBlank() },
                snapshot = StepSnapshot(
                    generationId = generationId,
                    steps = json.longOrNull("stepCount"),
                    coverage = StepCoverage(
                        state = coverage?.stringOrNull("state") ?: StepCoverage.STATE_UNAVAILABLE,
                        countedThrough = coverage?.longOrNull("countedThrough"),
                        lastRiseAt = coverage?.longOrNull("lastRiseAt"),
                        uncountedMs = coverage?.longOrNull("uncountedMs") ?: 0L,
                        sensor = coverage?.stringOrNull("sensor"),
                        reregistrations = coverage?.longOrNull("reregistrations")?.toInt() ?: 0,
                    ),
                ),
            )
        } catch (_: JSONException) {
            null
        }
    }

    /** The `stepFinal` status map. */
    fun toStatusMap(record: StepRecord): Map<String, Any?> = linkedMapOf(
        "trackId" to record.trackId,
        "captureGenerationId" to record.snapshot.generationId,
        "stepCount" to record.snapshot.steps,
        "stepCoverage" to record.snapshot.coverage.toMap(),
    )

    private fun JSONObject.longOrNull(key: String): Long? =
        if (isNull(key)) null else (opt(key) as? Number)?.toLong()

    private fun JSONObject.stringOrNull(key: String): String? =
        if (isNull(key)) null else opt(key) as? String
}
