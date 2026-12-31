package com.samir.flutter_background_location

import android.Manifest
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.app.usage.UsageStatsManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.location.Location
import android.location.LocationManager
import android.net.Uri
import android.os.BatteryManager
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import android.provider.Settings
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat
import com.google.android.gms.common.GoogleApiAvailabilityLight
import com.google.android.gms.common.api.ApiException
import com.google.android.gms.location.ActivityRecognition
import com.google.android.gms.location.ActivityRecognitionClient
import com.google.android.gms.location.ActivityTransition
import com.google.android.gms.location.ActivityTransitionRequest
import com.google.android.gms.location.DetectedActivity
import com.google.android.gms.location.FusedLocationProviderClient
import com.google.android.gms.location.Granularity
import com.google.android.gms.location.LocationCallback
import com.google.android.gms.location.LocationRequest
import com.google.android.gms.location.LocationResult
import com.google.android.gms.location.LocationServices
import com.google.android.gms.location.Priority
import org.json.JSONObject
import java.util.UUID
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger

class LocationTrackingService : Service() {
    private lateinit var fusedLocationClient: FusedLocationProviderClient
    private lateinit var activityRecognitionClient: ActivityRecognitionClient
    private lateinit var stateStore: TrackingStateStore
    private lateinit var workerThread: HandlerThread
    private lateinit var motionSensorFusion: MotionSensorFusion
    private lateinit var stepCounter: StepCounter
    private lateinit var access: CaptureAccess
    private lateinit var meter: CaptureMeter
    private lateinit var processor: CaptureProcessor

    private val mainHandler = Handler(Looper.getMainLooper())
    private lateinit var workerHandler: Handler
    // Written on the main thread, read per fix on the provider thread.
    @Volatile private var configuration = TrackingConfiguration()
    @Volatile
    private var captureStarted = false

    // The route is active but the phone withholds location. It records again by
    // itself; see waitForAccess.
    private var waitingForAccess = false

    // What the running capture records. The persisted route and generation
    // change as soon as the plugin accepts the next command, while this
    // capture still runs.
    @Volatile
    private var recording: Recording? = null

    // When the process before this one was last seen recording.
    private var lastSeenBefore: Long? = null

    // Whether the recording notification is the service's to update; posted
    // after its end, it would stay.
    private var showsNotification = false
    private var currentProfile = TrackingStateStore.PROFILE_IDLE
    private var requestGeneration = 0
    private var providerRetryAttempt = 0

    /**
     * Chooses the stream fixes to record while the moving profile captures
     * turns. Replaced on the main thread, read by the provider callback.
     */
    @Volatile
    private var turnSampler: TurnCaptureSampler? = null

    /**
     * Sampling policy 2 feeds the stationary policy every provider fix as it
     * arrives, not only the recorded ones after journaling.
     */
    @Volatile
    private var stationaryPolicyFedPerProviderFix = false
    private var lastPolicyFixNanos = 0L

    // What the provider is to be asked for and what it was last asked for, null
    // before the first request. How old a fix may be when it is delivered
    // follows from it.
    private var requestedPlan: LocationRequestPlan? = null
    private var activePlan: LocationRequestPlan? = null
    @Volatile
    private var allowedFixAgeMs = 0L

    // The last run of the heartbeat, when the step counter is due to be looked
    // at, and how long the phone had slept at the last delivery. A sleeping
    // phone runs no timers; see catchUp.
    private var lastUpkeepMs = 0L
    private var stepCounterDueMs: Long? = null
    private var stopAwaitedMs = Long.MIN_VALUE / 2
    @Volatile
    private var sleptAtDeliveryMs = 0L

    // From a command until the capture it asks for runs, and the fresh fix
    // after a stop.
    private var commandWork: CaptureProcessor.Token? = null
    private var probeWork: CaptureProcessor.Token? = null
    private var retryWork: CaptureProcessor.Token? = null

    // Activity readings and profile switches journaled with the next fix.
    private val decisionInputs = DecisionInputJournal()

    // A stop waiting for the route's last readings; see stopAfterFinalReadings.
    private var pendingStop: PendingStop? = null
    private var pendingStopToken = 0
    private var stepFinalPersistedFor: String? = null
    private var currentActivityPendingIntent: PendingIntent? = null
    private var currentActivityTransitionPendingIntent: PendingIntent? = null
    private val monotonicDomainId = "android_process_${UUID.randomUUID()}"
    @Volatile private var latestActivity: Map<String, Any?>? = null
    // Newest handled reading per source; periodic samples and transitions
    // have separate clocks, so neither may discard the other as "older".
    private val latestActivityTimestamps = HashMap<String, Long>()
    private var lastLocation: Location? = null
    private var lastLocationObservedAt: Long? = null
    private var stationaryReferenceLocation: Location? = null
    private val stationaryDisplacementWindow = StationaryDisplacementWindow()
    private var stillSince: Long? = null
    private var movingEvidence = 0
    // Motion policy 2 and, for new routes, sampling policy 3; null when motion
    // policy 1 applies.
    private var stationaryPolicy: StopSamplingPolicy? = null

    // Whether the current stop is sampled without satellites.
    private var lowPowerStop = false
    private var lastNotificationUpdateAt = 0L
    private var journalPrepareInProgress = false
    private var journalPrepareGeneration = 0
    private var nextCaptureStartReason = CaptureSessionEvidence.REASON_PROCESS_RECOVERY
    private val recentFixDeduplicator = RecentFixDeduplicator()
    private val stationaryExitProbeCoordinator = StationaryExitProbeCoordinator()
    private var stationaryExitProbe: LocationCallback? = null

