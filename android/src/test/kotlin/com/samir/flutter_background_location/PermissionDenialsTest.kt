package com.samir.flutter_background_location

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class PermissionDenialsTest {
    private val preferences = FakeSharedPreferences()
    private val denials = PermissionDenials(preferences)

    private fun refuse(before: Boolean, after: Boolean, afterMs: Long = 3_000L) =
        denials.record(LOCATION, granted = false, before, after, afterMs)

    @Test
    fun theFirstRefusalCanStillBeAskedAgain() {
        refuse(before = false, after = true)
        assertFalse(denials.isFinal(LOCATION, rationale = true))
        assertFalse(denials.isFinal(LOCATION, rationale = null))
    }

    @Test
    fun theSecondRefusalIsFinalAcrossLaunches() {
        refuse(before = false, after = true)
        refuse(before = true, after = false)
        assertTrue(denials.isFinal(LOCATION, rationale = false))
        assertTrue(PermissionDenials(preferences).isFinal(LOCATION, rationale = null))
        assertFalse(denials.isFinal("another", rationale = false))
    }

    @Test
    fun aRequestAnsweredWithoutADialogIsFinal() {
        // Refused for good before this version could record it.
        refuse(before = false, after = false, afterMs = 60L)
        assertTrue(denials.isFinal(LOCATION, rationale = false))
    }

    @Test
    fun aDismissedFirstDialogIsNotARefusal() {
        refuse(before = false, after = false)
        assertFalse(denials.isFinal(LOCATION, rationale = false))
    }

    @Test
    fun grantingItOrAResetInSettingsForgetsTheRefusal() {
        refuse(before = true, after = false)
        // Android asks again after a reset in settings.
        assertFalse(denials.isFinal(LOCATION, rationale = true))
        denials.record(LOCATION, granted = true, false, false, 2_000L)
        assertFalse(denials.isFinal(LOCATION, rationale = false))
    }

    private companion object {
        const val LOCATION = "android.permission.ACCESS_FINE_LOCATION"
    }
}
