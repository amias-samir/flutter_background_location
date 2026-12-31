package com.samir.flutter_background_location

import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.net.Uri
import android.os.Build
import android.os.SystemClock
import androidx.core.content.ContextCompat
import com.google.android.gms.location.ActivityRecognitionResult
import com.google.android.gms.location.ActivityTransition
import com.google.android.gms.location.ActivityTransitionResult
import com.google.android.gms.location.DetectedActivity
import org.json.JSONObject

internal object ActivityMapper {
    fun normalizedType(activityType: Int): String = when (activityType) {
        DetectedActivity.STILL -> "stationary"
        DetectedActivity.WALKING, DetectedActivity.ON_FOOT -> "walking"
        DetectedActivity.RUNNING -> "running"
        DetectedActivity.ON_BICYCLE -> "cycling"
        DetectedActivity.IN_VEHICLE -> "automotive"
        else -> "unknown"
    }

    fun rawType(activityType: Int): String = when (activityType) {
        DetectedActivity.IN_VEHICLE -> "inVehicle"
        DetectedActivity.ON_BICYCLE -> "onBicycle"
        DetectedActivity.ON_FOOT -> "onFoot"
        DetectedActivity.STILL -> "still"
        DetectedActivity.UNKNOWN -> "unknown"
        DetectedActivity.TILTING -> "tilting"
        DetectedActivity.WALKING -> "walking"
        DetectedActivity.RUNNING -> "running"
        else -> "unknown"
    }

    fun event(activityType: Int, confidence: Int, timestamp: Long): Map<String, Any?> {
        val type = normalizedType(activityType)
        return linkedMapOf(
            "type" to type,
            "rawType" to rawType(activityType),
            "confidence" to confidence.coerceIn(0, 100),
            "timestamp" to timestamp,
            "isStationary" to (type == "stationary"),
            "isWalking" to (type == "walking"),
            "isRunning" to (type == "running"),
            "isCycling" to (type == "cycling"),
            "isAutomotive" to (type == "automotive"),
        )
    }
}

/** The intents Play services answers with the activity readings of a generation. */
internal object ActivityIntents {
    private const val REQUEST_UPDATES = 45_004
    private const val REQUEST_TRANSITIONS = 55_004
    private const val REQUEST_CODE_SPAN = 10_000L
    private const val SCHEME = "flutter-background-location"

    fun updates(context: Context, trackId: String, generation: Long): PendingIntent =
        checkNotNull(
            intent(context, false, generation, PendingIntent.FLAG_UPDATE_CURRENT, trackId),
        )

    fun transitions(context: Context, trackId: String, generation: Long): PendingIntent =
        checkNotNull(
            intent(context, true, generation, PendingIntent.FLAG_UPDATE_CURRENT, trackId),
        )

    /**
     * For the periodic readings that may not start the app's process. Whether
     * they may can change while a route is recorded, so the service always
     * listens for them.
     */
    fun registerForReadings(context: Context, receiver: ActivityRecognitionReceiver) {
        val filter = IntentFilter(ActivityRecognitionReceiver.ACTION_ACTIVITY_RECOGNITION)
        filter.addDataScheme(SCHEME)
        ContextCompat.registerReceiver(
            context,
            receiver,
            filter,
            ContextCompat.RECEIVER_NOT_EXPORTED,
        )
    }

    /**
     * Ends the readings of a generation nobody records any more, as after its
     * process died; Play services would go on sending them until the phone
     * restarts. Also those that version 1.0.0 asked for, which start the app
     * on every phone.
     */
    fun cancel(context: Context, generation: Long) {
        for (transitions in listOf(false, true)) {
            for (startsApp in listOf(false, true)) {
                intent(
                    context,
                    transitions,
                    generation,
                    PendingIntent.FLAG_NO_CREATE,
                    startsApp = startsApp,
                )?.cancel()
            }
        }
    }

    private fun intent(
        context: Context,
        transitions: Boolean,
        generation: Long,
        flag: Int,
        trackId: String? = null,
        startsApp: Boolean = transitions ||
            TrackingServiceLifecycle.readingMayStartApp(
                Build.VERSION.SDK_INT,
                TrackingStateStore.isBatteryOptimizationIgnored(context),
            ),
    ): PendingIntent? {
        val requestCode = if (transitions) REQUEST_TRANSITIONS else REQUEST_UPDATES
        val path = if (transitions) "activity-transition" else "activity"
        val target = if (startsApp) {
            Intent(context, ActivityRecognitionReceiver::class.java)
        } else {
            // Reaches only what the running service registers.
            Intent().setPackage(context.packageName)
        }
        return PendingIntent.getBroadcast(
            context,
            (requestCode + generation % REQUEST_CODE_SPAN).toInt(),
            target.apply {
                action = if (transitions) {
                    ActivityRecognitionReceiver.ACTION_ACTIVITY_TRANSITION
                } else {
                    ActivityRecognitionReceiver.ACTION_ACTIVITY_RECOGNITION
                }
                data = Uri.parse("$SCHEME://$path/$generation")
                putExtra(LocationTrackingService.EXTRA_TRACK_ID, trackId)
                putExtra(LocationTrackingService.EXTRA_ACTIVITY_GENERATION, generation)
            },
            // Play services adds the reading to the intent.
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                flag or PendingIntent.FLAG_MUTABLE
            } else {
                flag
            },
        )
    }
}

/**
 * Receives transitions and the periodic readings that may start the app's
 * process ([TrackingServiceLifecycle.readingMayStartApp]). The running service
 * registers a second one for the others.
 */
class ActivityRecognitionReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action == ACTION_ACTIVITY_TRANSITION &&
            ActivityTransitionResult.hasResult(intent)
        ) {
            deliverTransition(context, intent)
            return
        }
        if (intent.action != ACTION_ACTIVITY_RECOGNITION ||
            !ActivityRecognitionResult.hasResult(intent)) return

        val result = ActivityRecognitionResult.extractResult(intent) ?: return
        val activity = result.mostProbableActivity
        val probabilities = linkedMapOf<String, Int>()
        result.probableActivities.forEach { probable ->
            val rawType = ActivityMapper.rawType(probable.type)
            probabilities[rawType] = maxOf(
                probabilities[rawType] ?: 0,
                probable.confidence.coerceIn(0, 100),
            )
        }
        val store = TrackingStateStore(context)
        val trackId = intent.getStringExtra(LocationTrackingService.EXTRA_TRACK_ID)
        val generation = intent.getLongExtra(
            LocationTrackingService.EXTRA_ACTIVITY_GENERATION,
            0L,
        )
        if (!store.acceptsActivityRecognitionEvent(trackId, generation)) {
            ActivityIntents.cancel(context, generation)
            return
        }

        deliver(
            context = context,
            trackId = trackId,
            generation = generation,
            store = store,
            activityType = activity.type,
            confidence = activity.confidence,
            timestamp = result.time.takeIf { it > 0L } ?: System.currentTimeMillis(),
            probabilitiesJson = JSONObject(probabilities as Map<*, *>).toString(),
            source = "android_activity_recognition",
            episodeStartedAt = null,
        )
    }

    /**
     * Delivers every transition of one result, oldest first. A transition is
     * observed when it is delivered, so its freshness is measured from
     * receipt; the transition time is kept as `episodeStartedAt`. Reporting
     * the transition time itself made a late ENTER look stale and lose to the
     * newest periodic sample.
     */
    private fun deliverTransition(context: Context, intent: Intent) {
        val result = ActivityTransitionResult.extractResult(intent) ?: return
        if (result.transitionEvents.isEmpty()) return
        val store = TrackingStateStore(context)
        val trackId = intent.getStringExtra(LocationTrackingService.EXTRA_TRACK_ID)
        val generation = intent.getLongExtra(
            LocationTrackingService.EXTRA_ACTIVITY_GENERATION,
            0L,
        )
        if (!store.acceptsActivityRecognitionEvent(trackId, generation)) {
            ActivityIntents.cancel(context, generation)
            return
        }
        val receivedAt = System.currentTimeMillis()
        val nowElapsedNanos = SystemClock.elapsedRealtimeNanos()
        for (event in result.transitionEvents.sortedBy { it.elapsedRealTimeNanos }) {
            val elapsedAgeNanos = (nowElapsedNanos - event.elapsedRealTimeNanos).coerceAtLeast(0L)
            val isEnter = event.transitionType == ActivityTransition.ACTIVITY_TRANSITION_ENTER
            deliver(
                context = context,
                trackId = trackId,
                generation = generation,
                store = store,
                activityType = event.activityType,
                confidence = if (isEnter) 100 else 0,
                timestamp = receivedAt,
                probabilitiesJson = null,
                source = "android_activity_transition",
                episodeStartedAt = receivedAt - elapsedAgeNanos / 1_000_000L,
            )
        }
    }

    /**
     * Hands a result to the running service in process; starts the service
     * only when capture is not running. Not after the user stopped the app:
     * only they continue the route then.
     */
    private fun deliver(
        context: Context,
        trackId: String?,
        generation: Long,
        store: TrackingStateStore,
        activityType: Int,
        confidence: Int,
        timestamp: Long,
        probabilitiesJson: String?,
        source: String,
        episodeStartedAt: Long?,
    ) {
        val handled = LocationTrackingService.liveService?.deliverActivityInProcess(
            trackId = trackId,
            generation = generation,
            activityType = activityType,
            confidence = confidence,
            timestamp = timestamp,
            probabilitiesJson = probabilitiesJson,
            source = source,
            episodeStartedAt = episodeStartedAt,
        ) == true
        if (handled) return
        if (!LocationTrackingService.isServiceAliveNow && ProcessExits.stoppedByUser(context, store)) {
            // Of several transitions in one result, only the first tells.
            if (store.acceptsActivityRecognitionEvent(trackId, generation)) {
                CaptureRestart.leaveToUser(context, store, CaptureRestart.STOPPED_WITH_APP)
            }
            return
        }
        val serviceIntent = Intent(context, LocationTrackingService::class.java).apply {
            action = LocationTrackingService.ACTION_ACTIVITY_UPDATE
            putExtra(LocationTrackingService.EXTRA_TRACK_ID, trackId)
            putExtra(LocationTrackingService.EXTRA_ACTIVITY_GENERATION, generation)
            putExtra(LocationTrackingService.EXTRA_ACTIVITY_TYPE, activityType)
            putExtra(LocationTrackingService.EXTRA_ACTIVITY_CONFIDENCE, confidence)
            putExtra(LocationTrackingService.EXTRA_ACTIVITY_TIMESTAMP, timestamp)
            putExtra(LocationTrackingService.EXTRA_ACTIVITY_SOURCE, source)
            probabilitiesJson?.let {
                putExtra(LocationTrackingService.EXTRA_ACTIVITY_PROBABILITIES, it)
            }
            episodeStartedAt?.let {
                putExtra(LocationTrackingService.EXTRA_ACTIVITY_EPISODE_STARTED_AT, it)
            }
        }
        runCatching { ContextCompat.startForegroundService(context, serviceIntent) }
    }

    companion object {
        const val ACTION_ACTIVITY_RECOGNITION =
            "com.samir.flutter_background_location.ACTIVITY_RECOGNITION"
        const val ACTION_ACTIVITY_TRANSITION =
            "com.samir.flutter_background_location.ACTIVITY_TRANSITION"
    }
}
