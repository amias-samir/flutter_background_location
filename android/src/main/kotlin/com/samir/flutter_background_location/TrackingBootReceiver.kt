package com.samir.flutter_background_location

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Build

/** Goes on recording after a restart of the phone or an update of the app. */
class TrackingBootReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (
            intent.action != Intent.ACTION_BOOT_COMPLETED &&
            intent.action != Intent.ACTION_MY_PACKAGE_REPLACED
        ) {
            return
        }

        DiagnosticsMode.load(context)
        val store = TrackingStateStore(context)
        val access = CaptureAccess(context)
        val decision = TrackingServiceLifecycle.bootRestore(
            trackingEnabled = store.trackingEnabled,
            isPaused = store.isPaused,
            state = store.state,
            hasTrackId = store.activeTrackId != null,
            sdkInt = Build.VERSION.SDK_INT,
            hasForegroundLocation = access.hasForegroundLocation,
            hasBackgroundLocation = access.hasBackgroundLocation,
        )
        when (decision) {
            TrackingServiceLifecycle.BootRestore.SKIP -> Unit
            TrackingServiceLifecycle.BootRestore.RESTORE -> CaptureRestart.restart(context, store)
            // Starting a location service from the background without
            // background location would be refused or receive no fixes; the
            // route waits, resumable, for the app to open.
            TrackingServiceLifecycle.BootRestore.INTERRUPT -> CaptureRestart.leaveToUser(
                context,
                store,
                "Background location is required to restore tracking after a restart.",
            )
        }
    }
}
