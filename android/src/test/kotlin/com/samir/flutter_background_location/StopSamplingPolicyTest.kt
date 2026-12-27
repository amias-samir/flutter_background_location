package com.samir.flutter_background_location

import kotlin.math.PI
import kotlin.math.cos
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** Replays the sampling-policy-3 fixture shared with Swift. */
class StopSamplingPolicyTest {
    private val fixture = JSONObject(
        requireNotNull(javaClass.classLoader?.getResource("stop_sampling_v1.json")).readText(),
    )
    private val start = 1_792_000_000_000L

    private fun policy(adaptsStops: Boolean = true): StopSamplingPolicy {
        val config = fixture.getJSONObject("config")
        return StopSamplingPolicy(
            StationaryPolicyV2(
                stationaryConfidenceThreshold = config.getInt("stationaryConfidenceThreshold"),
                movingConfidenceThreshold = config.getInt("movingConfidenceThreshold"),
                movingConfirmationCount = config.getInt("movingConfirmationCount"),
                confirmationMs = config.getLong("confirmationSeconds") * 1_000L,
                maximumAcceptedAccuracyMeters = config.getDouble("maximumAcceptedAccuracyMeters"),
            ),
            adaptsStops,
        )
    }

    private fun StopSamplingPolicy.take(step: JSONObject): StopSamplingPolicy.Rate {
        val atMs = start + step.getLong("t") * 1_000L
        val reading = step.optJSONObject("reading")
        val fix = step.optJSONObject("fix")
        return when {
            reading != null -> onReading(
                StationaryPolicyV2.Reading(
                    reading.getString("type"),
                    reading.getInt("confidence"),
                    atMs,
                    reading.getString("source"),
                ),
                atMs,
            )
            fix != null -> onFix(fixOf(fix, atMs), atMs)
            step.has("steps") -> onSteps(step.getLong("steps"), atMs)
            step.has("unavailable") -> onActivityUnavailable(atMs)
            else -> evaluate(atMs)
        }
    }

    private fun fixOf(fix: JSONObject, atMs: Long): StationaryPolicyV2.Fix {
        val origin = fixture.getJSONObject("origin")
        val latitude = origin.getDouble("latitude")
        return StationaryPolicyV2.Fix(
            latitude = latitude + fix.getDouble("north") / METERS_PER_DEGREE,
            longitude = origin.getDouble("longitude") +
                fix.getDouble("east") / (METERS_PER_DEGREE * cos(latitude * PI / 180.0)),
            accuracyMeters = fix.getDouble("accuracy"),
            speed = fix.optDouble("speed").takeUnless(Double::isNaN),
            speedAccuracy = fix.optDouble("speedAccuracy").takeUnless(Double::isNaN),
            hasVerticalAccuracy = fix.getBoolean("vertical"),
            mocked = false,
            observedAtMs = atMs,
        )
    }

    private fun scenario(name: String): List<JSONObject> {
        val scenarios = fixture.getJSONArray("scenarios")
        val steps = (0 until scenarios.length()).map(scenarios::getJSONObject)
            .single { it.getString("name") == name }.getJSONArray("steps")
        return (0 until steps.length()).map(steps::getJSONObject)
    }

    @Test
    fun replaysEveryScenario() {
        val scenarios = fixture.getJSONArray("scenarios")
        for (index in 0 until scenarios.length()) {
            val scenario = scenarios.getJSONObject(index)
            val name = scenario.getString("name")
            val policy = policy().apply { countsSteps = scenario.getBoolean("countsSteps") }
            for (step in scenario(name)) {
                val rate = policy.take(step)
                val expected = step.optJSONObject("expect") ?: continue
                val where = "$name at t=${step.getLong("t")}"
                assertEquals(where, expected.getString("rate"), rate.name.lowercase())
                if (expected.has("reason")) {
                    assertEquals(where, expected.getString("reason"), policy.lastTransitionReason)
                }
            }
        }
        assertEquals(21, scenarios.length())
    }

    @Test
    fun olderRoutesKeepMotionPolicy2Alone() {
        val scenarios = fixture.getJSONArray("scenarios")
        for (index in 0 until scenarios.length()) {
            val name = scenarios.getJSONObject(index).getString("name")
            val old = policy(adaptsStops = false)
            val config = fixture.getJSONObject("config")
            val motion = StationaryPolicyV2(
                config.getInt("stationaryConfidenceThreshold"),
                config.getInt("movingConfidenceThreshold"),
                config.getInt("movingConfirmationCount"),
                config.getLong("confirmationSeconds") * 1_000L,
                config.getDouble("maximumAcceptedAccuracyMeters"),
            )
            for (step in scenario(name)) {
                val atMs = start + step.getLong("t") * 1_000L
                val rate = old.take(step)
                step.optJSONObject("reading")?.let {
                    motion.onReading(
                        StationaryPolicyV2.Reading(
                            it.getString("type"), it.getInt("confidence"), atMs, it.getString("source"),
                        ),
                        atMs,
                    )
                }
                step.optJSONObject("fix")?.let { motion.onFix(fixOf(it, atMs)) }
                if (step.has("unavailable")) motion.onActivityUnavailable(atMs)
                if (step.length() == 1 || step.length() == 2 && step.has("expect")) motion.evaluate(atMs)
                val expected = if (motion.profile == StationaryPolicyV2.Profile.STATIONARY) {
                    StopSamplingPolicy.Rate.STOP
                } else {
                    StopSamplingPolicy.Rate.MOVING
                }
                assertEquals("$name at t=${step.getLong("t")}", expected, rate)
            }
        }
    }

    @Test
    fun reportsHowLongTheSatellitesTookOnce() {
        val policy = policy().apply { countsSteps = true }
        for (step in scenario("slow_satellites_end_low_power")) {
            policy.take(step)
            if (step.getLong("t") == 712L) {
                assertEquals(12_000L, policy.takeSatelliteWake())
                assertNull(policy.takeSatelliteWake())
            }
        }
        assertEquals(14_000L, policy.takeSatelliteWake())
    }

    /** The rate and whether batches are tolerated, by the seconds of a scenario. */
    private fun batches(name: String): Map<Long, Pair<StopSamplingPolicy.Rate, Boolean>> {
        val policy = policy().apply { countsSteps = true }
        assertTrue("a route that starts", policy.toleratesBatches(start))
        return scenario(name).associate { step ->
            val rate = policy.take(step)
            val at = step.getLong("t")
            at to (rate to policy.toleratesBatches(start + at * 1_000L))
        }
    }

    @Test
    fun batchesWaitUntilADepartureIsCertain() {
        for (name in listOf("no_return_from_elsewhere", "no_return_after_a_measured_departure")) {
            val taken = batches(name)
            assertEquals(
                "$name: never at a stop",
                emptyList<Long>(),
                taken.filter { it.value.first.isStop && it.value.second }.keys.toList(),
            )
            val left = taken.filter { it.key > 90L && !it.value.first.isStop }
            assertFalse("$name: may still be a false alarm", left.values.first().second)
            assertTrue("$name: gone", left.values.last().second)
        }
        // Certain at once by a measured speed elsewhere, else after three minutes.
        val slow = batches("no_return_from_elsewhere").filter { it.key > 90L && it.value.second }
        assertEquals(StopSamplingPolicy.CERTAIN_AFTER_MS / 1_000L, slow.keys.first() - 120L)
    }

    private companion object {
        const val METERS_PER_DEGREE = 111_195.07973436875
    }
}
