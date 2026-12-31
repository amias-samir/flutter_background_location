package com.samir.flutter_background_location

import android.app.Activity
import android.app.ActivityManager
import android.app.Application
import android.content.Context
import android.os.Bundle
import android.os.SystemClock

/**
 * Whether the user sees the app. While they don't, fixes may arrive in
 * batches ([LocationRequestPlan]), which lets the phone sleep in between.
 */
internal object AppVisibility : Application.ActivityLifecycleCallbacks {
    // A new screen starts before the old one stops, and turning the phone
    // stops the only one for a moment.
    private const val HIDDEN_AFTER_MS = 10_000L

    private val shown = HashSet<Int>()
    private var watching = false
    private var hiddenSinceMs = 0L

    // Until the first screen reports, what Android says about the process.
    private var assumed: Boolean? = null

    /** From now on [isVisible] is known. Main thread, as everything here. */
    fun watch(context: Context) {
        if (watching) return
        val application = context.applicationContext as? Application ?: return
        watching = true
        val process = ActivityManager.RunningAppProcessInfo()
        runCatching { ActivityManager.getMyMemoryState(process) }
        assumed = process.importance ==
            ActivityManager.RunningAppProcessInfo.IMPORTANCE_FOREGROUND
        application.registerActivityLifecycleCallbacks(this)
    }

    /**
     * Whether a screen of the app is open at this moment, as far as is known.
     * [isVisible] says so for a while longer, which suits a request that would
     * otherwise be changed twice.
     */
    fun isShown(): Boolean = !watching || shown.isNotEmpty() || assumed == true

    fun isVisible(nowMs: Long = SystemClock.elapsedRealtime()): Boolean = when {
        !watching -> true
        shown.isNotEmpty() -> true
        else -> assumed ?: (nowMs - hiddenSinceMs < HIDDEN_AFTER_MS)
    }

    override fun onActivityStarted(activity: Activity) {
        assumed = null
        val wasHidden = shown.isEmpty()
        shown += System.identityHashCode(activity)
        if (wasHidden) LocationTrackingService.onAppShown()
    }

    override fun onActivityStopped(activity: Activity) {
        val wasShown = isShown()
        assumed = null
        shown -= System.identityHashCode(activity)
        if (shown.isNotEmpty()) return
        hiddenSinceMs = SystemClock.elapsedRealtime()
        if (wasShown) LocationTrackingService.onAppHidden()
    }

    override fun onActivityCreated(activity: Activity, savedInstanceState: Bundle?) = Unit

    override fun onActivityResumed(activity: Activity) = Unit

    override fun onActivityPaused(activity: Activity) = Unit

    override fun onActivitySaveInstanceState(activity: Activity, outState: Bundle) = Unit

    override fun onActivityDestroyed(activity: Activity) = Unit
}
