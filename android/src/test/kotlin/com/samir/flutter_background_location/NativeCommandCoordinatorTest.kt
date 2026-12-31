package com.samir.flutter_background_location

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.fail
import org.junit.Test

/** Replays the lease contract Swift and the Dart test fake replay too. */
class NativeCommandCoordinatorTest {
    private val contract = JSONObject(
        requireNotNull(javaClass.classLoader!!.getResourceAsStream("command_lease_v1.json"))
            .bufferedReader().use { it.readText() },
    )

    @Test
    fun `the coordinator follows the shared contract`() {
        val scenarios = contract.getJSONArray("scenarios")
        assertEquals(8, scenarios.length())
        for (index in 0 until scenarios.length()) replay(scenarios.getJSONObject(index))
    }

    private fun replay(scenario: JSONObject) {
        val name = scenario.getString("name")
        val preferences = FakeSharedPreferences()
        val store = testStateStore(preferences)
        val coordinator = NativeCommandCoordinator()
        val tokens = HashMap<String, String>()
        var permit: NativeCommandCoordinator.Permit? = null
        try {
            applySession(preferences, scenario.getJSONObject("session"))
            val steps = scenario.getJSONArray("steps")
            for (index in 0 until steps.length()) {
                val step = steps.getJSONObject(index)
                val label = "$name, step ${index + 1}"
                val engine = step.optString("engine")
                when (step.getString("op")) {
                    "session" -> applySession(preferences, step)
                    "release" -> coordinator.release(engine, tokens.remove(engine))
                    "fail" -> coordinator.fail(requireNotNull(permit))
                    "complete" -> assertEquals(
                        label,
                        step.getLong("expectRevision"),
                        coordinator.complete(store, requireNotNull(permit)),
                    )
                    "acquire" -> assertEquals(label, step.getString("expect"), outcome {
                        tokens[engine] = coordinator.acquire(
                            store,
                            engine,
                            step.getString("trackId"),
                            step.getString("token"),
                        ).engineLeaseToken
                        "ok"
                    })
                    "begin" -> assertEquals(label, step.getString("expect"), outcome {
                        val reserved = coordinator.begin(
                            store,
                            engine,
                            mapOf(
                                "engineLeaseToken" to tokens[engine],
                                "sessionControlToken" to step.getString("token"),
                                "trackId" to step.getString("trackId"),
                                "commandId" to step.getString("commandId"),
                                "expectedCommandRevision" to step.getLong("revision"),
                            ),
                        )
                        permit = reserved
                        if (reserved.replayed) "replayed" else "ok"
                    })
                    else -> fail("Unknown op in $label")
                }
            }
        } finally {
            LocationTrackingService.isServiceAliveNow = false
            LocationTrackingService.isCaptureAliveNow = false
        }
    }

    private fun outcome(action: () -> String): String = try {
        action()
    } catch (rejection: NativeCommandCoordinator.Rejection) {
        rejection.code
    }

    private fun applySession(preferences: FakeSharedPreferences, session: JSONObject) {
        val live = session.getBoolean("live")
        LocationTrackingService.isServiceAliveNow = live
        LocationTrackingService.isCaptureAliveNow = live
        preferences.edit().apply {
            putString("active_track_id", session.optString("trackId").takeIf { !session.isNull("trackId") })
            putString("tracking_state", session.getString("state"))
            if (session.has("token")) {
                putString(
                    "session_control_token",
                    session.optString("token").takeIf { !session.isNull("token") },
                )
            }
        }.commit()
    }

    @Test
    fun `all engines share one coordinator`() {
        assertNotNull(NativeCommandCoordinator.shared)
    }
}

/** What the durable state does while the phone's storage is full. */
class TrackingStateStoreFullDiskTest {
    private val preferences = FakeSharedPreferences()
    private val store = testStateStore(preferences).apply {
        begin("track", TrackingConfiguration.fromMap(null))
    }

    @Test
    fun `profile and probe evidence never throws into a capture callback`() {
        preferences.diskFull = true
        store.markState(TrackingStateStore.STATE_STATIONARY, TrackingStateStore.PROFILE_STATIONARY)
        store.markStationaryExitProbeRequested()
        store.markStationaryExitFlushOutcome("failed")
        store.markStationaryExitProbeCompleted("timed_out")
        store.markLocationRequestFailure("failed")
        store.nextActivityRecognitionGeneration()
        store.clearActivityRecognitionGeneration()
        store.markServiceHeartbeat(captureActive = true)
        store.markServiceStopped()
        assertEquals(TrackingStateStore.PROFILE_STATIONARY, store.profile)
    }

    @Test
    fun `a failed write still ends the session in this process`() {
        preferences.diskFull = true
        try {
            store.fail("storage")
            fail("A lifecycle write reports that it was not durable.")
        } catch (_: IllegalStateException) {
            // The service ignores this and leaves the foreground.
        }
        assertEquals(TrackingStateStore.STATE_FAILED, store.state)
        assertEquals(false, store.trackingEnabled)
    }
}
