package com.samir.flutter_background_location

import android.content.SharedPreferences

/**
 * Permissions Android no longer asks the user about.
 *
 * Android reports only granted or denied. After the second refusal it answers
 * every request at once, without a dialog, so a "Allow" button does nothing
 * and only system settings help. What the dialog's rationale flag did around a
 * request tells the two apart, and is remembered across launches.
 */
internal class PermissionDenials(private val preferences: SharedPreferences) {
    /**
     * Whether a request for [permission] would show nothing. [rationale] is
     * the current `shouldShowRequestPermissionRationale`, null without an
     * activity: when it is true, Android asks again.
     */
    fun isFinal(permission: String, rationale: Boolean?): Boolean =
        rationale != true && preferences.getBoolean(KEY_PREFIX + permission, false)

    /** The outcome of one request, [answeredAfterMs] after it was made. */
    fun record(
        permission: String,
        granted: Boolean,
        rationaleBefore: Boolean,
        rationaleAfter: Boolean,
        answeredAfterMs: Long,
    ) {
        val key = KEY_PREFIX + permission
        when {
            granted || rationaleAfter -> forget(permission)
            // The second refusal, or an answer nobody could have tapped. A
            // first dialog the user dismissed is neither.
            rationaleBefore || answeredAfterMs < SHORTEST_DIALOG_MS ->
                preferences.edit().putBoolean(key, true).apply()
        }
    }

    fun forget(permission: String) {
        val key = KEY_PREFIX + permission
        if (preferences.contains(key)) preferences.edit().remove(key).apply()
    }

    companion object {
        const val PREFERENCES_NAME = "flutter_background_location_permissions"

        /** No one reads and answers a permission dialog faster than this. */
        const val SHORTEST_DIALOG_MS = 400L

        private const val KEY_PREFIX = "final_denial:"
    }
}