    // The request for the last fix of a route paused or ended at a stop.
    private var finalFix: LocationCallback? = null
    private var stationaryExitProbeTimeout: Runnable? = null
    private var stationaryExitFlushWait: Runnable? = null
    private var batteryLow = false
    private var lastFixStatusEmittedAt = Long.MIN_VALUE / 2
    private var receiversRegistered = false
    private val readingReceiver = ActivityRecognitionReceiver()
    private val systemReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) = awake(ProcessorWork.READING) {
            when (intent.action) {
                Intent.ACTION_SHUTDOWN, ACTION_QUICKBOOT_POWEROFF -> onDeviceShutdown(goAsync())
                Intent.ACTION_BATTERY_LOW -> onBatteryLowChanged(true)
                Intent.ACTION_BATTERY_OKAY -> onBatteryLowChanged(false)
                PowerManager.ACTION_POWER_SAVE_MODE_CHANGED -> {
                    reviewAccess()
                    // It speaks of Battery Saver while the screen is on, too.
                    updateNotification(force = true)
                }
                // Location or the screen went on or off.
                else -> reviewAccess()
            }
        }
    }

    // Newest provider fix journaled in the current capture generation.
    private var deliveryHighWaterGeneration: String? = null
    private var deliveryHighWaterNanos = Long.MIN_VALUE

    private val providerSilence = ProviderSilenceWatch()

    // Replaced on the main thread, asked on the provider's.
    @Volatile
    private var batchCheck = BatchCheck()

    private val heldBackFixes = HeldBackFixes()
    private var mayHoldBackFixes = true

    private val stationaryTransition = Runnable {
        tryEnterStationaryProfile()
    }

    // Every minute while the processor is awake; catchUp and the watchdog's
    // check run it when it is overdue.
    // Whether RecordingAlert says that this route waits.
    private var alertedWaiting = false

    // When the route began to wait, on the clock that goes on while the phone sleeps.
    private var waitingSinceMs = 0L

    private val heartbeat = Runnable {
        if (captureStarted || waitingForAccess) awake(ProcessorWork.UPKEEP) { keepUp() }
    }

    // Soon after an update of the app; ProviderRetryPolicy says why.
    private val repeatedRequests = Runnable {
        requestActivityUpdates()
        requestLocationUpdates(currentProfile)
    }

    // The extra step-counter check after a stationary exit.
    private val stepCounterEvaluation = Runnable { evaluateStepCounter() }

    // Broadcasts tell of most changes at once; this notices the rest, such as
    // a permission given in settings.
    private val accessReview = object : Runnable {
        override fun run() = awake(ProcessorWork.UPKEEP) {
            reviewAccess()
            // Activity permission granted while capturing starts the count.
            startStepCounter()
            scheduleAccessReview()
        }
    }

    private val locationCallback = object : LocationCallback() {
        override fun onLocationResult(result: LocationResult) {
            if (!captureStarted) return
            // Ends once the journal has every fix and the app was told of them.
            val work = processor.begin(ProcessorWork.DELIVERY)
            val open = AtomicInteger(1)
            val recorded = AtomicBoolean(false)
            val finishOne = {
                if (open.decrementAndGet() == 0) {
                    processor.end(work, if (recorded.get()) CaptureProcessor.HAND_OVER_MS else 0L)
                }
            }
            providerSilence.reset(SystemClock.elapsedRealtime())
            val sampler = turnSampler
            // A delivery proves the provider alive even when no fix of it is
            // recorded.
            if (sampler != null) stateStore.markProviderCallback(System.currentTimeMillis())
            val feedsPolicy = stationaryPolicyFedPerProviderFix
            // Batched and flushed deliveries are not guaranteed to be in
            // capture order; journal them oldest first.
            val fixes = result.locations.filter { it.hasPlace() }
            measureDelivery(fixes)
            val capturedMs = fixes.map { it.elapsedRealtimeNanos / 1_000_000L }
            heldBackFixes.onDelivery(capturedMs)
            val losesPositions = batchCheck.onDelivery(
                capturedMs,
                isBatch = activePlan?.isBatched == true,
            )
            if (losesPositions) {
                meter.batchesGivenUp(System.currentTimeMillis())
                mainHandler.post { awake(ProcessorWork.READING) { reviewRequest() } }
            }
            fixes.sortedBy { it.elapsedRealtimeNanos }.forEach { location ->
                noteStepWatchdogFix(location)
                if (sampler == null || sampler.accept(location.toTurnFix())) {
                    recorded.set(true)
                    open.incrementAndGet()
                    handleLocation(location, onDurablyHandled = finishOne)
                }
                // After the fix's event is built: a switch this fix causes is
                // journaled with the next one.
                if (feedsPolicy) {
                    val delivered = Location(location)
                    mainHandler.post { feedStationaryPolicyOnDelivery(delivered) }
                }
            }
            mainHandler.post {
                catchUp()
                finishOne()
            }
        }
    }

    override fun onCreate() {
        super.onCreate()
        DiagnosticsMode.load(this)
        access = CaptureAccess(this)
        val measured = getSharedPreferences(CaptureMeter.PREFERENCES_NAME, MODE_PRIVATE)
        meter = CaptureMeter(measured)
        processor = CaptureProcessor(
            lock = CaptureWakeLock(this),
            preferences = measured,
            clock = SystemClock::elapsedRealtime,
            wallClock = System::currentTimeMillis,
            onUncovered = { meter.uncoveredWork(System.currentTimeMillis()) },
        )
        AppVisibility.watch(this)
        workerThread = HandlerThread("fbl-location-service").apply { start() }
        workerHandler = Handler(workerThread.looper)
        motionSensorFusion = MotionSensorFusion(this, workerHandler) { evidence ->
            mainHandler.post {
                if (!captureStarted) return@post
                TrackingEventBus.emitMotionEvidence(evidence)
                // Motion evidence for the step-counter watchdog, ahead of any
                // profile switch it causes. Steps never decide motion.
                when (evidence["reason"]) {
                    MotionSensorFusion.REASON_FRESH_STEP -> stepCounter.onFusionStep()
                    MotionSensorFusion.REASON_SIGNIFICANT_MOTION -> stepCounter.onSignificantMotion()
                }
                val policy = stationaryPolicy
                if (policy != null && evidence["state"] == "moving") {
                    applyStationaryPolicy(policy.onMovingEvidence(policyNowMs()))
                } else if (evidence["state"] == "moving") {
                    stillSince = null
                    stationaryDisplacementWindow.reset()
                    mainHandler.removeCallbacks(stationaryTransition)
                    switchProfile(TrackingStateStore.PROFILE_MOVING, PROFILE_REASON_LEGACY_POLICY)
                } else if (evidence["state"] == "stationary") {
                    tryEnterStationaryProfile()
                }
                stateStore.emitCurrentStatus()
            }
        }
        stepCounter = StepCounter(
            this,
            workerHandler,
            mainHandler,
            ::stepCounterEnvironment,
            onSteps = { generation, steps ->
                val work = processor.begin(ProcessorWork.READING)
                mainHandler.post {
                    onSteps(generation, steps)
                    catchUp()
                    processor.end(work)
                }
            },
        )
        fusedLocationClient = LocationServices.getFusedLocationProviderClient(this)
        activityRecognitionClient = ActivityRecognition.getClient(this)
        isServiceAliveNow = true
        isCaptureAliveNow = false
        liveService = this
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        // A sticky restart has no intent. Like a boot restore it runs in the
        // background, where Android may refuse a location foreground service.
        val action = intent?.action
        val before = commandWork
        commandWork = processor.begin(
            if (action == ACTION_PAUSE || action == ACTION_STOP) {
                ProcessorWork.STOP
            } else {
                ProcessorWork.START
            },
        )
        processor.end(before)
        try {
            // Read first, so that the notification has the route's own channel
            // and texts. A failure is reported once Android has its promotion.
            val stored = runCatching { ensureStateStore() }
            if (action == ACTION_PAUSE || action == ACTION_STOP) {
                // Android refuses the promotion once location access is
                // revoked; the route must still end.
                runCatching { ensureForeground() }
            } else {
                ensureForeground()
            }
            stored.getOrThrow()
            when (action) {
                ACTION_START -> startNewTrack(intent)
                ACTION_RESUME -> resumeTrack(intent)
                ACTION_PAUSE -> pauseTrack(intent)
                ACTION_STOP -> stopTrack(intent)
                ACTION_UPDATE_CONFIG -> updateConfiguration(intent)
                ACTION_ACTIVITY_UPDATE -> receiveActivity(intent, startId)
                else -> restoreTrack()
            }
        } catch (error: SecurityException) {
            handleFailedCommand(
                action,
                DiagnosticsMode.detail("Tracking permission is unavailable.", error),
            )
        } catch (error: IllegalStateException) {
            handleFailedCommand(
                action,
                DiagnosticsMode.detail("Unable to start background tracking.", error),
            )
        } catch (error: RuntimeException) {
            // Anything else would crash the process and, under START_STICKY,
            // loop.
            handleFailedCommand(
                action,
                DiagnosticsMode.detail("Unexpected background tracking failure.", error),
            )
        }

        // A capture that is being prepared goes on after this.
        if (!journalPrepareInProgress && pendingStop == null) endCommandWork()
        return if (shouldRemainStarted()) {
            START_STICKY
        } else {
            // Pause, completion, invalid commands, and failed starts must not
            // leave Android with permission to recreate an idle service.
            START_NOT_STICKY
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onTaskRemoved(rootIntent: Intent?) {
        if (!shouldRemainStarted()) closeService()
        // Active capture deliberately survives removal from Recents.
        // START_STICKY and persisted logical state let Android recreate it
        // where the OS/OEM permits.
        super.onTaskRemoved(rootIntent)
    }

    /** Whether the service records the route, waits for access or prepares to record. */
    private fun hasLiveRoute(): Boolean =
        captureStarted || waitingForAccess || journalPrepareInProgress

    private fun shouldRemainStarted(): Boolean =
        ::stateStore.isInitialized &&
            // A pause or stop waiting for the last readings must not be undone
            // by a restart.
            !isEnding(STOP_KIND_FAILURE) &&
            TrackingServiceLifecycle.shouldRemainStarted(
                captureStarted = hasLiveRoute(),
                trackingEnabled = stateStore.trackingEnabled,
                isPaused = stateStore.isPaused,
                hasTrackId = stateStore.activeTrackId != null,
            )

    override fun onDestroy() {
        val pending = pendingStop
        if (pending != null && pending.kind != STOP_KIND_WAIT) {
            // A stop still waiting for the last readings ends now with the
            // steps counted so far.
            pendingStop = null
            persistUnflushedStepFinal()
            pending.stop()
        } else if (captureStarted || waitingForAccess) {
            // Nobody ended the route: it stays active, for Android or the
            // 15-minute check to start again. No status says that it stopped,
            // because the app would then end it.
            persistUnflushedStepFinal()
            RecordingAlert.stopped(this, recordedUntil())
        }
        pendingStop = null
        pendingStopToken += 1
        mainHandler.removeCallbacks(stationaryTransition)
        mainHandler.removeCallbacks(heartbeat)
        mainHandler.removeCallbacks(accessReview)
        mainHandler.removeCallbacks(repeatedRequests)
        mainHandler.removeCallbacks(stepCounterEvaluation)
        requestGeneration += 1
        journalPrepareGeneration += 1
        journalPrepareInProgress = false
        captureStarted = false
        waitingForAccess = false
        recording = null
        isCaptureAliveNow = false
        isServiceAliveNow = false
        if (liveService === this) liveService = null
        stationaryDisplacementWindow.reset()
        runCatching { fusedLocationClient.removeLocationUpdates(locationCallback) }
        removeCurrentActivityUpdates(clearGeneration = false)
        motionSensorFusion.stop()
        stepCounter.stop()
        unregisterReceivers()
        processor.close()
        TrackingEventBus.clearMotionEvidence()
        runCatching { removeForegroundNotification() }
        if (::stateStore.isInitialized) {
            stateStore.markServiceStopped()
        }
        workerThread.quitSafely()
        super.onDestroy()
    }

    private fun ensureStateStore() {
        if (::stateStore.isInitialized) return
        val store = TrackingStateStore(this)
        configuration = store.configuration
        lastSeenBefore = store.lastSeenAliveAt
        store.markServiceHeartbeat(captureActive = false)
        stateStore = store
    }

    /**
     * [action] failed, or Android refused the service. A route that records or
     * waits goes on ([TrackingServiceLifecycle.failedCommand]).
     */
    private fun handleFailedCommand(action: String?, message: String) {
        // Without the store nothing says what the route is to become.
        if (!::stateStore.isInitialized) {
            closeService()
            return
        }
        val outcome = TrackingServiceLifecycle.failedCommand(
            endsRoute = action == ACTION_PAUSE || action == ACTION_STOP,
            firstStart = action == ACTION_START,
            live = hasLiveRoute(),
            routeActive = stateStore.trackingEnabled && !stateStore.isPaused &&
                stateStore.activeTrackId != null,
        )
        when (outcome) {
            TrackingServiceLifecycle.FailedCommand.GO_ON -> stateStore.emitCurrentStatus()
            TrackingServiceLifecycle.FailedCommand.FAIL -> failCapture(message)
            TrackingServiceLifecycle.FailedCommand.INTERRUPT ->
                interruptCapture(missingAccessMessage() ?: message)
            TrackingServiceLifecycle.FailedCommand.CLOSE -> closeService()
        }
    }

    /** The message of a route Android did not restart, when missing access explains it. */
    private fun missingAccessMessage(): String? = when (access.blocker()) {
        CaptureBlocker.LOCATION_SERVICES_DISABLED -> "tracking_interrupted_location_services_disabled"
        CaptureBlocker.FOREGROUND_LOCATION_REQUIRED -> "tracking_interrupted_location_permission_revoked"
        else -> null
    }

    /** A command without a usable route. It never ends one that records or waits. */
    private fun rejectCommand(message: String) {
        if (hasLiveRoute()) stateStore.emitCurrentStatus() else failCapture(message)
    }

    /** Ends a service that has no route. */
    private fun closeService() {
        runCatching { removeForegroundNotification() }
        stopSelf()
    }

    private fun startNewTrack(intent: Intent) {
        val trackId = intent.getStringExtra(EXTRA_TRACK_ID)?.trim().orEmpty()
        if (trackId.isEmpty()) {
            rejectCommand("A non-empty trackId is required.")
            return
        }

        stopCapture()
        configuration = TrackingConfiguration.fromJson(intent.getStringExtra(EXTRA_CONFIGURATION))
        createNotificationChannel()
        stateStore.begin(trackId, configuration)
        nextCaptureStartReason = CaptureSessionEvidence.REASON_NEW_TRACK
        stateStore.emitCurrentStatus()
        startCapture()
    }

    private fun resumeTrack(intent: Intent) {
        val requestedTrackId = intent.getStringExtra(EXTRA_TRACK_ID)?.trim()
        val persistedTrackId = stateStore.activeTrackId
        val trackId = requestedTrackId?.takeIf { it.isNotEmpty() } ?: persistedTrackId
        if (trackId == null) {
            rejectCommand("There is no paused track to resume.")
            return
        }
        if (persistedTrackId != null && requestedTrackId != null && persistedTrackId != requestedTrackId) {
            rejectCommand("The requested track does not match the paused track.")
            return
        }

        stopCapture()
        configuration = intent.getStringExtra(EXTRA_CONFIGURATION)
            ?.let(TrackingConfiguration::fromJson)
            ?: stateStore.configuration
        createNotificationChannel()
        if (persistedTrackId == null) {
            stateStore.begin(trackId, configuration)
            nextCaptureStartReason = CaptureSessionEvidence.REASON_NEW_TRACK
        } else {
            stateStore.resume()
            nextCaptureStartReason = CaptureSessionEvidence.REASON_RESUME
        }
        stateStore.emitCurrentStatus()
        startCapture()
    }

    private fun restoreTrack() {
        if (hasLiveRoute()) return
        if (!stateStore.trackingEnabled || stateStore.isPaused || stateStore.activeTrackId == null ||
            !TrackingServiceLifecycle.goesOnByItself(stateStore.state)
        ) {
            closeService()
            return
        }

        configuration = stateStore.configuration
        stateStore.markState(
            TrackingStateStore.STATE_STARTING,
            TrackingStateStore.PROFILE_MOVING,
            "Tracking service restored by Android.",
        )
        nextCaptureStartReason = CaptureSessionEvidence.REASON_PROCESS_RECOVERY
        stateStore.emitCurrentStatus()
        startCapture()
    }

    private fun pauseTrack(intent: Intent) {
        // A pause or stop already waiting for the last readings covers this one.
        if (isEnding(STOP_KIND_PAUSE)) return
        recordNotificationActionIfNeeded(intent, action = "pause", fallbackReason = "notification_paused")
        stateStore.markState(TrackingStateStore.STATE_STOPPING, currentProfile)
        stateStore.emitCurrentStatus()
        val fromNotification =
            intent.getStringExtra(EXTRA_COMMAND_SOURCE) == COMMAND_SOURCE_NOTIFICATION
        stopAfterFinalReadings(STOP_KIND_PAUSE) {
            stopCapture()
            endService { stateStore.pause() }
            RecordingAlert.clearWaiting(this)
            // The notification with the button is gone now.
            if (fromNotification) RecordingAlert.paused(this)
        }
    }

    private fun stopTrack(intent: Intent) {
        // A stop already waiting for the last readings covers this one; a
        // waiting pause becomes this stop.
        if (isEnding(STOP_KIND_STOP)) return
        val reason = intent.getStringExtra(EXTRA_STOP_REASON) ?: "user_stopped"
        recordNotificationActionIfNeeded(intent, action = "stop", fallbackReason = reason)
        stateStore.markState(TrackingStateStore.STATE_STOPPING, currentProfile)
        stateStore.emitCurrentStatus()
        stopAfterFinalReadings(STOP_KIND_STOP) {
            stopCapture()
            endService { stateStore.stop(reason) }
            RecordingAlert.clear(this)
        }
    }

    /**
     * Runs [stop] once the route has its last readings, while capture runs on:
     * the fixes the provider still holds back, then the step counter's final
     * reading. Both have time limits that end before the app gives up waiting.
     * A capture that failed only waits for the steps.
     *
     * A later request of a higher [kind] (stop over pause over failure over
     * waiting for access) replaces the waiting one; a start or resume cancels
     * it through [stopCapture].
     */
    private fun stopAfterFinalReadings(kind: Int, stop: () -> Unit) {
        val pending = pendingStop
        if (pending != null) {
            if (kind > pending.kind) pendingStop = PendingStop(kind, stop)
            return
        }
        if (!captureStarted) {
            // A generation whose process died left its checkpoint behind.
            runCatching { stateStore.endUnflushedSteps() }
            stop()
            return
        }
        val token = ++pendingStopToken
        pendingStop = PendingStop(kind, stop)
        // The end of the capture ends the work of everything else.
        val before = commandWork
        commandWork = processor.begin(ProcessorWork.STOP)
        processor.end(before)
        if (kind == STOP_KIND_FAILURE) {
            stopAfterFinalSteps(token)
        } else {
            // One limit for both waits: the app gives up on a stop after 5 s.
            val untilMs = SystemClock.elapsedRealtime() + HELD_BACK_FIXES_WAIT_MS
            deliverHeldBackFixes(HELD_BACK_FIXES_WAIT_MS) {
                awaitFinalFix(kind, token, untilMs) { stopAfterFinalSteps(token) }
            }
        }
    }

    /**
     * Before a pause or stop at a stop ends the capture, asks for one fix and
     * journals it like any other ([FinalFix]), after the fixes the provider
     * held back, which are older. Runs [then] on the main thread once the
     * journal has it, or at [untilMs].
     */
    private fun awaitFinalFix(kind: Int, token: Int, untilMs: Long, then: () -> Unit) {
        val now = SystemClock.elapsedRealtime()
        val leftMs = untilMs - now
        val calledFor = (kind == STOP_KIND_PAUSE || kind == STOP_KIND_STOP) &&
            token == pendingStopToken && captureStarted && access.hasForegroundLocation &&
            FinalFix.isCalledFor(
                atStop = currentProfile == TrackingStateStore.PROFILE_STATIONARY,
                newestAgeMs = heldBackFixes.newestAgeMs(now),
                leftMs = leftMs,
            )
        if (!calledFor) {
            then()
            return
        }
        val finish = object : Runnable {
            private var finished = false

            override fun run() {
                if (finished) return
                finished = true
                mainHandler.removeCallbacks(this)
                removeFinalFix()
                then()
            }
        }
        mainHandler.postDelayed(finish, leftMs)
        val answer = object : LocationCallback() {
            override fun onLocationResult(result: LocationResult) {
                // One that was already on its way when the wait ended.
                if (finalFix !== this) return
                removeFinalFix()
                val location = result.lastLocation
                if (location == null || !location.hasPlace() || !captureStarted ||
                    token != pendingStopToken
                ) {
                    finish.run()
                    return
                }
                awake(ProcessorWork.READING) {
                    handleLocation(location, CAPTURE_ORIGIN_FINAL_FIX) { finish.run() }
                }
            }
        }
        finalFix = answer
        val request = LocationRequest.Builder(
            Priority.PRIORITY_HIGH_ACCURACY,
            TurnCaptureSampler.PROVIDER_INTERVAL_MS,
        )
            .setMaxUpdates(1)
            .setMaxUpdateAgeMillis(0)
            .setGranularity(Granularity.GRANULARITY_FINE)
            .setDurationMillis(leftMs)
            .build()
        try {
            fusedLocationClient.requestLocationUpdates(request, answer, Looper.getMainLooper())
                .addOnFailureListener { finish.run() }
        } catch (_: SecurityException) {
            finish.run()
        }
    }

    private fun removeFinalFix() {
        finalFix?.let { runCatching { fusedLocationClient.removeLocationUpdates(it) } }
        finalFix = null
    }

    /** Whether a stop of [kind], or a higher one, waits for the last readings. */
    private fun isEnding(kind: Int): Boolean = pendingStop?.let { it.kind >= kind } == true

    private fun stopAfterFinalSteps(token: Int) {
        if (token != pendingStopToken) return
        stepCounter.finalize { snapshot ->
            if (token != pendingStopToken) return@finalize
            val waiting = pendingStop ?: return@finalize
            pendingStop = null
            persistStepFinal(snapshot)
            if (snapshot == null) runCatching { stateStore.endUnflushedSteps() }
            waiting.stop()
            endCommandWork(CaptureProcessor.HAND_OVER_MS)
        }
    }

    /**
     * Has the provider deliver the fixes it holds back, then runs [then] on the
     * main thread once the journal has them, or after [limitMs].
     */
    private fun deliverHeldBackFixes(limitMs: Long, then: () -> Unit) {
        val finish = object : Runnable {
            var finished = false
                private set

            override fun run() {
                if (finished) return
                finished = true
                mainHandler.removeCallbacks(this)
                then()
            }
        }
        mainHandler.postDelayed(finish, limitMs)
        val awaitJournal = {
            // Delivered fixes are already queued on the worker looper; the
            // journal fence follows the writes they enqueue.
            workerHandler.post {
                val fenced = PendingLocationCoordinator.execute(
                    applicationContext,
                    onFailure = { mainHandler.post(finish) },
                ) { mainHandler.post(finish) }
                if (!fenced) mainHandler.post(finish)
            }
            Unit
        }
        if (!heldBackFixes.mayBeHeldBack(activePlan)) {
            awaitJournal()
            return
        }
        runCatching {
            fusedLocationClient.flushLocations().addOnCompleteListener {
                // After the limit the service may be gone, and its threads.
                if (!finish.finished) {
                    awaitDelivery(SystemClock.elapsedRealtime() + DELIVERY_WAIT_MS, awaitJournal)
                }
            }
        }.onFailure { awaitJournal() }
    }

    /** Runs [then] once the flushed fixes are here, at [untilMs] at the latest. */
    private fun awaitDelivery(untilMs: Long, then: () -> Unit) {
        val plan = activePlan
        val now = SystemClock.elapsedRealtime()
        if (plan == null || now >= untilMs || !heldBackFixes.mayBeOnTheirWay(plan, now)) {
            then()
        } else {
            mainHandler.postDelayed({ awaitDelivery(untilMs, then) }, DELIVERY_LOOK_MS)
        }
    }

    private fun persistStepFinal(snapshot: StepSnapshot?) {
        snapshot ?: return
        val trackId = recording?.trackId ?: stateStore.activeTrackId
        runCatching { stateStore.finalizeSteps(snapshot, trackId) }
        stepFinalPersistedFor = snapshot.generationId
    }

    /** A generation ending without its final flush keeps the steps counted so far. */
    private fun persistUnflushedStepFinal() {
        val generationId = recording?.session?.generationId ?: return
        if (stepFinalPersistedFor == generationId) return
        persistStepFinal(stepCounter.snapshot(generationId))
    }

    private fun receiveActivity(intent: Intent, startId: Int) {
        if (!stateStore.trackingEnabled || stateStore.isPaused) {
            stopCapture()
            closeService()
            return
        }

        val trackId = intent.getStringExtra(EXTRA_TRACK_ID)
        val generation = intent.getLongExtra(EXTRA_ACTIVITY_GENERATION, 0L)
        if (!stateStore.acceptsActivityRecognitionEvent(trackId, generation)) {
            // A reading for a capture that ended must not leave the service
            // running for nothing; a start may already follow.
            if (!hasLiveRoute()) {
                removeForegroundNotification()
                stopSelf(startId)
            }
            return
        }

        configuration = stateStore.configuration
        if (!captureStarted) startCapture()

        val activityType = intent.getIntExtra(EXTRA_ACTIVITY_TYPE, -1)
        val confidence = intent.getIntExtra(EXTRA_ACTIVITY_CONFIDENCE, 0)
        val timestamp = intent.getLongExtra(EXTRA_ACTIVITY_TIMESTAMP, System.currentTimeMillis())
        handleActivity(
            activityType,
            confidence,
            timestamp,
            intent.getStringExtra(EXTRA_ACTIVITY_PROBABILITIES),
            intent.getStringExtra(EXTRA_ACTIVITY_SOURCE)
                ?: "android_activity_recognition",
            intent.getLongExtra(EXTRA_ACTIVITY_EPISODE_STARTED_AT, -1L).takeIf { it > 0L },
        )
    }

    /**
     * Handles an activity result in process while capture runs. Results reach
     * the receiver on the main thread every few seconds; restarting the
     * service for each one rebuilt the notification and re-read the
     * configuration. Returns false when capture is not running, so the caller
     * falls back to starting the service.
     */
    internal fun deliverActivityInProcess(
        trackId: String?,
        generation: Long,
        activityType: Int,
        confidence: Int,
        timestamp: Long,
        probabilitiesJson: String?,
        source: String,
        episodeStartedAt: Long?,
    ): Boolean {
        if (!captureStarted) return false
        if (!stateStore.trackingEnabled || stateStore.isPaused) return false
        if (!stateStore.acceptsActivityRecognitionEvent(trackId, generation)) return true
        awake(ProcessorWork.READING) {
            handleActivity(activityType, confidence, timestamp, probabilitiesJson, source, episodeStartedAt)
            catchUp()
        }
        return true
    }

    private fun updateConfiguration(intent: Intent) {
        val trackId = intent.getStringExtra(EXTRA_TRACK_ID)
        if (trackId == null || trackId != stateStore.activeTrackId) {
            rejectCommand("The configuration update did not match the active track.")
            return
        }
        configuration = TrackingConfiguration.fromJson(intent.getStringExtra(EXTRA_CONFIGURATION))
        stateStore.updateConfiguration(configuration)
        createNotificationChannel()
        if (!captureStarted) {
            startCapture()
        } else {
            // In place: Android may refuse to start a stopped service again
            // while the app is in the background.
            replaceStationaryPolicy()
            // Google says nothing while a device stays still. Asked again, it
            // reports what the person does now, which the new evidence begins
            // with.
            requestActivityUpdates()
            motionSensorFusion.start(configuration)
            startStepCounter()
            processor.beginCapture(coversRecordingBecause(), appUpdatedAtMs())
            requestLocationUpdates(currentProfile)
        }
        stateStore.emitCurrentStatus()
        updateNotification(force = true)
    }

    private fun startCapture() {
        if (captureStarted || journalPrepareInProgress || isKeptFromRecording()) return

        journalPrepareInProgress = true
        // Access that came back starts it without a command.
        if (commandWork == null) commandWork = processor.begin(ProcessorWork.START)
        val prepareGeneration = ++journalPrepareGeneration
        val accepted = PendingLocationCoordinator.diagnose(
            this,
            performMaintenance = false,
            repairDamaged = true,
            // Start right after a stop, or right after the plugin's own
            // check: the unchanged file need not be scanned again.
            trustVerifiedFile = true,
        ) { diagnostic ->
            mainHandler.post {
                if (prepareGeneration != journalPrepareGeneration) return@post
                journalPrepareInProgress = false
                if (captureStarted) return@post
                if (!stateStore.trackingEnabled || stateStore.isPaused || stateStore.activeTrackId == null) {
                    return@post
                }
                if (diagnostic["healthy"] != true) {
                    failCapture(
                        "The native location journal could not be prepared: " +
                            diagnosticMessage(diagnostic),
                    )
                    return@post
                }
                startCaptureAfterJournalReady()
                endCommandWork(CaptureProcessor.HAND_OVER_MS)
            }
        }
        if (!accepted) {
            journalPrepareInProgress = false
            failCapture("The native pending-location worker is overloaded.")
        }
    }

    /**
     * Whether missing access keeps the route from recording now. It then waits
     * for it, or fails when the app just asked for its start
     * ([TrackingServiceLifecycle.captureStart]).
     */
    private fun isKeptFromRecording(): Boolean {
        val blocker = access.blocker()
        val start = TrackingServiceLifecycle.captureStart(
            blocker = blocker,
            firstStart = nextCaptureStartReason == CaptureSessionEvidence.REASON_NEW_TRACK &&
                !waitingForAccess,
        )
        if (blocker == null || start == TrackingServiceLifecycle.CaptureStart.RECORD) return false
        when {
            start == TrackingServiceLifecycle.CaptureStart.WAIT -> waitForAccess(blocker)
            blocker == CaptureBlocker.LOCATION_SERVICES_DISABLED ->
                failCapture("Location services are disabled.")
            else -> failCapture("Foreground location permission is required.")
        }
        return true
    }

    private fun startCaptureAfterJournalReady() {
        if (captureStarted || isKeptFromRecording()) return
        val trackId = stateStore.activeTrackId ?: return

        waitingForAccess = false
        captureStarted = true
        endRetries()
        isCaptureAliveNow = true
        lastFixStatusEmittedAt = Long.MIN_VALUE / 2
        processor.beginCapture(coversRecordingBecause(), appUpdatedAtMs())
        lastUpkeepMs = SystemClock.elapsedRealtime()
        sleptAtDeliveryMs = sleptSinceBootMs()
        currentProfile = TrackingStateStore.PROFILE_MOVING
        noteCost()
        stillSince = null
        movingEvidence = 0
        latestActivity = null
        lastLocation = null
        lastLocationObservedAt = null
        stationaryReferenceLocation = null
        stationaryDisplacementWindow.reset()
        stationaryPolicy = newStationaryPolicy()
        lowPowerStop = false

        // This commit precedes every provider subscription. Request/profile
        // replacements below deliberately keep the same durable generation.
        val session = try {
            stateStore.beginCaptureGeneration(nextCaptureStartReason)
        } catch (error: IllegalStateException) {
            // A full disk; the route stays resumable.
            interruptCapture(DiagnosticsMode.detail("Tracking state could not be stored.", error))
            return
        }
        recording = Recording(trackId, session)
        batchCheck = BatchCheck()
        heldBackFixes.reset()
        mayHoldBackFixes = !BatchCheck.handsOverOnlyTheNewest(Build.VERSION.SDK_INT, playServicesVersion())
        stateStore.endCaptureBlock()
        nextCaptureStartReason = CaptureSessionEvidence.REASON_PROCESS_RECOVERY
        providerSilence.reset(SystemClock.elapsedRealtime())
        recentFixDeduplicator.clear()
        decisionInputs.reset(currentProfile)
        lastPolicyFixNanos = 0L

        batteryLow = isBatteryLowNow()
        registerReceivers()
        requestActivityUpdates()
        motionSensorFusion.start(configuration)
        startStepCounter()
        requestLocationUpdates(currentProfile)
        // A refused request can end the capture at once.
        if (!captureStarted) return
        ProviderRetryPolicy.repeatsAfterUpdateMs(System.currentTimeMillis(), appUpdatedAtMs())
            .forEach {
                processor.hold(ProcessorWork.RETRY, it + ProcessorWork.READING.limitMs)
                mainHandler.postDelayed(repeatedRequests, it)
            }
        requestStationaryExitProbe()
        stateStore.markServiceHeartbeat(captureActive = true)
        scheduleHeartbeat()
        scheduleAccessReview()
        armWatchdog()
        alertedWaiting = false
        RecordingAlert.recording(this)
        stateStore.markState(TrackingStateStore.STATE_TRACKING, currentProfile)
        stateStore.emitCurrentStatus()
        updateNotification(force = true)
        // Battery Saver may be on already.
        reviewAccess()
    }

    private fun appUpdatedAtMs(): Long = runCatching {
        packageManager.getPackageInfo(packageName, 0).lastUpdateTime
    }.getOrDefault(0L)

    private fun scheduleHeartbeat() {
        mainHandler.removeCallbacks(heartbeat)
        mainHandler.postDelayed(heartbeat, SERVICE_HEARTBEAT_INTERVAL_MS)
    }

    private fun scheduleAccessReview() {
        mainHandler.removeCallbacks(accessReview)
        if (!captureStarted && !waitingForAccess) return
        mainHandler.postDelayed(
            accessReview,
            if (waitingForAccess) WAITING_ACCESS_REVIEW_INTERVAL_MS else ACCESS_REVIEW_INTERVAL_MS,
        )
    }

    /** Compares what the phone allows with what the route does, and acts on a change. */
    private fun reviewAccess() {
        if (!captureStarted && !waitingForAccess) return
        val blocker = access.blocker()
        when {
            blocker != null && CaptureBlocker.waits(blocker) -> waitForAccess(blocker)
            waitingForAccess -> startCapture()
            else -> nameBatterySaver(blocker)
        }
    }

    /** Under Battery Saver capture goes on; the status and notification name it. */
    private fun nameBatterySaver(blocker: String?) {
        if (stateStore.captureBlocker == blocker) return
        if (blocker == null) stateStore.endCaptureBlock() else stateStore.beginCaptureBlock(blocker)
        stateStore.emitCurrentStatus()
        updateNotification(force = true)
    }

    /**
     * Stops recording until [blocker] is over, as with Location switched off.
     * The route, the service and its notification stay; [reviewAccess] starts
     * a new capture generation as soon as the phone allows it.
     */
    private fun waitForAccess(blocker: String) {
        if (!waitingForAccess) {
            val since = System.currentTimeMillis()
            stopAfterFinalReadings(STOP_KIND_WAIT) { enterWaiting(blocker, since) }
        } else if (stateStore.captureBlocker != blocker) {
            stateStore.beginCaptureBlock(blocker)
            stateStore.emitCurrentStatus()
            updateNotification(force = true)
            // The same notice with its new text; it sounds only once.
            if (alertedWaiting) alertWaiting()
        }
    }

    /** Says with a sound what the recording notification says while it waits. */
    private fun alertWaiting() {
        val blocker = stateStore.captureBlocker ?: return
        alertedWaiting = true
        RecordingAlert.waiting(
            this,
            getString(R.string.flutter_background_location_waiting_title),
            notificationText(blocker, null),
            notificationTarget(blocker),
        )
    }

    private fun enterWaiting(blocker: String, since: Long) {
        // A capture that never began keeps the reason it was asked for with.
        if (captureStarted) nextCaptureStartReason = CaptureSessionEvidence.REASON_ACCESS_RESTORED
        stopCapture()
        waitingForAccess = true
        stateStore.beginCaptureBlock(blocker, since)
        stateStore.markState(TrackingStateStore.STATE_TRACKING, currentProfile)
        registerReceivers()
        scheduleHeartbeat()
        scheduleAccessReview()
        CaptureWatchdog.arm(this)
        RecordingAlert.clearStopped(this)
        // A route that was resumed and waits is not paused any more.
        RecordingAlert.clearPaused(this)
        stateStore.emitCurrentStatus()
        updateNotification(force = true)
        waitingSinceMs = SystemClock.elapsedRealtime()
        mainHandler.post {
            // Access can be back already; the capture then starts in a moment.
            reviewAccess()
            // In a pocket nobody sees the silent notification change its text.
            if (alertsWaiting(AppVisibility.isShown())) alertWaiting()
        }
    }

    /**
     * The last screen of the app was left. A screen that goes dark is often
     * what made the route wait, and nobody read in those seconds that it does.
     */
    private fun onHidden() = awake(ProcessorWork.READING) {
        val unread = SystemClock.elapsedRealtime() - waitingSinceMs < UNREAD_WAIT_MS
        if (alertsWaiting(appShown = false) && !alertedWaiting && unread) alertWaiting()
    }

    private fun alertsWaiting(appShown: Boolean) = TrackingServiceLifecycle.alertsWaiting(
        waiting = waitingForAccess,
        starting = journalPrepareInProgress,
        appShown = appShown,
    )

    /**
     * Whether missing access explains a failed location request; the route
     * then waits instead of ending.
     */
    private fun waitsInstead(): Boolean {
        val blocker = access.blocker()
        if (blocker == null || !CaptureBlocker.waits(blocker)) return false
        waitForAccess(blocker)
        return true
    }

    private fun stopCapture() {
        val wasCapturing = captureStarted
        // A start or resume replaces a stop still waiting for the last readings.
        if (pendingStop != null) {
            pendingStop = null
            pendingStopToken += 1
        }
        removeFinalFix()
        if (wasCapturing) {
            processor.needs()
            persistUnflushedStepFinal()
        }
        journalPrepareGeneration += 1
        journalPrepareInProgress = false
        captureStarted = false
        waitingForAccess = false
        recording = null
        isCaptureAliveNow = false
        requestGeneration += 1
        mainHandler.removeCallbacks(stationaryTransition)
        mainHandler.removeCallbacks(heartbeat)
        mainHandler.removeCallbacks(accessReview)
        mainHandler.removeCallbacks(repeatedRequests)
        mainHandler.removeCallbacks(stepCounterEvaluation)
        if (wasCapturing) {
            runCatching { fusedLocationClient.removeLocationUpdates(locationCallback) }
        }
        removeCurrentActivityUpdates(clearGeneration = true)
        motionSensorFusion.stop()
        stepCounter.stop()
        decisionInputs.reset(TrackingStateStore.PROFILE_MOVING)
        lastPolicyFixNanos = 0L
        unregisterReceivers()
        processor.endCapture()
        requestedPlan = null
        activePlan = null
        stepCounterDueMs = null
        TrackingEventBus.clearMotionEvidence()
        currentProfile = TrackingStateStore.PROFILE_IDLE
        noteCost()
        meter.save(SystemClock.elapsedRealtime(), System.currentTimeMillis())
        stillSince = null
        movingEvidence = 0
        latestActivity = null
        latestActivityTimestamps.clear()
        lastLocation = null
        lastLocationObservedAt = null
        stationaryReferenceLocation = null
        stationaryDisplacementWindow.reset()
        stationaryPolicy = null
        stationaryExitProbeCoordinator.cancel()
        removeStationaryExitProbe()
        stationaryExitProbeTimeout?.let(mainHandler::removeCallbacks)
        stationaryExitProbeTimeout = null
        stationaryExitFlushWait?.let(mainHandler::removeCallbacks)
        stationaryExitFlushWait = null
        recentFixDeduplicator.clear()
        stateStore.markServiceHeartbeat(captureActive = false)
        PendingLocationCoordinator.closeAsync(this)
    }

    private fun diagnosticMessage(diagnostic: Map<String, Any?>): String =
        diagnostic["errorMessage"] as? String
            ?: diagnostic["integrityCheck"] as? String
            ?: "journal diagnostic failed"

    /**
     * Why the processor has to stay awake for the whole recording; null when
     * [CaptureProcessor] may let the phone sleep. Routes keep the rules they
     * were started with.
     */
    private fun coversRecordingBecause(): String? = when {
        configuration.samplingPolicyVersion < StopSamplingPolicy.SAMPLING_POLICY_VERSION ||
            !configuration.usesStationaryPolicyV2 && configuration.captureIntent == "adaptive" ->
            CaptureProcessor.BECAUSE_OLDER_ROUTE
        configuration.usesMotionSensors -> CaptureProcessor.BECAUSE_SENSOR_FUSION
        else -> null
    }

    private inline fun awake(work: ProcessorWork, action: () -> Unit) {
        val token = processor.begin(work)
        try {
            action()
        } finally {
            processor.end(token)
        }
    }

    private fun endCommandWork(afterMs: Long = 0L) {
        processor.end(commandWork, afterMs)
        commandWork = null
    }

    private fun keepUp() {
        lastUpkeepMs = SystemClock.elapsedRealtime()
        stateStore.markServiceHeartbeat(captureActive = captureStarted)
        noteCost()
        meter.save(SystemClock.elapsedRealtime(), System.currentTimeMillis())
        // Before the check is set: its interval depends on the lock.
        processor.upkeep()
        armWatchdog()
        if (captureStarted) {
            requestSilentProviderAgain()
            // Entry can come due while neither fixes nor readings arrive.
            stationaryPolicy?.let { applyStationaryPolicy(it.evaluate(policyNowMs())) }
            evaluateStepCounter()
        }
        stateStore.emitCurrentStatus()
        scheduleHeartbeat()
    }

    /**
     * Runs what came due while the phone slept: its timers count only the time
     * it is awake. Called whenever something woke it.
     */
    private fun catchUp() {
        if (!captureStarted) return
        val now = SystemClock.elapsedRealtime()
        if (now - lastUpkeepMs >= SERVICE_HEARTBEAT_INTERVAL_MS) heartbeat.run()
        if (stepCounterDueMs?.let { now >= it } == true) evaluateStepCounter()
        reviewRequest()
    }

    /** The watchdog's check found the service alive, [lateMs] after its time. */
    private fun onCheck(lateMs: Long?) {
        // Time for the app, too, to look after what came due for it.
        processor.hold(ProcessorWork.ALARM)
        if (lateMs != null) {
            meter.alarm(lateMs, System.currentTimeMillis())
            processor.alarm(lateMs)
        }
        heartbeat.run()
        reviewAccess()
    }

    private fun armWatchdog() {
        val silenceMatters = captureStarted && processor.coversRecording == null &&
            currentProfile == TrackingStateStore.PROFILE_MOVING
        CaptureWatchdog.arm(
            this,
            if (silenceMatters) CaptureWatchdog.MOVING_INTERVAL_MS else CaptureWatchdog.INTERVAL_MS,
        )
    }

    private fun sleptSinceBootMs(): Long = SystemClock.elapsedRealtime() - SystemClock.uptimeMillis()

    /** Tells the [meter] what recording costs from now on. */
    private fun noteCost() {
        val wallMs = System.currentTimeMillis()
        meter.processor(processor.takeHeldMs(), sleptSinceBootMs(), wallMs)
        meter.note(
            recording = captureStarted,
            stopProfile = currentProfile == TrackingStateStore.PROFILE_STATIONARY,
            lowPower = lowPowerStop,
            nowMs = SystemClock.elapsedRealtime(),
            wallMs = wallMs,
        )
    }

    private fun measureDelivery(fixes: List<Location>) {
        sleptAtDeliveryMs = sleptSinceBootMs()
        val oldest = fixes.minOfOrNull { it.elapsedRealtimeNanos }?.takeIf { it > 0L } ?: return
        val ageMs = (SystemClock.elapsedRealtimeNanos() - oldest) / 1_000_000L
        val allowedMs = allowedFixAgeMs
        meter.delivered(ageMs, allowedMs, System.currentTimeMillis())
        processor.delivered(ageMs, allowedMs)
    }

    private fun requestSilentProviderAgain() {
        val interval = when {
            currentProfile != TrackingStateStore.PROFILE_STATIONARY -> configuration.movingIntervalMs
            lowPowerStop -> StopSamplingPolicy.LOW_POWER_INTERVAL_MS
            else -> configuration.stationaryIntervalMs
        }
        if (providerSilence.shouldRequestAgain(SystemClock.elapsedRealtime(), interval)) {
            if (currentProfile == TrackingStateStore.PROFILE_MOVING) {
                processor.asksSilentProvider(sleptSinceBootMs() - sleptAtDeliveryMs)
            }
            requestLocationUpdates(currentProfile)
        }
    }

    /** The user sees the app again: it wants the newest fixes at once. */
    private fun onShown() = awake(ProcessorWork.READING) { reviewRequest() }

    private fun currentPlan(profile: String): LocationRequestPlan = LocationRequestPlan.forProfile(
        profile,
        configuration,
        batteryLow,
        lowPowerStop,
        unwatched = !AppVisibility.isVisible() && !batchCheck.losesPositions &&
            stationaryPolicy?.toleratesBatches(policyNowMs()) != false,
    ).let { if (mayHoldBackFixes) it else it.copy(maxUpdateDelayMs = 0L) }

    /** Asks again when the fixes may now arrive in batches, or no longer may. */
    private fun reviewRequest() {
        if (!captureStarted || pendingStop != null || providerRetryAttempt > 0) return
        if (requestedPlan != currentPlan(currentProfile)) requestLocationUpdates(currentProfile)
    }

    /**
     * Asks for the fixes [profile] needs. Another request replaces the one
     * before, and Play services then drop the fixes they still hold back for
     * it, up to 30 seconds of path. So those are fetched first.
     */
    private fun requestLocationUpdates(profile: String) {
        if (!captureStarted) return
        processor.needs()
        val generation = ++requestGeneration
        // The request, and the sampler choosing which stream fixes to record,
        // follow the configuration's sampling policy (LocationRequestPlan).
        val plan = currentPlan(profile)
        requestedPlan = plan
        val work = processor.begin(ProcessorWork.REQUEST)
        val replace = {
            if (captureStarted && generation == requestGeneration) {
                sendRequest(plan, generation, work)
            } else {
                processor.end(work)
            }
        }
        if (activePlan == null) replace() else deliverHeldBackFixes(REQUEST_FLUSH_WAIT_MS, replace)
    }

    private fun sendRequest(
        plan: LocationRequestPlan,
        generation: Int,
        work: CaptureProcessor.Token,
    ) {
        val before = activePlan
        activePlan = plan
        // Another request for the same stream goes on where it was.
        if (turnSampler == null || plan.sampler != before?.sampler) {
            turnSampler = plan.sampler?.create()
        }
        // A slow answer can still bring fixes of the request before.
        allowedFixAgeMs = CaptureMeter.allowedAgeMs(
            maxOf(plan.maxUpdateDelayMs, before?.maxUpdateDelayMs ?: 0L),
        )
        stationaryPolicyFedPerProviderFix = configuration.usesSamplingPolicyV2
        val request = LocationRequest.Builder(plan.priority, plan.providerIntervalMs)
            .setMinUpdateIntervalMillis(plan.minUpdateIntervalMs)
            .setMaxUpdateDelayMillis(plan.maxUpdateDelayMs)
            .setMaxUpdateAgeMillis(plan.maxUpdateAgeMs)
            .setMinUpdateDistanceMeters(plan.minUpdateDistanceMeters)
            .setGranularity(plan.granularity)
            .setWaitForAccurateLocation(plan.waitForAccurateLocation)
            .build()

        // Requesting again with the same callback replaces the active request
        // in place. Removing it first left a gap that could restart the
        // location engine on every profile switch.
        try {
            fusedLocationClient.requestLocationUpdates(
                request,
                locationCallback,
                workerThread.looper,
            ).addOnSuccessListener {
                if (generation == requestGeneration) endRetries()
            }.addOnFailureListener { error ->
                if (captureStarted && generation == requestGeneration) {
                    handleLocationRequestFailure(error, generation)
                }
            }.addOnCompleteListener { processor.end(work) }
        } catch (error: SecurityException) {
            processor.end(work)
            if (waitsInstead()) return
            failCapture(DiagnosticsMode.detail("Location permission was revoked.", error))
        }
    }

    /**
     * A failed request is retried while Play services is only temporarily
     * unavailable (an update, a lost binder); the same capture generation and
     * the foreground service continue. Exhausted retries interrupt the route,
     * which stays resumable, instead of failing it.
     */
    private fun handleLocationRequestFailure(error: Exception, generation: Int) {
        if (waitsInstead()) return
        if (isPlayServicesMissing()) {
            failCapture(ProviderRetryPolicy.PLAY_SERVICES_UNAVAILABLE)
            return
        }
        val transient = ProviderRetryPolicy.isTransient(
            statusCode = (error as? ApiException)?.statusCode,
            securityFailure = error is SecurityException,
        )
        if (!transient) {
            failCapture(DiagnosticsMode.detail("Location updates failed.", error))
            return
        }
        val attempt = ++providerRetryAttempt
        val delay = ProviderRetryPolicy.delayMs(attempt)
        // Without a request nothing would wake the phone again.
        if (retryWork == null) retryWork = processor.begin(ProcessorWork.RETRY)
        if (delay == null) {
            endRetries()
            interruptCapture(
                DiagnosticsMode.detail("Location updates stayed unavailable after retrying.", error),
            )
            return
        }
        mainHandler.postDelayed({
            if (captureStarted && generation == requestGeneration) {
                requestLocationUpdates(currentProfile)
            }
        }, delay)
    }

    private fun endRetries() {
        providerRetryAttempt = 0
        processor.end(retryWork)
        retryWork = null
    }

    private fun isPlayServicesMissing(): Boolean = runCatching {
        ProviderRetryPolicy.isPlayServicesMissing(
            GoogleApiAvailabilityLight.getInstance().isGooglePlayServicesAvailable(this),
        )
    }.getOrDefault(false)

    private fun playServicesVersion(): Int = runCatching {
        GoogleApiAvailabilityLight.getInstance().getApkVersion(this)
    }.getOrDefault(0)

    private fun requestActivityUpdates() {
        val trackId = stateStore.activeTrackId
        if (!hasActivityRecognitionPermission()) {
            val event = linkedMapOf<String, Any?>(
                "type" to "unknown",
                "rawType" to "permissionUnavailable",
                "confidence" to 0,
                "timestamp" to System.currentTimeMillis(),
                "available" to false,
                "source" to "android_activity_recognition",
                "evidenceState" to "unavailable",
                "isStationary" to false,
                "isWalking" to false,
                "isRunning" to false,
                "isCycling" to false,
                "isAutomotive" to false,
            )
            latestActivity = event
            // Without a time of its own it holds for every fix.
            publishActivity(event, receivedAtNanos = 0L)
            return
        }
        if (trackId == null) return

        var pendingIntent: PendingIntent? = null
        try {
            val previousGeneration = stateStore.activityRecognitionGeneration
            if (previousGeneration != null) {
                activityRecognitionClient.removeActivityUpdates(
                    ActivityIntents.updates(this, trackId, previousGeneration),
                )
                activityRecognitionClient.removeActivityTransitionUpdates(
                    ActivityIntents.transitions(this, trackId, previousGeneration),
                )
            }
            val generation = stateStore.nextActivityRecognitionGeneration()
            val registeredPendingIntent = ActivityIntents.updates(this, trackId, generation)
            pendingIntent = registeredPendingIntent
            currentActivityPendingIntent = registeredPendingIntent
            activityRecognitionClient.requestActivityUpdates(
                configuration.activityRecognitionIntervalMs,
                registeredPendingIntent,
            ).addOnFailureListener {
                // Motion gating is an optimization. Location capture continues
                // in the moving profile when the activity source is unavailable.
                val event = linkedMapOf<String, Any?>(
                    "type" to "unknown",
                    "rawType" to "sourceUnavailable",
                    "confidence" to 0,
                    "timestamp" to System.currentTimeMillis(),
                    "available" to false,
                    "source" to "android_activity_recognition",
                    "evidenceState" to "unavailable",
                )
                latestActivity = event
                publishActivity(event)
                stationaryPolicy?.let {
                    applyStationaryPolicy(it.onActivityUnavailable(policyNowMs()))
                }
                if (currentActivityPendingIntent == registeredPendingIntent) {
                    currentActivityPendingIntent = null
                    runCatching { stateStore.clearActivityRecognitionGeneration() }
                }
            }
            requestActivityTransitionUpdates(trackId, generation)
        } catch (_: SecurityException) {
            // Permission may be revoked between the check and API call. Tracking
            // remains active with the moving location profile.
            if (currentActivityPendingIntent == pendingIntent) {
                currentActivityPendingIntent = null
            }
            pendingIntent?.cancel()
            runCatching { stateStore.clearActivityRecognitionGeneration() }
        }
    }

    /** Emits an activity reading and journals it with the first fix captured after it. */
    private fun publishActivity(
        event: Map<String, Any?>,
        receivedAtNanos: Long = SystemClock.elapsedRealtimeNanos(),
    ) {
        decisionInputs.onActivityReading(event, receivedAtNanos)
        TrackingEventBus.emitActivity(event)
    }

    /** Doppler speed of every provider fix, as step-counter watchdog evidence. */
    private fun noteStepWatchdogFix(location: Location) {
        stepCounter.onFix(
            speed = location.speed.toDouble().takeIf { location.hasSpeed() },
            speedAccuracy = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
                location.hasSpeedAccuracy()
            ) {
                location.speedAccuracyMetersPerSecond.toDouble()
            } else {
                null
            },
            observedAtMs = location.elapsedRealtimeNanos.takeIf { it > 0L }
                ?.div(1_000_000L)
                ?: SystemClock.elapsedRealtime(),
        )
    }

    /**
     * Sampling policy 2: the stationary policy sees every provider fix as it
     * arrives, in capture order and once, whether or not it is recorded.
     */
    private fun feedStationaryPolicyOnDelivery(location: Location) {
        if (!captureStarted) return
        val policy = stationaryPolicy ?: return
        val capturedAt = location.elapsedRealtimeNanos
        if (capturedAt > 0L) {
            if (capturedAt <= lastPolicyFixNanos) return
            lastPolicyFixNanos = capturedAt
        }
        handleStationaryPolicyFix(policy, location)
    }

    private fun Location.hasPlace(): Boolean = FixCoordinates.areValid(latitude, longitude)

    private fun Location.toTurnFix() = TurnCaptureSampler.Fix(
        elapsedMs = elapsedRealtimeNanos / 1_000_000L,
        latitude = latitude,
        longitude = longitude,
        speedMetersPerSecond = if (hasSpeed()) speed else null,
        bearingDegrees = if (hasBearing()) bearing else null,
        bearingAccuracyDegrees = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
            hasBearingAccuracy()
        ) {
            bearingAccuracyDegrees
        } else {
            null
        },
    )

    private fun handleLocation(
        location: Location,
        captureOrigin: String = CAPTURE_ORIGIN_PROVIDER_STREAM,
        onDurablyHandled: (() -> Unit)? = null,
    ) {
        val recording = recording ?: return
        processor.needs()
        // A fix recorded outside the stream is the turn reference too.
        if (captureOrigin != CAPTURE_ORIGIN_PROVIDER_STREAM) {
            turnSampler?.record(location.toTurnFix())
        }
        val trackId = recording.trackId
        val captureGenerationId = recording.session.generationId
        val nativeReceivedAt = System.currentTimeMillis()
        stateStore.markProviderCallback(nativeReceivedAt)
        val monotonicReceivedNanos = SystemClock.elapsedRealtimeNanos()
        val timestamp = FixCaptureTime.ofFix(
            providerTimeMs = location.time,
            fixNanos = location.elapsedRealtimeNanos,
            receivedAtMs = nativeReceivedAt,
            receivedNanos = monotonicReceivedNanos,
        )
        val mocked = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            location.isMock
        } else {
            @Suppress("DEPRECATION")
            location.isFromMockProvider
        }

        val eventId = NativeLocationFixIdentity.eventId(
            captureGenerationId = captureGenerationId,
            provider = location.provider,
            providerTimestampMs = location.time.takeIf { it > 0L } ?: nativeReceivedAt,
            elapsedRealtimeNanos = location.elapsedRealtimeNanos,
            latitude = location.latitude,
            longitude = location.longitude,
        )
        if (!recentFixDeduplicator.accept(eventId)) {
            onDurablyHandled?.invoke()
            return
        }

        // A batch delivered after a reading or a switch holds fixes captured
        // before it. Each fix gets the reading and the profile in effect when
        // it was captured, and the readings and switches since the previous
        // journaled fix up to then, so a route replayed from the journal
        // decides as live capture did.
        val capturedAtNanos = location.elapsedRealtimeNanos
        val activity = decisionInputs.readingAt(capturedAtNanos)
        val (activityEvidenceState, activityAgeMs) = activityEvidenceAt(activity, timestamp)
        val capturedProfile = decisionInputs.profileAt(capturedAtNanos)
        val inputs = decisionInputs.drain(capturedAtNanos)
        // Says on the first fix after it what kept the phone from recording.
        val blockedBy = stateStore.takeCaptureBlockedBy(timestamp)
        val event = linkedMapOf<String, Any?>(
            "eventId" to eventId,
            "trackId" to trackId,
            "lat" to location.latitude,
            "lon" to location.longitude,
            "altitude" to finiteOrNull(location.altitude, location.hasAltitude()),
            "accuracy" to finiteOrNull(location.accuracy.toDouble(), location.hasAccuracy()),
            "verticalAccuracy" to if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                finiteOrNull(
                    location.verticalAccuracyMeters.toDouble(),
                    location.hasVerticalAccuracy(),
                )
            } else {
                null
            },
            "heading" to finiteOrNull(location.bearing.toDouble(), location.hasBearing()),
            "headingAccuracy" to if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                finiteOrNull(
                    location.bearingAccuracyDegrees.toDouble(),
                    location.hasBearingAccuracy(),
                )
            } else {
                null
            },
            "speed" to finiteOrNull(location.speed.toDouble(), location.hasSpeed()),
            "speedAccuracy" to if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                finiteOrNull(
                    location.speedAccuracyMetersPerSecond.toDouble(),
                    location.hasSpeedAccuracy(),
                )
            } else {
                null
            },
            "timestamp" to timestamp,
            "nativeReceivedAt" to nativeReceivedAt,
            "providerTimeDeltaMsAtReceipt" to (nativeReceivedAt - timestamp),
            "monotonicFixNanos" to location.elapsedRealtimeNanos,
            "monotonicReceivedNanos" to monotonicReceivedNanos,
            "monotonicDomainId" to monotonicDomainId,
            "captureGenerationId" to captureGenerationId,
            "nativeSessionStartedAt" to recording.session.startedAt,
            "nativeLifecycle" to TrackingStateStore.STATE_TRACKING,
            "captureOrigin" to captureOrigin,
            "deliveryOrder" to deliveryOrder(captureGenerationId, location.elapsedRealtimeNanos),
            "isMocked" to mocked,
            "mockDetectionAvailable" to TrackingStateStore.MOCK_DETECTION_AVAILABLE,
            "mockEvidence" to if (mocked) {
                "android_location_is_mock"
            } else {
                "android_location_mock_flag_clear"
            },
            "activityType" to activity?.get("type"),
            "activityConfidence" to activity?.get("confidence"),
            "activityTimestamp" to activity?.get("timestamp"),
            "activitySource" to activity?.get("source"),
            "activityRawType" to activity?.get("rawType"),
            "activityEvidenceState" to activityEvidenceState,
            "activityAgeMs" to activityAgeMs,
            "activityProbabilities" to activity?.get("probabilities"),
            "motionEvidence" to TrackingEventBus.lastMotionEvidence,
            "stepCount" to stepCounter.steps(captureGenerationId),
            "stepCoverage" to stepCounter.coverage(captureGenerationId)?.toMap(),
            "motionState" to if (capturedProfile == TrackingStateStore.PROFILE_STATIONARY) {
                "stationary"
            } else {
                "moving"
            },
            "trackingProfile" to capturedProfile,
            "samplingProfile" to capturedProfile,
            "batteryMode" to capturedProfile,
            "provider" to location.provider,
            "activityReadings" to inputs.activityReadings,
            "profileTransitions" to inputs.profileTransitions,
        )
        if (inputs.activityReadingsDropped > 0) {
            event["activityReadingsDropped"] = inputs.activityReadingsDropped
        }
        if (blockedBy != null) event["captureBlockedBy"] = blockedBy

        val locationCopy = Location(location)
        val accepted = PendingLocationCoordinator.enqueue(
            applicationContext,
            event,
            onFailure = { error ->
                recentFixDeduplicator.forget(eventId)
                blockedBy?.let(stateStore::returnCaptureBlockedBy)
                mainHandler.post {
                    if (captureStarted && this.recording === recording) {
                        failCapture(
                            DiagnosticsMode.detail("A location fix could not be journaled safely.", error),
                        )
                    }
                }
            },
        ) { inserted, journalFill ->
            if (!inserted) blockedBy?.let(stateStore::returnCaptureBlockedBy)
            mainHandler.post {
                RecordingAlert.onJournalFill(this, journalFill)
                if (inserted) {
                    handleJournaledLocation(trackId, locationCopy, timestamp, event)
                }
                onDurablyHandled?.invoke()
            }
        }
        if (!accepted) {
            recentFixDeduplicator.forget(eventId)
            blockedBy?.let(stateStore::returnCaptureBlockedBy)
            failCapture("The native pending-location worker is overloaded.")
        }
    }

    /** [value] when the provider has one and it is a number; some chipsets send NaN. */
    private fun finiteOrNull(value: Double, present: Boolean): Double? =
        value.takeIf { present && it.isFinite() }

    private fun handleJournaledLocation(
        trackId: String,
        location: Location,
        timestamp: Long,
        event: Map<String, Any?>,
    ) {
        if (!captureStarted || recording?.trackId != trackId) return
        processor.needs()
        TrackingEventBus.emitLocation(event)
        // Dart publishes its own status after each commit, so the native
        // status (binder calls plus a channel message) is a liveness tick
        // here rather than a per-fix echo.
        val nowElapsed = SystemClock.elapsedRealtime()
        if (nowElapsed - lastFixStatusEmittedAt >= FIX_STATUS_LIVENESS_INTERVAL_MS) {
            lastFixStatusEmittedAt = nowElapsed
            stateStore.emitCurrentStatus()
        }

        val policy = stationaryPolicy
        if (policy != null) {
            // Sampling policy 2 fed the policy when the fix arrived.
            if (!stationaryPolicyFedPerProviderFix) handleStationaryPolicyFix(policy, location)
            updateNotification(force = false, pointTimestamp = timestamp)
            return
        }

        val observedAt = System.currentTimeMillis()
        if (!isMotionEvidenceEligible(location)) {
            updateNotification(force = false, pointTimestamp = timestamp)
            return
        }
        lastLocation = Location(location)
        lastLocationObservedAt = observedAt
        if (currentProfile == TrackingStateStore.PROFILE_STATIONARY) {
            val reference = stationaryReferenceLocation
            if (reference == null) {
                stationaryReferenceLocation = Location(location)
            } else {
                val certainDisplacement = reference.distanceTo(location) -
                    reference.accuracy.coerceAtLeast(0f) - location.accuracy.coerceAtLeast(0f)
                if (certainDisplacement >= configuration.stationaryProbeDisplacementMeters) {
                movingEvidence = MOVING_EVIDENCE_REQUIRED
                switchProfile(TrackingStateStore.PROFILE_MOVING, PROFILE_REASON_LEGACY_POLICY)
                }
            }
        } else if (hasHighConfidenceStillActivity()) {
            stationaryDisplacementWindow.add(
                StationaryGpsFix(
                    location.latitude,
                    location.longitude,
                    observedAt,
                    location.accuracy.toDouble(),
                ),
                configuration.stationaryTimeoutMs,
            )
            tryEnterStationaryProfile()
        }

        updateNotification(force = false, pointTimestamp = timestamp)
    }

    private fun isMotionEvidenceEligible(location: Location): Boolean {
        if (!location.hasAccuracy()) return false
        val accuracy = location.accuracy.toDouble()
        if (!accuracy.isFinite() || accuracy <= 0.0 ||
            accuracy > configuration.maximumAcceptedAccuracyMeters
        ) {
            return false
        }
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            !location.isMock
        } else {
            @Suppress("DEPRECATION")
            !location.isFromMockProvider
        }
    }

    /**
     * Evidence state and age of an activity reading at a fix captured at
     * [capturedAt], not at its own delivery or the fix's; readings that were
     * never available keep their state.
     */
    private fun activityEvidenceAt(
        snapshot: Map<String, Any?>?,
        capturedAt: Long,
    ): Pair<Any?, Any?> {
        val activity = snapshot ?: return null to null
        val state = activity["evidenceState"]
        val observedAt = activity["timestamp"] as? Long
        if (observedAt == null || (state != "fresh" && state != "stale")) {
            return state to activity["ageMs"]
        }
        val age = (capturedAt - observedAt).coerceAtLeast(0L)
        val fresh = age <= configuration.activityFreshnessThresholdMs
        return (if (fresh) "fresh" else "stale") to age
    }

    private fun handleActivity(
        activityType: Int,
        confidence: Int,
        timestamp: Long,
        probabilitiesJson: String? = null,
        source: String = "android_activity_recognition",
        episodeStartedAt: Long? = null,
    ) {
        if (timestamp < (latestActivityTimestamps[source] ?: 0L)) return
        latestActivityTimestamps[source] = timestamp
        val now = System.currentTimeMillis()
        meter.reading(now)
        val age = (now - timestamp).coerceAtLeast(0L)
        val fresh = age <= configuration.activityFreshnessThresholdMs
        val event = LinkedHashMap(ActivityMapper.event(activityType, confidence, timestamp)).apply {
            put("available", true)
            put("source", source)
            put("evidenceState", if (fresh) "fresh" else "stale")
            put("ageMs", age)
            put("probabilities", parseActivityProbabilities(probabilitiesJson))
            if (episodeStartedAt != null) put("episodeStartedAt", episodeStartedAt)
        }
        latestActivity = event
        publishActivity(event)

        val type = event["type"] as String
        // Walking and vehicle readings are step-counter watchdog evidence,
        // fed before any profile switch the reading causes.
        stepCounter.onActivity(
            type,
            confidence.coerceIn(0, 100),
            SystemClock.elapsedRealtime() - age,
        )
        val policy = stationaryPolicy
        if (policy != null) {
            val confidentStill =
                type == "stationary" && confidence >= configuration.stationaryConfidenceThreshold
            if (confidentStill) {
                awaitStop()
                motionSensorFusion.requestAmbiguityProbe(stationaryCandidate = true)
            } else if (type !in MOVING_ACTIVITY_TYPES) {
                motionSensorFusion.requestAmbiguityProbe()
            }
            applyStationaryPolicy(
                policy.onReading(
                    StationaryPolicyV2.Reading(type, confidence, policyTimeOfWallMs(timestamp), source),
                    policyNowMs(),
                ),
            )
            return
        }
        if (!fresh) {
            stillSince = null
            stationaryDisplacementWindow.reset()
            movingEvidence = 0
            mainHandler.removeCallbacks(stationaryTransition)
            motionSensorFusion.requestAmbiguityProbe()
            if (configuration.staleActivityFallback == "keepMovingProfile" ||
                configuration.captureIntent != "adaptive"
            ) {
                switchProfile(TrackingStateStore.PROFILE_MOVING, PROFILE_REASON_LEGACY_POLICY)
            }
            return
        }
        when {
            type == "stationary" && confidence >= configuration.stationaryConfidenceThreshold -> {
                // An explicit travel intent is a fidelity contract. Activity
                // recognition can report stationary while a pocketed rider is
                // moving, so only adaptive capture may reduce GPS sampling.
                if (configuration.captureIntent != "adaptive") {
                    stillSince = null
                    stationaryDisplacementWindow.reset()
                    mainHandler.removeCallbacks(stationaryTransition)
                    switchProfile(TrackingStateStore.PROFILE_MOVING, PROFILE_REASON_LEGACY_POLICY)
                    return
                }
                movingEvidence = 0
                if (stillSince == null) {
                    val now = System.currentTimeMillis()
                    stillSince = now
                    val baseline = recentStationaryBaseline(now)
                    stationaryDisplacementWindow.begin(now, baseline)
                    mainHandler.removeCallbacks(stationaryTransition)
                    mainHandler.postDelayed(
                        stationaryTransition,
                        configuration.stationaryTimeoutMs,
                    )
                }
                motionSensorFusion.requestAmbiguityProbe(stationaryCandidate = true)
                tryEnterStationaryProfile()
            }

            type in MOVING_ACTIVITY_TYPES && confidence >= configuration.movingConfidenceThreshold -> {
                stillSince = null
                stationaryDisplacementWindow.reset()
                mainHandler.removeCallbacks(stationaryTransition)
                movingEvidence += 1
                if (movingEvidence >= configuration.movingConfirmationCount) {
                    movingEvidence = 0
                    switchProfile(TrackingStateStore.PROFILE_MOVING, PROFILE_REASON_LEGACY_POLICY)
                }
            }

            else -> {
                stillSince = null
                stationaryDisplacementWindow.reset()
                movingEvidence = 0
                mainHandler.removeCallbacks(stationaryTransition)
                motionSensorFusion.requestAmbiguityProbe()
                if (configuration.unknownMotionFallback == "keepMovingProfile" ||
                    configuration.captureIntent != "adaptive"
                ) {
                    switchProfile(TrackingStateStore.PROFILE_MOVING, PROFILE_REASON_LEGACY_POLICY)
                }
            }
        }
    }

    /**
     * A phone that lies still reports nothing more. Where fixes need a distance
     * too, only the heartbeat notices that the stop began.
     */
    private fun awaitStop() {
        if (currentProfile != TrackingStateStore.PROFILE_MOVING || requestedPlan?.sampler != null) return
        val now = SystemClock.elapsedRealtime()
        if (now - stopAwaitedMs < STOP_AWAITED_AGAIN_MS) return
        stopAwaitedMs = now
        processor.hold(ProcessorWork.STOP_ENTRY)
    }

    private fun parseActivityProbabilities(value: String?): Map<String, Int> {
        if (value.isNullOrBlank()) return emptyMap()
        return runCatching {
            val json = JSONObject(value)
            buildMap {
                json.keys().forEach { key ->
                    put(key, json.optInt(key, 0).coerceIn(0, 100))
                }
            }
        }.getOrDefault(emptyMap())
    }

    private fun newStationaryPolicy(): StopSamplingPolicy? =
        if (configuration.usesStationaryPolicyV2) {
            StopSamplingPolicy(
                StationaryPolicyV2(
                    stationaryConfidenceThreshold = configuration.stationaryConfidenceThreshold,
                    movingConfidenceThreshold = configuration.movingConfidenceThreshold,
                    movingConfirmationCount = configuration.movingConfirmationCount,
                    confirmationMs = configuration.stationaryTimeoutMs,
                    maximumAcceptedAccuracyMeters = configuration.maximumAcceptedAccuracyMeters,
                ),
                adaptsStops = configuration.usesSamplingPolicyV3,
            )
        } else {
            null
        }

    /**
     * Installs the state machine for a configuration applied mid-capture. Its
     * evidence starts over, so a stationary route fails open to moving.
     */
    private fun replaceStationaryPolicy() {
        stationaryPolicy = newStationaryPolicy()
        lowPowerStop = false
        if (currentProfile == TrackingStateStore.PROFILE_STATIONARY) {
            switchProfile(TrackingStateStore.PROFILE_MOVING, PROFILE_REASON_CONFIGURATION_UPDATE)
        }
    }

    private fun handleStationaryPolicyFix(policy: StopSamplingPolicy, location: Location) {
        val mocked = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            location.isMock
        } else {
            @Suppress("DEPRECATION")
            location.isFromMockProvider
        }
        val hasSpeedAccuracy = Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
            location.hasSpeedAccuracy()
        val hasVerticalAccuracy = Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
            location.hasVerticalAccuracy()
        if (location.hasAccuracy() && !mocked &&
            location.accuracy.toDouble() <= configuration.maximumAcceptedAccuracyMeters
        ) {
            lastLocation = Location(location)
            lastLocationObservedAt = System.currentTimeMillis()
        }
        policy.countsSteps = stepCounter.isCounting(recording?.session?.generationId)
        applyStationaryPolicy(
            policy.onFix(
                StationaryPolicyV2.Fix(
                    latitude = location.latitude,
                    longitude = location.longitude,
                    accuracyMeters = location.accuracy.toDouble().takeIf { location.hasAccuracy() },
                    speed = location.speed.toDouble().takeIf { location.hasSpeed() },
                    speedAccuracy = if (hasSpeedAccuracy) {
                        location.speedAccuracyMetersPerSecond.toDouble()
                    } else {
                        null
                    },
                    hasVerticalAccuracy = hasVerticalAccuracy,
                    mocked = mocked,
                    // The fix's own monotonic time, so batched deliveries keep
                    // their spacing and GPS-versus-device clock skew is moot.
                    observedAtMs = policyTimeOf(location),
                ),
                policyNowMs(),
            ),
        )
        policy.takeSatelliteWake()?.let { meter.satellitesWoke(it, System.currentTimeMillis()) }
    }

    private fun onSteps(generationId: String, steps: Long) {
        if (!captureStarted || recording?.session?.generationId != generationId) return
        stationaryPolicy?.let { applyStationaryPolicy(it.onSteps(steps, policyNowMs())) }
    }

    private fun applyStationaryPolicy(rate: StopSamplingPolicy.Rate) {
        if (!captureStarted || isEnding(STOP_KIND_PAUSE)) return
        val target = if (rate.isStop) {
            TrackingStateStore.PROFILE_STATIONARY
        } else {
            TrackingStateStore.PROFILE_MOVING
        }
        val lowPower = rate == StopSamplingPolicy.Rate.LOW_POWER
        val changesPower = lowPower != lowPowerStop
        lowPowerStop = lowPower
        if (target != currentProfile) {
            switchProfile(target, stationaryPolicy?.lastTransitionReason)
        } else if (changesPower) {
            noteCost()
            requestLocationUpdates(currentProfile)
        }
    }

    private fun switchProfile(profile: String, reason: String?) {
        if (!captureStarted || profile == currentProfile) return
        // A route being paused or stopped stays so on disk; another profile
        // would call it recording again.
        if (isEnding(STOP_KIND_PAUSE)) return
        processor.needs()
        val previousProfile = currentProfile
        currentProfile = profile
        noteCost()
        val exitedStationary = previousProfile == TrackingStateStore.PROFILE_STATIONARY &&
            profile == TrackingStateStore.PROFILE_MOVING
        // Journaled with the next fix; fixes captured before now keep the
        // previous profile.
        decisionInputs.onProfileSwitch(
            atElapsedNanos = SystemClock.elapsedRealtimeNanos(),
            atEpochMs = System.currentTimeMillis(),
            from = previousProfile,
            to = profile,
            reason = reason,
        )
        stepCounter.onProfileSwitch(exitedStationary)
        if (exitedStationary) scheduleStepCounterEvaluation()
        if (profile == TrackingStateStore.PROFILE_STATIONARY) {
            stationaryReferenceLocation = lastLocation?.let(::Location)
            stationaryDisplacementWindow.reset()
            stateStore.markState(
                TrackingStateStore.STATE_STATIONARY,
                profile,
                transitionReason = reason,
            )
        } else {
            stationaryReferenceLocation = null
            stillSince = null
            stationaryDisplacementWindow.reset()
            mainHandler.removeCallbacks(stationaryTransition)
            stateStore.markState(
                TrackingStateStore.STATE_TRACKING,
                profile,
                transitionReason = reason,
            )
        }
        stateStore.emitCurrentStatus()
        requestLocationUpdates(profile)
        if (exitedStationary) requestStationaryExitProbe()
        updateNotification(force = true)
        // The app hears of it and may upload what waits before a stop.
        processor.hold(ProcessorWork.READING, CaptureProcessor.HAND_OVER_MS)
    }

    private fun requestStationaryExitProbe() {
        if (!captureStarted || !access.hasForegroundLocation) return
        val token = stationaryExitProbeCoordinator.begin()
        val before = probeWork
        probeWork = processor.begin(ProcessorWork.PROBE)
        processor.end(before)
        stateStore.markStationaryExitProbeRequested()
        stateStore.emitCurrentStatus()
        // Some step counters went silent after this AP-waking request.
        stepCounter.onExitProbe()
        scheduleStepCounterEvaluation()

        // Deliver batched fixes before asking for a fresh one. A fresh fix
        // journaled ahead of older flushed fixes made Dart reject those as
        // non-monotonic. The probe starts when the flush completes, or after
        // a short wait if the flush is slow.
        val requestFreshFix = object : Runnable {
            private var requested = false

            override fun run() {
                if (requested) return
                requested = true
                // A newer probe may already own the wait slot.
                if (stationaryExitFlushWait === this) stationaryExitFlushWait = null
                requestFreshProbeFix(token)
            }
        }
        stationaryExitFlushWait?.let(mainHandler::removeCallbacks)
        stationaryExitFlushWait = requestFreshFix
        mainHandler.postDelayed(requestFreshFix, STATIONARY_EXIT_FLUSH_WAIT_MS)
        fusedLocationClient.flushLocations()
            .addOnSuccessListener {
                if (captureStarted) stateStore.markStationaryExitFlushOutcome("succeeded")
            }
            .addOnFailureListener { error ->
                if (captureStarted) {
                    stateStore.markStationaryExitFlushOutcome("failed")
                    stateStore.markLocationRequestFailure(
                        DiagnosticsMode.detail("Stationary-exit flush failed.", error),
                    )
                }
            }
            .addOnCompleteListener {
                mainHandler.removeCallbacks(requestFreshFix)
                requestFreshFix.run()
            }
    }

    /**
     * While a route records or waits: shutdown, battery, whatever withholds
     * location, and the activity readings that may not start the app.
     */
    private fun registerReceivers() {
        if (receiversRegistered) return
        val filter = IntentFilter().apply {
            addAction(Intent.ACTION_SHUTDOWN)
            addAction(ACTION_QUICKBOOT_POWEROFF)
            addAction(Intent.ACTION_BATTERY_LOW)
            addAction(Intent.ACTION_BATTERY_OKAY)
            addAction(LocationManager.MODE_CHANGED_ACTION)
            addAction(LocationManager.PROVIDERS_CHANGED_ACTION)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                // Battery Saver can stop location while the screen is off.
                addAction(PowerManager.ACTION_POWER_SAVE_MODE_CHANGED)
                addAction(Intent.ACTION_SCREEN_ON)
                addAction(Intent.ACTION_SCREEN_OFF)
            }
        }
        // System broadcasts only; nothing outside the app may send them here.
        ContextCompat.registerReceiver(this, systemReceiver, filter, ContextCompat.RECEIVER_NOT_EXPORTED)
        ActivityIntents.registerForReadings(this, readingReceiver)
        receiversRegistered = true
    }

    private fun unregisterReceivers() {
        if (!receiversRegistered) return
        receiversRegistered = false
        runCatching { unregisterReceiver(systemReceiver) }
        runCatching { unregisterReceiver(readingReceiver) }
    }

    private fun isBatteryLowNow(): Boolean {
        val status = registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED)) ?: return false
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            return status.getBooleanExtra(BatteryManager.EXTRA_BATTERY_LOW, false)
        }
        val level = status.getIntExtra(BatteryManager.EXTRA_LEVEL, -1)
        val scale = status.getIntExtra(BatteryManager.EXTRA_SCALE, -1)
        return level >= 0 && scale > 0 && level * 100 <= scale * LOW_BATTERY_PERCENT
    }

    private fun onBatteryLowChanged(low: Boolean) {
        if (!captureStarted || batteryLow == low) return
        batteryLow = low
        requestLocationUpdates(currentProfile)
    }

    /**
     * The device is shutting down. Waits until the journal has the fixes the
     * provider held back and the final steps are stored, so a dying phone loses
     * neither. Android allows a receiver only a few seconds here; both have
     * their own time limits.
     */
    private fun onDeviceShutdown(pending: BroadcastReceiver.PendingResult) {
        if (captureStarted || waitingForAccess) stateStore.markShutdownObserved()
        if (!captureStarted) {
            pending.finish()
            return
        }
        var partsLeft = 2
        val partDone = { if (--partsLeft == 0) pending.finish() }
        stepCounter.finalize { snapshot ->
            persistStepFinal(snapshot)
            partDone()
        }
        deliverHeldBackFixes(SHUTDOWN_FLUSH_WAIT_MS, partDone)
    }

    /**
     * `late` when a fix arrives behind a newer fix of the same capture
     * generation (out-of-order batch or flush delivery). Late fixes are still
     * journaled; the tag only explains why Dart rejects them as non-monotonic.
     * Provider callbacks arrive on the worker looper and probe fixes on the
     * main thread, hence the lock.
     */
    @Synchronized
    private fun deliveryOrder(generationId: String, elapsedRealtimeNanos: Long): String {
        if (generationId != deliveryHighWaterGeneration) {
            deliveryHighWaterGeneration = generationId
            deliveryHighWaterNanos = Long.MIN_VALUE
        }
        if (elapsedRealtimeNanos < deliveryHighWaterNanos) return "late"
        deliveryHighWaterNanos = elapsedRealtimeNanos
        return "inOrder"
    }

    /**
     * Requests one fresh, fine fix for [token]: never a cached location, and
     * bounded by the probe timeout. Not with `getCurrentLocation`: older Play
     * services (seen with 20.24 and 21.42) answer it and then go on with that
     * request at the full rate, also after it was cancelled.
     */
    private fun requestFreshProbeFix(token: Long) {
        if (!captureStarted) return
        if (!access.hasForegroundLocation) {
            completeStationaryExitProbe(token, "permission_unavailable")
            return
        }
        if (!stationaryExitProbeCoordinator.beginCurrentFixRequest(token)) return
        removeStationaryExitProbe()

        val timeout = Runnable {
            if (!stationaryExitProbeCoordinator.complete(token)) return@Runnable
            removeStationaryExitProbe()
            stationaryExitProbeTimeout = null
            stateStore.markStationaryExitProbeCompleted("timed_out")
            stateStore.emitCurrentStatus()
            processor.end(probeWork)
        }
        stationaryExitProbeTimeout?.let(mainHandler::removeCallbacks)
        stationaryExitProbeTimeout = timeout
        mainHandler.postDelayed(timeout, STATIONARY_EXIT_PROBE_TIMEOUT_MS)

        val probe = object : LocationCallback() {
            override fun onLocationResult(result: LocationResult) {
                // One that was already on its way when the probe ended.
                if (stationaryExitProbe !== this) return
                removeStationaryExitProbe()
                val location = result.lastLocation
                if (location == null || !location.hasPlace()) {
                    completeStationaryExitProbe(token, "no_fix")
                } else if (captureStarted) {
                    awake(ProcessorWork.READING) {
                        noteStepWatchdogFix(location)
                        handleLocation(location, CAPTURE_ORIGIN_EXIT_PROBE) {
                            completeStationaryExitProbe(token, "succeeded")
                        }
                        if (stationaryPolicyFedPerProviderFix) feedStationaryPolicyOnDelivery(location)
                    }
                }
            }
        }
        stationaryExitProbe = probe
        val request = LocationRequest.Builder(
            Priority.PRIORITY_HIGH_ACCURACY,
            TurnCaptureSampler.PROVIDER_INTERVAL_MS,
        )
            .setMaxUpdates(1)
            .setMaxUpdateAgeMillis(0)
            .setGranularity(Granularity.GRANULARITY_FINE)
            .setDurationMillis(STATIONARY_EXIT_PROBE_TIMEOUT_MS)
            .build()
        try {
            fusedLocationClient.requestLocationUpdates(request, probe, Looper.getMainLooper())
                .addOnFailureListener { error ->
                    stateStore.markLocationRequestFailure(
                        DiagnosticsMode.detail("Stationary-exit probe failed.", error),
                    )
                    completeStationaryExitProbe(token, "failed")
                }
        } catch (error: SecurityException) {
            stateStore.markLocationRequestFailure(
                DiagnosticsMode.detail("Stationary-exit probe permission failure.", error),
            )
            completeStationaryExitProbe(token, "permission_unavailable")
        }
    }

    private fun removeStationaryExitProbe() {
        stationaryExitProbe?.let(fusedLocationClient::removeLocationUpdates)
        stationaryExitProbe = null
    }

    private fun completeStationaryExitProbe(token: Long, outcome: String) {
        if (!stationaryExitProbeCoordinator.complete(token)) return
        stationaryExitProbeTimeout?.let(mainHandler::removeCallbacks)
        stationaryExitProbeTimeout = null
        stationaryExitFlushWait?.let(mainHandler::removeCallbacks)
        stationaryExitFlushWait = null
        removeStationaryExitProbe()
        stateStore.markStationaryExitProbeCompleted(outcome)
        stateStore.emitCurrentStatus()
        processor.end(probeWork, CaptureProcessor.HAND_OVER_MS)
    }

    /**
     * Records how capture ended. With a full disk the write fails, but the
     * state is already current in memory; the service must still leave the
     * foreground instead of crashing and being restarted into the same
     * failure.
     */
    private fun persistEnd(write: () -> Unit) {
        runCatching(write)
    }

    private fun failCapture(message: String) {
        if (deferredToMainThread { failCapture(message) }) return
        endUnasked { stateStore.fail(message) }
    }

    private fun interruptCapture(message: String) {
        if (deferredToMainThread { interruptCapture(message) }) return
        endUnasked { stateStore.interrupt(message) }
    }

    /** Ends capture although nobody asked for it, and tells the user so. */
    private fun endUnasked(persist: () -> Unit) {
        // Capture is already ending; the waiting stop decides how.
        if (isEnding(STOP_KIND_FAILURE)) return
        stopAfterFinalReadings(STOP_KIND_FAILURE) {
            val stoppedAt = recordedUntil().takeIf { stateStore.hadRecorded() }
            stopCapture()
            endService(persist)
            if (stoppedAt != null) RecordingAlert.stopped(this, stoppedAt)
        }
    }

    /** When recording stopped, for a route that ends now. */
    private fun recordedUntil(): Long =
        if (captureStarted) {
            System.currentTimeMillis()
        } else {
            stateStore.captureBlockedSince ?: lastSeenBefore ?: System.currentTimeMillis()
        }

    /** Ends the service after its capture; [persist] records how the route ended. */
    private fun endService(persist: () -> Unit) {
        persistEnd(persist)
        CaptureWatchdog.cancel(this, stateStore)
        stateStore.emitCurrentStatus()
        closeService()
    }

    /**
     * Failures found on the provider thread end capture on the main thread,
     * which owns the stop path; [action] runs there only if the same capture
     * generation is still running. False when already on the main thread.
     */
    private fun deferredToMainThread(action: () -> Unit): Boolean {
        if (Looper.myLooper() == Looper.getMainLooper()) return false
        val failed = recording
        mainHandler.post { if (captureStarted && recording === failed) action() }
        return true
    }

    private fun removeForegroundNotification() {
        showsNotification = false
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            stopForeground(STOP_FOREGROUND_REMOVE)
        } else {
            @Suppress("DEPRECATION")
            stopForeground(true)
        }
        // Android does not remove the one of a service it had taken out of the
        // foreground itself.
        (getSystemService(NOTIFICATION_SERVICE) as NotificationManager).cancel(NOTIFICATION_ID)
    }

    /**
     * Android asks for a promotion soon after every service start, and forgets
     * about it while the service is in the foreground. Asking again would be
     * refused from Android 14 on while the app may not use the location, so
     * the notification is only updated then.
     */
    private fun ensureForeground() {
        createNotificationChannel()
        if (isInForeground()) {
            // The one of the process before this, too: Android shows it again
            // when it restarts the service.
            showsNotification = true
            updateNotification(force = true)
            return
        }
        val notification = buildNotification()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            startForeground(
                NOTIFICATION_ID,
                notification,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_LOCATION,
            )
        } else {
            startForeground(NOTIFICATION_ID, notification)
        }
        showsNotification = true
    }

    /**
     * What Android says, not what the service last asked for: with the battery
     * setting "Restricted" it takes the running service out of the foreground
     * when the user leaves the app, and ends an app that does not answer the
     * next start with a promotion. Before Android 14 the answer is not
     * reliable, and a promotion never depends on the permission.
     */
    private fun isInForeground(): Boolean =
        Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE &&
            foregroundServiceType and ServiceInfo.FOREGROUND_SERVICE_TYPE_LOCATION != 0

    private fun updateNotification(force: Boolean, pointTimestamp: Long? = null) {
        if (!showsNotification) return
        val now = System.currentTimeMillis()
        if (!force && now - lastNotificationUpdateAt < NOTIFICATION_UPDATE_INTERVAL_MS) return
        lastNotificationUpdateAt = now
        val manager = getSystemService(NOTIFICATION_SERVICE) as NotificationManager
        manager.notify(NOTIFICATION_ID, buildNotification(pointTimestamp))
    }

    /** [waitsFor] is the [CaptureBlocker] the route waits for, or null. */
    private fun notificationText(waitsFor: String?, pointTimestamp: Long?): String = when {
        waitsFor == CaptureBlocker.LOCATION_SERVICES_DISABLED ->
            getString(R.string.flutter_background_location_waiting_location_off)
        waitsFor == CaptureBlocker.PRECISE_LOCATION_REQUIRED ->
            getString(R.string.flutter_background_location_waiting_precise)
        waitsFor != null -> getString(R.string.flutter_background_location_waiting_permission)
        captureStarted && access.batterySaverStopsLocation ->
            getString(R.string.flutter_background_location_battery_saver)
        else -> recordingText(pointTimestamp)
    }

    private fun recordingText(pointTimestamp: Long?): String {
        val suffix = when (currentProfile) {
            TrackingStateStore.PROFILE_STATIONARY -> " · Stationary battery mode"
            TrackingStateStore.PROFILE_MOVING -> " · Moving"
            else -> ""
        }
        val timeSuffix = pointTimestamp?.let {
            " · Updated ${android.text.format.DateFormat.format("HH:mm", it)}"
        }.orEmpty()
        return "${configuration.notificationText}$suffix$timeSuffix"
    }

    /** Where a tap leads: to the setting the route waits for, else to the app. */
    private fun notificationTarget(waitsFor: String?): PendingIntent? {
        val settings = when (waitsFor) {
            null -> return RecordingAlert.openApp(this, REQUEST_OPEN_APP)
            CaptureBlocker.LOCATION_SERVICES_DISABLED ->
                Intent(Settings.ACTION_LOCATION_SOURCE_SETTINGS)
            else -> Intent(
                Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                Uri.parse("package:$packageName"),
            )
        }
        return PendingIntent.getActivity(
            this,
            REQUEST_OPEN_SETTINGS,
            settings.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
    }

    private fun createNotificationChannel() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val manager = getSystemService(NOTIFICATION_SERVICE) as NotificationManager
        val channel = NotificationChannel(
            configuration.notificationChannelId,
            configuration.notificationChannelName,
            NotificationManager.IMPORTANCE_LOW,
        ).apply {
            description = configuration.notificationChannelDescription
            setShowBadge(false)
        }
        manager.createNotificationChannel(channel)
    }

    private fun buildNotification(pointTimestamp: Long? = null): android.app.Notification {
        val waitsFor = if (waitingForAccess) stateStore.captureBlocker else null
        val title = if (waitsFor == null) {
            configuration.notificationTitle
        } else {
            getString(R.string.flutter_background_location_waiting_title)
        }
        val text = notificationText(waitsFor, pointTimestamp)
        val pauseIntent = PendingIntent.getService(
            this,
            REQUEST_PAUSE,
            Intent(this, LocationTrackingService::class.java).apply {
                action = ACTION_PAUSE
                putExtra(EXTRA_COMMAND_SOURCE, COMMAND_SOURCE_NOTIFICATION)
                putExtra(EXTRA_ACTION_REASON, "notification_paused")
            },
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val stopIntent = PendingIntent.getService(
            this,
            REQUEST_STOP,
            Intent(this, LocationTrackingService::class.java).apply {
                action = ACTION_STOP
                putExtra(EXTRA_COMMAND_SOURCE, COMMAND_SOURCE_NOTIFICATION)
                putExtra(EXTRA_ACTION_REASON, "notification_stopped")
                putExtra(EXTRA_STOP_REASON, "notification_stopped")
            },
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        // Stop ends a route for good, so a locked phone asks for the unlock
        // first (Android 12 and later). A pause is taken back with one tap.
        val stop = NotificationCompat.Action.Builder(
            R.drawable.ic_location_tracking,
            configuration.notificationStopLabel ?: getString(
                if (configuration.notificationStopEndsDay) {
                    R.string.flutter_background_location_end_day
                } else {
                    R.string.flutter_background_location_finish
                },
            ),
            stopIntent,
        ).setAuthenticationRequired(true).build()

        return NotificationCompat.Builder(this, configuration.notificationChannelId)
            .setSmallIcon(
                if (waitsFor == null) {
                    R.drawable.ic_location_tracking
                } else {
                    R.drawable.ic_location_tracking_off
                },
            )
            .setContentTitle(title)
            .setContentText(text)
            .setStyle(NotificationCompat.BigTextStyle().bigText(text))
            .setCategory(NotificationCompat.CATEGORY_SERVICE)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setVisibility(NotificationCompat.VISIBILITY_PRIVATE)
            .addAction(
                R.drawable.ic_location_tracking,
                configuration.notificationPauseLabel,
                pauseIntent,
            )
            .addAction(stop)
            .setContentIntent(notificationTarget(waitsFor))
            .build()
    }

    private fun removeCurrentActivityUpdates(clearGeneration: Boolean) {
        val pendingIntent = currentActivityPendingIntent
        if (pendingIntent != null) {
            runCatching { activityRecognitionClient.removeActivityUpdates(pendingIntent) }
            pendingIntent.cancel()
            currentActivityPendingIntent = null
        } else if (::stateStore.isInitialized) {
            val trackId = stateStore.activeTrackId
            val generation = stateStore.activityRecognitionGeneration
            if (trackId != null && generation != null) {
                runCatching {
                    activityRecognitionClient.removeActivityUpdates(
                        ActivityIntents.updates(this, trackId, generation),
                    )
                }
                runCatching {
                    activityRecognitionClient.removeActivityTransitionUpdates(
                        ActivityIntents.transitions(this, trackId, generation),
                    )
                }
            }
        }
        val transitionPendingIntent = currentActivityTransitionPendingIntent
        if (transitionPendingIntent != null) {
            runCatching {
                activityRecognitionClient.removeActivityTransitionUpdates(
                    transitionPendingIntent,
                )
            }
            transitionPendingIntent.cancel()
            currentActivityTransitionPendingIntent = null
        }
        if (clearGeneration && ::stateStore.isInitialized) {
            runCatching { stateStore.clearActivityRecognitionGeneration() }
        }
    }

    private fun requestActivityTransitionUpdates(trackId: String, generation: Long) {
        val activities = intArrayOf(
            DetectedActivity.STILL,
            DetectedActivity.WALKING,
            DetectedActivity.RUNNING,
            DetectedActivity.ON_BICYCLE,
            DetectedActivity.IN_VEHICLE,
        )
        val transitions = activities.flatMap { activityType ->
            listOf(
                ActivityTransition.Builder()
                    .setActivityType(activityType)
                    .setActivityTransition(ActivityTransition.ACTIVITY_TRANSITION_ENTER)
                    .build(),
                ActivityTransition.Builder()
                    .setActivityType(activityType)
                    .setActivityTransition(ActivityTransition.ACTIVITY_TRANSITION_EXIT)
                    .build(),
            )
        }
        val pendingIntent = ActivityIntents.transitions(this, trackId, generation)
        currentActivityTransitionPendingIntent = pendingIntent
        activityRecognitionClient.requestActivityTransitionUpdates(
            ActivityTransitionRequest(transitions),
            pendingIntent,
        ).addOnFailureListener {
            if (currentActivityTransitionPendingIntent == pendingIntent) {
                currentActivityTransitionPendingIntent = null
                pendingIntent.cancel()
            }
        }
    }

    private fun hasActivityRecognitionPermission(): Boolean =
        Build.VERSION.SDK_INT < Build.VERSION_CODES.Q ||
            ContextCompat.checkSelfPermission(this, Manifest.permission.ACTIVITY_RECOGNITION) ==
            PackageManager.PERMISSION_GRANTED

    /**
     * Counts the capture generation's steps when the device has a step
     * counter and, from Android 10, activity recognition is granted. Called
     * again with every access review, which retries a failed registration.
     */
    private fun startStepCounter() {
        val generationId = recording?.session?.generationId ?: return
        if (hasActivityRecognitionPermission()) {
            stepCounter.start(generationId, configuration.movingConfidenceThreshold)
        }
    }

    /**
     * Flushes the step counter as a liveness probe, lets its watchdog compare
     * it with the motion evidence, and checkpoints the generation's steps so
     * a process death leaves them behind.
     */
    private fun evaluateStepCounter() {
        stepCounterDueMs = null
        val recording = recording ?: return
        if (!stepCounter.isCounting(recording.session.generationId)) return
        val work = processor.begin(ProcessorWork.UPKEEP)
        stepCounter.evaluate(flushFirst = FLUSH_STEPS_ON_HEARTBEAT) { snapshot ->
            processor.end(work)
            if (this.recording === recording &&
                snapshot.generationId == recording.session.generationId &&
                snapshot.generationId != stepFinalPersistedFor
            ) {
                stateStore.checkpointSteps(snapshot, recording.trackId)
            }
        }
    }

    /** Checks the step counter again 60 s after a stationary exit or exit probe. */
    private fun scheduleStepCounterEvaluation() {
        stepCounterDueMs = SystemClock.elapsedRealtime() + STEP_COUNTER_EVALUATION_DELAY_MS
        mainHandler.removeCallbacks(stepCounterEvaluation)
        mainHandler.postDelayed(stepCounterEvaluation, STEP_COUNTER_EVALUATION_DELAY_MS)
    }

    /** Device state for step-counter diagnostics; read on the worker thread. */
    private fun stepCounterEnvironment(): StepCounterEnvironment {
        val power = getSystemService(POWER_SERVICE) as PowerManager
        return StepCounterEnvironment(
            wakeLockHeld = processor.isHeld,
            screenOn = power.isInteractive,
            deviceIdle = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                power.isDeviceIdleMode
            } else {
                null
            },
            standbyBucket = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                (getSystemService(USAGE_STATS_SERVICE) as? UsageStatsManager)?.appStandbyBucket
            } else {
                null
            },
        )
    }

    private fun hasHighConfidenceStillActivity(): Boolean {
        val activity = latestActivity
        val type = activity?.get("type") as? String
        val confidence = (activity?.get("confidence") as? Number)?.toInt() ?: 0
        return type == "stationary" &&
            confidence >= configuration.stationaryConfidenceThreshold
    }

    private fun recentStationaryBaseline(now: Long): StationaryGpsFix? {
        val location = lastLocation ?: return null
        val observedAt = lastLocationObservedAt ?: return null
        val freshnessWindow = configuration.movingIntervalMs
            .coerceAtMost(Long.MAX_VALUE / 2L)
            .times(2L)
            .coerceAtLeast(MINIMUM_BASELINE_FRESHNESS_MS)
        if (now < observedAt || now - observedAt > freshnessWindow) return null
        return StationaryGpsFix(
            location.latitude,
            location.longitude,
            now,
            location.accuracy.toDouble().coerceAtLeast(0.0),
        )
    }

    /**
     * The motion-policy-2 clock (REL-05 B10): elapsed realtime. The policy
     * used to compare the device wall clock (its own now), GPS time (fixes)
     * and reading times with each other, so a skewed or jumping device clock
     * moved its windows. Journaled and emitted times stay wall clock.
     */
    private fun policyNowMs(): Long = SystemClock.elapsedRealtime()

    /** A wall-clock reading time on the policy clock, by its age now. */
    private fun policyTimeOfWallMs(wallMs: Long): Long =
        SystemClock.elapsedRealtime() - (System.currentTimeMillis() - wallMs)

    private fun policyTimeOf(location: Location): Long {
        val nanos = location.elapsedRealtimeNanos
        return if (nanos > 0L) nanos / 1_000_000L else policyTimeOfWallMs(location.time)
    }

    private fun tryEnterStationaryProfile() {
        stationaryPolicy?.let {
            applyStationaryPolicy(it.evaluate(policyNowMs()))
            return
        }
        val beganAt = stillSince ?: return
        if (!captureStarted || currentProfile != TrackingStateStore.PROFILE_MOVING) return
        if (configuration.captureIntent != "adaptive") return
        if (!hasHighConfidenceStillActivity()) return
        if (configuration.motionFusionMode == "enhancedSensorFusion") {
            val evidence = TrackingEventBus.lastMotionEvidence ?: return
            val observedAt = (evidence["observedAt"] as? Number)?.toLong() ?: return
            val age = (System.currentTimeMillis() - observedAt).coerceAtLeast(0L)
            if (evidence["state"] != "stationary" ||
                age > configuration.motionEvidenceFreshnessMs
            ) {
                return
            }
        }
        if (System.currentTimeMillis() - beganAt < configuration.stationaryTimeoutMs) return
        if (!stationaryDisplacementWindow.hasLowDisplacement(
                configuration.stationaryTimeoutMs,
                configuration.stationaryProbeDisplacementMeters,
            )
        ) {
            return
        }
        switchProfile(TrackingStateStore.PROFILE_STATIONARY, PROFILE_REASON_LEGACY_POLICY)
    }

    private fun recordNotificationActionIfNeeded(
        intent: Intent,
        action: String,
        fallbackReason: String,
    ) {
        if (intent.getStringExtra(EXTRA_COMMAND_SOURCE) != COMMAND_SOURCE_NOTIFICATION) return
        val trackId = stateStore.activeTrackId ?: return
        val reason = intent.getStringExtra(EXTRA_ACTION_REASON) ?: fallbackReason
        stateStore.recordPendingUserAction(trackId, action, reason)
    }

    /** The route and capture generation being recorded. */
    private class Recording(val trackId: String, val session: CaptureSessionEvidence)

    /** A stop path of [kind] waiting for the last readings. */
    private class PendingStop(val kind: Int, val stop: () -> Unit)

    companion object {
        internal const val ACTION_START =
            "com.samir.flutter_background_location.action.START"
        internal const val ACTION_RESUME =
            "com.samir.flutter_background_location.action.RESUME"
        internal const val ACTION_PAUSE =
            "com.samir.flutter_background_location.action.PAUSE"
        internal const val ACTION_STOP =
            "com.samir.flutter_background_location.action.STOP"
        internal const val ACTION_RESTORE =
            "com.samir.flutter_background_location.action.RESTORE"
        internal const val ACTION_UPDATE_CONFIG =
            "com.samir.flutter_background_location.action.UPDATE_CONFIG"
        internal const val ACTION_ACTIVITY_UPDATE =
            "com.samir.flutter_background_location.action.ACTIVITY_UPDATE"

        internal const val EXTRA_TRACK_ID = "track_id"
        internal const val EXTRA_CONFIGURATION = "tracking_configuration"
        internal const val EXTRA_STOP_REASON = "stop_reason"
        internal const val EXTRA_COMMAND_SOURCE = "command_source"
        internal const val EXTRA_ACTION_REASON = "action_reason"
        internal const val EXTRA_ACTIVITY_TYPE = "activity_type"
        internal const val EXTRA_ACTIVITY_CONFIDENCE = "activity_confidence"
        internal const val EXTRA_ACTIVITY_TIMESTAMP = "activity_timestamp"
        internal const val EXTRA_ACTIVITY_GENERATION = "activity_generation"
        internal const val EXTRA_ACTIVITY_PROBABILITIES = "activity_probabilities"
        internal const val EXTRA_ACTIVITY_SOURCE = "activity_source"
        internal const val EXTRA_ACTIVITY_EPISODE_STARTED_AT = "activity_episode_started_at"

        private const val NOTIFICATION_ID = 45_001
        private const val REQUEST_OPEN_APP = 45_001
        private const val REQUEST_PAUSE = 45_002
        private const val REQUEST_STOP = 45_003
        private const val REQUEST_OPEN_SETTINGS = 45_007
        private const val NOTIFICATION_UPDATE_INTERVAL_MS = 60_000L
        private const val SERVICE_HEARTBEAT_INTERVAL_MS = 60_000L
        private const val ACCESS_REVIEW_INTERVAL_MS = 60_000L
        private const val WAITING_ACCESS_REVIEW_INTERVAL_MS = 15_000L
        private const val MINIMUM_BASELINE_FRESHNESS_MS = 30_000L
        private const val STATIONARY_EXIT_PROBE_TIMEOUT_MS = 15_000L
        private const val STATIONARY_EXIT_FLUSH_WAIT_MS = 2_000L
        private const val SHUTDOWN_FLUSH_WAIT_MS = 4_000L
        private const val REQUEST_FLUSH_WAIT_MS = 2_000L

        // With the final steps, below the 5 s the app waits for a stop.
        private const val HELD_BACK_FIXES_WAIT_MS = 3_000L

        // Shorter than it takes to read on the screen that the route waits.
        private const val UNREAD_WAIT_MS = 5_000L

        // Flushed fixes come within milliseconds of the flush's answer. Where
        // there is no GPS every pause takes this much longer.
        private const val DELIVERY_WAIT_MS = 500L
        private const val DELIVERY_LOOK_MS = 50L
        private const val FIX_STATUS_LIVENESS_INTERVAL_MS = 10_000L
        private const val STEP_COUNTER_EVALUATION_DELAY_MS = 60_000L
        private const val STOP_AWAITED_AGAIN_MS = 5L * 60_000L

        // Kill switch for the heartbeat's step-counter flush (a liveness probe).
        private const val FLUSH_STEPS_ON_HEARTBEAT = true

        // Stop paths by rank: a waiting stop is replaced only by a higher one.
        private const val STOP_KIND_WAIT = 0
        private const val STOP_KIND_FAILURE = 1
        private const val STOP_KIND_PAUSE = 2
        private const val STOP_KIND_STOP = 3
        private const val LOW_BATTERY_PERCENT = 15
        // Fast-boot power-off on some OEM builds instead of ACTION_SHUTDOWN.
        private const val ACTION_QUICKBOOT_POWEROFF = "android.intent.action.QUICKBOOT_POWEROFF"
        private const val CAPTURE_ORIGIN_PROVIDER_STREAM = "providerStream"
        private const val CAPTURE_ORIGIN_EXIT_PROBE = "exitProbe"
        private const val CAPTURE_ORIGIN_FINAL_FIX = "finalFix"

        // Profile changes outside motion policy 2, reported in status.
        private const val PROFILE_REASON_LEGACY_POLICY = "legacy_policy"
        private const val PROFILE_REASON_CONFIGURATION_UPDATE = "configuration_update"
        private const val COMMAND_SOURCE_NOTIFICATION = "notification"
        private const val MOVING_EVIDENCE_REQUIRED = 2
        private val MOVING_ACTIVITY_TYPES = setOf("walking", "running", "cycling", "automotive")

        @Volatile
        internal var isServiceAliveNow: Boolean = false

        @Volatile
        internal var isCaptureAliveNow: Boolean = false

        /** The running service, for in-process activity hand-off. */
        @Volatile
        internal var liveService: LocationTrackingService? = null
            private set

        /** Steps of capture generation [generationId]; null when not counted. */
        internal fun stepCount(generationId: String?): Long? =
            liveService?.takeIf { it.captureStarted }?.stepCounter?.steps(generationId)

        /** The `stepCoverage` map of live generation [generationId]; null when not capturing. */
        internal fun stepCoverage(generationId: String?): Map<String, Any?>? =
            liveService?.takeIf { it.captureStarted }?.stepCounter?.coverage(generationId)?.toMap()

        /**
         * Delivers the step counter's batched readings, then runs [then] on
         * the main thread, so a status read before a pause has every step.
         */
        internal fun flushStepCount(then: () -> Unit) {
            val counter = liveService?.takeIf { it.captureStarted }?.stepCounter
            if (counter == null) then() else counter.flush(then)
        }

        /** The user sees the app again. */
        internal fun onAppShown() {
            liveService?.takeIf { it.captureStarted }?.onShown()
        }

        /** The user left the app's last screen. */
        internal fun onAppHidden() {
            liveService?.takeIf { it.waitingForAccess }?.onHidden()
        }

        /** The [CaptureWatchdog]'s check, [lateMs] after its time, for the running service. */
        internal fun onCheck(lateMs: Long?) {
            liveService?.onCheck(lateMs)
        }

        /**
         * Keeps the phone awake for one batch the app uploads while a route
         * records; the answer goes to [endUpload]. Null when nothing records:
         * the app is on its own then, as before.
         */
        internal fun beginUpload(): CaptureProcessor.Token? =
            liveService?.takeIf { it.captureStarted }?.processor?.begin(ProcessorWork.UPLOAD)

        internal fun endUpload(work: CaptureProcessor.Token) {
            liveService?.processor?.end(work)
        }

        /**
         * Forgets the days the meter counted, in a service that runs and in
         * what is stored; false when the phone could not write that down.
         */
        internal fun forgetRecordingDays(context: Context): Boolean {
            val service = liveService
            if (service != null && service::meter.isInitialized) return service.meter.clear()
            return CaptureMeter.forget(
                context.applicationContext.getSharedPreferences(
                    CaptureMeter.PREFERENCES_NAME,
                    Context.MODE_PRIVATE,
                ),
            )
        }

        /** What the phone allows may have changed, as after a permission dialog. */
        internal fun reviewAccess() {
            val service = liveService ?: return
            service.mainHandler.post { service.reviewAccess() }
        }

        /**
         * Hands [intent] to a service that records or waits, when Android
         * refuses to start it with one. False when there is none.
         */
        internal fun deliver(intent: Intent): Boolean {
            val service = liveService?.takeIf { it.hasLiveRoute() } ?: return false
            service.onStartCommand(intent, 0, 0)
            return true
        }
    }
}
