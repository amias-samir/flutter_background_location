package com.samir.flutter_background_location

import android.Manifest
import android.app.ActivityManager
import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import android.os.PowerManager
import androidx.core.content.ContextCompat

/** Why capture cannot record right now: the codes of the status key `captureBlocker`. */
internal object CaptureBlocker {
    const val LOCATION_SERVICES_DISABLED = "location_services_disabled"
    const val FOREGROUND_LOCATION_REQUIRED = "foreground_location_required"
    const val PRECISE_LOCATION_REQUIRED = "precise_location_required"
    const val BATTERY_SAVER_STOPS_LOCATION = "battery_saver_stops_location"

    /**
     * Whether capture stops and waits until [code] is over. Under Battery
     * Saver it goes on asking for locations, which arrive again as soon as
     * the screen is on.
     */
    fun waits(code: String?): Boolean = code == LOCATION_SERVICES_DISABLED ||
        code == FOREGROUND_LOCATION_REQUIRED ||
        code == PRECISE_LOCATION_REQUIRED
}

/** What the phone lets this app do right now; every read asks the system. */
internal class CaptureAccess(private val context: Context) {
    val hasFineLocation: Boolean
        get() = granted(Manifest.permission.ACCESS_FINE_LOCATION)

    val hasForegroundLocation: Boolean
        get() = hasFineLocation || granted(Manifest.permission.ACCESS_COARSE_LOCATION)

    /** Before Android 10 the foreground permission covers the background too. */
    val hasBackgroundLocation: Boolean
        get() = if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
            hasForegroundLocation
        } else {
            granted(Manifest.permission.ACCESS_BACKGROUND_LOCATION)
        }

    val locationServicesEnabled: Boolean
        get() = TrackingStateStore.isLocationServiceEnabled(context)

    /**
     * Whether Battery Saver is on in a mode that stops location while the
     * screen is off, as Android 9 to 11 do.
     */
    val batterySaverStopsLocation: Boolean
        get() {
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.P) return false
            val mode = (context.getSystemService(Context.POWER_SERVICE) as PowerManager)
                .locationPowerSaveMode
            return mode == PowerManager.LOCATION_MODE_GPS_DISABLED_WHEN_SCREEN_OFF ||
                mode == PowerManager.LOCATION_MODE_ALL_DISABLED_WHEN_SCREEN_OFF
        }

    /** Whether the app's battery setting is "Restricted". */
    val isBackgroundRestricted: Boolean
        get() = Build.VERSION.SDK_INT >= Build.VERSION_CODES.P &&
            (context.getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager)
                .isBackgroundRestricted

    /** The [CaptureBlocker] in effect, or null while capture can record. */
    fun blocker(): String? {
        val fine = hasFineLocation
        val saver = batterySaverStopsLocation
        return TrackingServiceLifecycle.captureBlocker(
            locationServicesEnabled = locationServicesEnabled,
            hasFineLocation = fine,
            hasCoarseLocation = fine || hasForegroundLocation,
            batterySaverStopsLocation = saver,
            screenOn = !saver ||
                (context.getSystemService(Context.POWER_SERVICE) as PowerManager).isInteractive,
        )
    }

    private fun granted(permission: String): Boolean =
        ContextCompat.checkSelfPermission(context, permission) == PackageManager.PERMISSION_GRANTED
}
