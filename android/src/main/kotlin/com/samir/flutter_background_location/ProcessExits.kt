package com.samir.flutter_background_location

import android.app.ActivityManager
import android.app.Application
import android.content.Context
import android.os.Build

/** Why Android ended this app's process, which it tells from Android 11 on. */
internal object ProcessExits {
    /**
     * The process ended [at] (epoch ms) for [reason], an `ApplicationExitInfo`
     * code. [description] is what Android writes about it, for people to read.
     */
    data class Exit(val at: Long, val reason: Int, val description: String? = null)

    private const val REASON_USER_REQUESTED = 10

    /** Android's description when the user swiped the app out of the recent apps. */
    private const val SWIPED_AWAY = "remove task"
    private const val MAXIMUM_EXITS = 16

    /** Names of the `ApplicationExitInfo.REASON_*` codes, by their value. */
    private val names = listOf(
        "unknown",
        "exit_self",
        "signaled",
        "low_memory",
        "crash",
        "crash_native",
        "anr",
        "initialization_failure",
        "permission_change",
        "excessive_resource_usage",
        "user_requested",
        "user_stopped",
        "dependency_died",
        "other",
        "freezer",
        "package_state_change",
        "package_updated",
    )

    fun name(reason: Int): String = names.getOrElse(reason) { "unknown" }

    /** The newest exits of this process, newest first; none before Android 11. */
    fun recent(context: Context): List<Exit> {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return emptyList()
        return runCatching {
            val process = Application.getProcessName()
            (context.getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager)
                .getHistoricalProcessExitReasons(null, 0, MAXIMUM_EXITS)
                .filter { it.processName == process }
                .map { Exit(it.timestamp, it.reason, it.description) }
                .sortedByDescending { it.at }
        }.getOrDefault(emptyList())
    }

    /** Whether the user stopped the process that recorded the route in [store]. */
    fun stoppedByUser(context: Context, store: TrackingStateStore): Boolean =
        endedByUser(recent(context), store.lastSeenAliveAt)

    /**
     * Whether the user stopped the process that was last seen recording at
     * [lastSeenAt], for example with "Stop" in Android's list of active apps.
     * Swiping the app away is no such wish: recording goes on without it, and
     * some phones end the process all the same.
     *
     * The first exit after [lastSeenAt] ended that process: earlier ones came
     * before the recording, later ones belong to processes started since.
     * Never seen recording, it ended with the newest exit.
     */
    fun endedByUser(exits: List<Exit>, lastSeenAt: Long?): Boolean {
        val ending = if (lastSeenAt == null) {
            exits.maxByOrNull { it.at }
        } else {
            exits.filter { it.at >= lastSeenAt }.minByOrNull { it.at }
        }
        return ending?.reason == REASON_USER_REQUESTED &&
            ending.description?.contains(SWIPED_AWAY, ignoreCase = true) != true
    }
}
