package com.samir.flutter_background_location

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.os.Build
import android.text.format.DateUtils
import androidx.core.app.NotificationCompat

/**
 * Tells the user when a route stopped recording although nobody asked for it,
 * is about to, or waits for something only they can give. An ordinary
 * notification in a channel of its own: the recording notification is silent
 * and simply disappears with the service.
 *
 * The texts are string resources, so a host overrides or translates them under
 * the same names.
 */
internal object RecordingAlert {
    private const val CHANNEL_ID = "flutter_background_location_alerts"
    private const val STOPPED_ID = 45_002
    private const val UNSAVED_ID = 45_003
    private const val PAUSED_ID = 45_004
    private const val WAITING_ID = 45_005
    private const val REQUEST_OPEN_APP = 45_006

    // Main thread only.
    private val journalPressure = JournalPressure()

    /** Recording stopped [at] (epoch ms) and only the user can continue it. */
    fun stopped(context: Context, at: Long) {
        // What it warned of has happened, and the route waits no longer.
        clearUnsaved(context)
        clearWaiting(context)
        // Resumed and broken off since: not paused either.
        clearPaused(context)
        show(
            context,
            STOPPED_ID,
            context.getString(R.string.flutter_background_location_stopped_title),
            context.getString(R.string.flutter_background_location_stopped_text, time(context, at)),
        )
    }

    /**
     * The journal holds [fill] (0 to 1) of the fixes it can. Warns once when
     * the app has not saved any for so long that recording will have to stop,
     * and takes that back when it has. Main thread only.
     */
    fun onJournalFill(context: Context, fill: Double) {
        when (journalPressure.onFill(fill)) {
            JournalPressure.Change.WARN -> show(
                context,
                UNSAVED_ID,
                context.getString(R.string.flutter_background_location_unsaved_title),
                context.getString(R.string.flutter_background_location_unsaved_text),
            )
            JournalPressure.Change.CLEAR -> cancel(context, UNSAVED_ID)
            null -> Unit
        }
    }

    /**
     * The user paused the route with the button of the recording
     * notification, which is gone with the pause: nothing else on the phone
     * would say that a route waits to be resumed. They just tapped, so it
     * makes no sound.
     */
    fun paused(context: Context) = show(
        context,
        PAUSED_ID,
        context.getString(R.string.flutter_background_location_paused_title),
        context.getString(R.string.flutter_background_location_paused_text),
        silent = true,
    )

    /**
     * Recording began to wait, for Location or a permission, while nobody
     * looked at the app. The recording notification says so too, but changes
     * its text without a sound. [title] and [text] are its own, and [target]
     * is where its tap leads.
     */
    fun waiting(context: Context, title: String, text: String, target: PendingIntent?) =
        show(context, WAITING_ID, title, text, target = target)

    /** The route no longer waits for the phone. */
    fun clearWaiting(context: Context) = cancel(context, WAITING_ID)

    /** The route is no longer one that broke off. */
    fun clearStopped(context: Context) = cancel(context, STOPPED_ID)

    /** The route is no longer paused. */
    fun clearPaused(context: Context) = cancel(context, PAUSED_ID)

    /** The route records again. */
    fun recording(context: Context) {
        clearStopped(context)
        clearWaiting(context)
        clearPaused(context)
    }

    /** The route ended. */
    fun clear(context: Context) {
        recording(context)
        clearUnsaved(context)
    }

    private fun clearUnsaved(context: Context) {
        journalPressure.reset()
        cancel(context, UNSAVED_ID)
    }

    private fun cancel(context: Context, id: Int) {
        runCatching { manager(context).cancel(id) }
    }

    private fun show(
        context: Context,
        id: Int,
        title: String,
        text: String,
        silent: Boolean = false,
        target: PendingIntent? = null,
    ) {
        // Never lets a refused notification break the end of a route.
        runCatching {
            createChannel(context)
            manager(context).notify(
                id,
                NotificationCompat.Builder(context, CHANNEL_ID)
                    .setSmallIcon(R.drawable.ic_location_tracking)
                    .setContentTitle(title)
                    .setContentText(text)
                    .setStyle(NotificationCompat.BigTextStyle().bigText(text))
                    .setCategory(NotificationCompat.CATEGORY_ERROR)
                    .setPriority(NotificationCompat.PRIORITY_DEFAULT)
                    // Before Android 8 a notification sounds only when it
                    // asks for it; from then on the channel decides.
                    .setDefaults(if (silent) 0 else NotificationCompat.DEFAULT_ALL)
                    .setVisibility(NotificationCompat.VISIBILITY_PRIVATE)
                    .setOnlyAlertOnce(true)
                    .setSilent(silent)
                    .setAutoCancel(true)
                    .setContentIntent(target ?: openApp(context, REQUEST_OPEN_APP))
                    .build(),
            )
        }
    }

    /** Opens the host app; null when it has no launcher activity. */
    fun openApp(context: Context, requestCode: Int): PendingIntent? =
        context.packageManager.getLaunchIntentForPackage(context.packageName)?.let {
            it.addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP)
            PendingIntent.getActivity(
                context,
                requestCode,
                it,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
        }

    /** The time of day, with the date when it was not today. */
    private fun time(context: Context, at: Long): String {
        val date = if (DateUtils.isToday(at)) {
            0
        } else {
            DateUtils.FORMAT_SHOW_DATE or DateUtils.FORMAT_ABBREV_MONTH
        }
        return DateUtils.formatDateTime(context, at, DateUtils.FORMAT_SHOW_TIME or date)
    }

    private fun createChannel(context: Context) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        manager(context).createNotificationChannel(
            NotificationChannel(
                CHANNEL_ID,
                context.getString(R.string.flutter_background_location_alert_channel_name),
                NotificationManager.IMPORTANCE_DEFAULT,
            ).apply {
                description = context.getString(
                    R.string.flutter_background_location_alert_channel_description,
                )
            },
        )
    }

    private fun manager(context: Context) =
        context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
}
