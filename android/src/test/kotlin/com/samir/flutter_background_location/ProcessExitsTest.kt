package com.samir.flutter_background_location

import com.samir.flutter_background_location.ProcessExits.Exit
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class ProcessExitsTest {
    private val lowMemory = 3
    private val userRequested = 10

    @Test
    fun `the first exit after the last sign of life ended the recording`() {
        val exits = listOf(
            // A later process the phone reclaimed, the one that recorded, and
            // one from last week.
            Exit(at = 9_000L, reason = lowMemory),
            Exit(at = 5_000L, reason = userRequested),
            Exit(at = 1_000L, reason = lowMemory),
        )
        assertTrue(ProcessExits.endedByUser(exits, lastSeenAt = 4_000L))
        assertFalse(ProcessExits.endedByUser(exits, lastSeenAt = 6_000L))
    }

    @Test
    fun `an exit before the last sign of life did not end the recording`() {
        // The user stopped the app before this route; Android said nothing of
        // how it ended.
        val exits = listOf(
            Exit(at = 5_000L, reason = userRequested),
            Exit(at = 1_000L, reason = lowMemory),
        )
        assertFalse(ProcessExits.endedByUser(exits, lastSeenAt = 8_000L))
        assertFalse(ProcessExits.endedByUser(emptyList(), lastSeenAt = 8_000L))
    }

    @Test
    fun `a process never seen recording ended with the newest exit`() {
        val exits = listOf(
            Exit(at = 5_000L, reason = userRequested),
            Exit(at = 1_000L, reason = lowMemory),
        )
        assertTrue(ProcessExits.endedByUser(exits, lastSeenAt = null))
        assertFalse(ProcessExits.endedByUser(exits.reversed().take(1), lastSeenAt = null))
        assertFalse(ProcessExits.endedByUser(emptyList(), lastSeenAt = null))
    }

    @Test
    fun `an app swiped away was not told to stop`() {
        fun exit(description: String?) =
            listOf(Exit(at = 5_000L, reason = userRequested, description = description))

        assertFalse(ProcessExits.endedByUser(exit("remove task"), lastSeenAt = 4_000L))
        assertTrue(
            ProcessExits.endedByUser(exit("fully stop by user request"), lastSeenAt = 4_000L),
        )
        assertTrue(ProcessExits.endedByUser(exit(null), lastSeenAt = 4_000L))
    }

    @Test
    fun `reasons have stable names`() {
        assertEquals("user_requested", ProcessExits.name(userRequested))
        assertEquals("low_memory", ProcessExits.name(lowMemory))
        assertEquals("unknown", ProcessExits.name(0))
        // A reason of a newer Android version.
        assertEquals("unknown", ProcessExits.name(99))
        assertEquals("unknown", ProcessExits.name(-1))
    }
}
