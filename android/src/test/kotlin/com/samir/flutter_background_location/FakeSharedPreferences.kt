package com.samir.flutter_background_location

import android.content.ContextWrapper
import android.content.SharedPreferences

/**
 * In-memory preferences. As on Android, a write is visible at once even when
 * the disk refuses it; [diskFull] only makes `commit` report the failure.
 */
internal class FakeSharedPreferences : SharedPreferences {
    private val values = HashMap<String, Any?>()
    var diskFull = false

    override fun getAll(): MutableMap<String, *> = HashMap(values)
    override fun getString(key: String, fallback: String?) = values[key] as String? ?: fallback
    override fun getStringSet(key: String, fallback: MutableSet<String>?) = fallback
    override fun getInt(key: String, fallback: Int) = values[key] as Int? ?: fallback
    override fun getLong(key: String, fallback: Long) = values[key] as Long? ?: fallback
    override fun getFloat(key: String, fallback: Float) = values[key] as Float? ?: fallback
    override fun getBoolean(key: String, fallback: Boolean) = values[key] as Boolean? ?: fallback
    override fun contains(key: String) = values.containsKey(key)
    override fun edit(): SharedPreferences.Editor = Editor()
    override fun registerOnSharedPreferenceChangeListener(
        listener: SharedPreferences.OnSharedPreferenceChangeListener?,
    ) = Unit
    override fun unregisterOnSharedPreferenceChangeListener(
        listener: SharedPreferences.OnSharedPreferenceChangeListener?,
    ) = Unit

    private inner class Editor : SharedPreferences.Editor {
        private val changes = LinkedHashMap<String, Any?>()
        private var clears = false

        private fun put(key: String, value: Any?) = apply { changes[key] = value }
        override fun putString(key: String, value: String?) = put(key, value)
        override fun putStringSet(key: String, value: MutableSet<String>?) = put(key, value)
        override fun putInt(key: String, value: Int) = put(key, value)
        override fun putLong(key: String, value: Long) = put(key, value)
        override fun putFloat(key: String, value: Float) = put(key, value)
        override fun putBoolean(key: String, value: Boolean) = put(key, value)
        override fun remove(key: String) = put(key, null)
        override fun clear() = apply { clears = true }

        override fun commit(): Boolean {
            if (clears) values.clear()
            for ((key, value) in changes) if (value == null) values.remove(key) else values[key] = value
            return !diskFull
        }

        override fun apply() {
            commit()
        }
    }
}

internal fun testStateStore(preferences: SharedPreferences = FakeSharedPreferences()) =
    TrackingStateStore(ContextWrapper(null), preferences)
