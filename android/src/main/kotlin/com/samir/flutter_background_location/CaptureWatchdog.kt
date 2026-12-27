package com.samir.flutter_background_location

import android.app.AlarmManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.SystemClock

/**
 * Looks 15 minutes after the last sign of life whether a route that should be
 * recording still is. Android restarts a service it killed when and if it
 * wants to, and tells nobody when it doesn't. The running service moves the
 * check ahead every minute the processor is awake: on some phones one that woke
 * the app while Android waits before its restart would cancel it, as
 * [TrackingServiceLifecycle.readingMayStartApp] explains.
 *
 * While the phone sleeps the check is also the clock of the running service
 * ([CaptureProcessor]), which looks after a silent provider then.
 */
internal object CaptureWatchdog {
    const val INTERVAL_MS = 15L * 60L * 1_000L

    /** While moving, when a silent provider loses the route. */
    const val MOVING_INTERVAL_MS = 5L * 60L * 1_000L
    private const val REQUEST_CHECK = 45_005

    // When the waiting check is due, as far as this process knows.
    private var dueAtMs: Long? = null

    /** The next check; replaces a check already waiting. */
    fun arm(context: Context, intervalMs: Long = INTERVAL_MS) {
        val alarms = context.getSystemService(Context.ALARM_SERVICE) as? AlarmManager ?: return
        val at = SystemClock.elapsedRealtime() + intervalMs
        dueAtMs = at
        // Android refuses alarms of an app that has too many.
        runCatching {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                alarms.setAndAllowWhileIdle(
                    AlarmManager.ELAPSED_REALTIME_WAKEUP,
                    at,
                    check(context),
                )
            } else {
                alarms.set(AlarmManager.ELAPSED_REALTIME_WAKEUP, at, check(context))
            }
        }
    }

    /** How late the check is that just arrived; null when it is not known. */
    fun takeLateness(): Long? = dueAtMs
        ?.let { (SystemClock.elapsedRealtime() - it).coerceAtLeast(0L) }
        .also { dueAtMs = null }

    /**
     * Nobody records the route any more. That ends the activity readings too:
     * when the service died, nobody else asks Play services to stop them.
     */
    fun cancel(context: Context, store: TrackingStateStore) {
        store.newestActivityRecognitionGeneration?.let { generation ->
            runCatching { ActivityIntents.cancel(context, generation) }
        }
        dueAtMs = null
        val alarms = context.getSystemService(Context.ALARM_SERVICE) as? AlarmManager ?: return
        runCatching { alarms.cancel(check(context)) }
    }

    private fun check(context: Context): PendingIntent = PendingIntent.getBroadcast(
        context,
        REQUEST_CHECK,
        Intent(context, CaptureWatchdogReceiver::class.java),
        PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
    )
}

/** Receives the [CaptureWatchdog] alarm. */
class CaptureWatchdogReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        DiagnosticsMode.load(context)
        val store = TrackingStateStore(context)
        val access = CaptureAccess(context)
        val action = TrackingServiceLifecycle.watchdog(
            // The service of a start the app just asked for may be on its way.
            serviceAlive = LocationTrackingService.isServiceAliveNow || store.isActuallyTracking(),
            trackingEnabled = store.trackingEnabled,
            isPaused = store.isPaused,
            state = store.state,
            hasTrackId = store.activeTrackId != null,
            endedByUser = ProcessExits.stoppedByUser(context, store),
            sdkInt = Build.VERSION.SDK_INT,
            hasForegroundLocation = access.hasForegroundLocation,
            hasBackgroundLocation = access.hasBackgroundLocation,
        )
        when (action) {
            // A Pause or Stop may have been cut off before it ended the readings.
            TrackingServiceLifecycle.WatchdogAction.END -> CaptureWatchdog.cancel(context, store)
            TrackingServiceLifecycle.WatchdogAction.KEEP_WATCHING -> {
                val lateMs = CaptureWatchdog.takeLateness()
                CaptureWatchdog.arm(context)
                LocationTrackingService.onCheck(lateMs)
            }
            TrackingServiceLifecycle.WatchdogAction.RESTART ->
                CaptureRestart.restart(context, store)
            TrackingServiceLifecycle.WatchdogAction.ASK ->
                CaptureRestart.leaveToUser(context, store, CaptureRestart.STOPPED_WITH_APP)
        }
    }
}

/** Goes on recording after the process died, or says that recording stopped. */
internal object CaptureRestart {
    const val STOPPED_WITH_APP = "Tracking stopped with the app and needs the user to continue."
    private const val RESTORE_REFUSED = "Android could not restore tracking."

    /** Android can refuse a service start from the background. */
    fun restart(context: Context, store: TrackingStateStore) {
        // The process can die again before the service records.
        CaptureWatchdog.arm(context)
        val intent = Intent(context, LocationTrackingService::class.java).apply {
            action = LocationTrackingService.ACTION_RESTORE
        }
        val message = try {
            val service = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                context.startForegroundService(intent)
            } else {
                context.startService(intent)
            }
            // With the battery setting "Restricted" Android drops the start
            // without an error.
            if (service != null) return
            RESTORE_REFUSED
        } catch (error: Exception) {
            DiagnosticsMode.detail(RESTORE_REFUSED, error)
        }
        leaveToUser(context, store, message)
    }

    /** The route is interrupted, never failed, so it can be continued. */
    fun leaveToUser(context: Context, store: TrackingStateStore, message: String) {
        val stoppedAt = store.captureBlockedSince ?: store.lastSeenAliveAt ?: System.currentTimeMillis()
        runCatching { store.interrupt(message) }
        store.emitCurrentStatus()
        CaptureWatchdog.cancel(context, store)
        RecordingAlert.stopped(context, stoppedAt)
    }
}
