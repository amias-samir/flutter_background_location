package com.samir.flutter_background_location

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class CaptureMeterTest {
    private val preferences = FakeSharedPreferences()
    private val meter = CaptureMeter(preferences)

    @Test
    fun erasingForgetsTheDaysOfARunningMeterAndOfAStoredOne() {
        note(recording = true)
        pass(30)
        assertEquals(1, days().size)

        assertTrue(meter.clear())
        assertTrue(CaptureMeter.stored(preferences).isEmpty())
        // What is counted from then on belongs to whoever records next.
        pass(10)
        assertEquals(10L * 60_000L, days().single().recordingMs)

        assertTrue(CaptureMeter.forget(preferences))
        assertTrue(CaptureMeter.stored(preferences).isEmpty())
        // The outcome of the wake-lock proof is about the phone, and stays.
        preferences.edit().putString("other", "kept").apply()
        CaptureMeter.forget(preferences)
        assertEquals("kept", preferences.getString("other", null))
    }
    private var now = 1_000_000L
    private var wall = 20_000L * DAY + 60_000L

    private fun pass(minutes: Long) {
        now += minutes * 60_000L
        wall += minutes * 60_000L
    }

    private fun note(
        recording: Boolean,
        stop: Boolean = false,
        low: Boolean = false,
    ) = meter.note(recording, stop, low, now, wall)

    private fun days(): List<CaptureMeter.Day> {
        meter.save(now, wall)
        return CaptureMeter.stored(preferences)
    }

    @Test
    fun timeCountsAsWhatHeldUntilThen() {
        pass(30)
        note(recording = true)
        pass(20)
        note(recording = true, stop = true)
        pass(10)
        note(recording = true, stop = true, low = true)
        pass(5)
        note(recording = false)
        pass(60)

        val day = days().single()
        assertEquals(35L * MINUTE, day.recordingMs)
        assertEquals(15L * MINUTE, day.stopProfileMs)
        assertEquals(5L * MINUTE, day.lowPowerMs)
    }

    @Test
    fun sleepCountsWhileRecordingOnly() {
        meter.processor(heldMs = 0L, sleptSinceBootMs = 900_000L, wall)
        note(recording = true)
        meter.processor(heldMs = 20_000L, sleptSinceBootMs = 1_000_000L, wall)
        meter.processor(heldMs = 5_000L, sleptSinceBootMs = 1_500_000L, wall)
        note(recording = false)
        meter.processor(heldMs = 0L, sleptSinceBootMs = 9_000_000L, wall)
        meter.uncoveredWork(wall)

        val day = days().single()
        assertEquals(25_000L, day.processorHeldMs)
        assertEquals(600_000L, day.asleepMs)
        assertEquals(1L, day.uncoveredWork)
        assertEquals(1L, day.toMap()["uncoveredWork"])
    }

    @Test
    fun sleepAtStopsReadingsAndGivenUpBatchesAreCounted() {
        meter.processor(heldMs = 0L, sleptSinceBootMs = 0L, wall)
        // Before the recording nothing counts.
        meter.reading(wall)
        note(recording = true)
        meter.processor(heldMs = 0L, sleptSinceBootMs = 100_000L, wall)
        repeat(3) { meter.reading(wall) }
        note(recording = true, stop = true)
        meter.processor(heldMs = 0L, sleptSinceBootMs = 400_000L, wall)
        meter.reading(wall)
        meter.batchesGivenUp(wall)

        val day = days().single()
        assertEquals(400_000L, day.asleepMs)
        assertEquals(300_000L, day.asleepAtStopMs)
        assertEquals(4L, day.readings)
        assertEquals(1L, day.batchesGivenUp)
        assertEquals(
            mapOf("asleepAtStopMs" to 300_000L, "readings" to 4L, "batchesGivenUp" to 1L),
            day.toMap().filterKeys { it in setOf("asleepAtStopMs", "readings", "batchesGivenUp") },
        )
    }

    @Test
    fun aDayStoredByAnEarlierVersionKeepsItsNumbers() {
        // Sixteen values, as stored before the three counters above.
        val earlier = (listOf(20_000L) + (1L..15L)).joinToString(",")
        preferences.edit().putString("days", "$earlier;1,2,3").apply()

        val day = CaptureMeter.stored(preferences).single()
        assertEquals(20_000L, day.epochDay)
        assertEquals(1L, day.recordingMs)
        assertEquals(14L, day.asleepMs)
        assertEquals(15L, day.uncoveredWork)
        assertEquals(0L, day.asleepAtStopMs)
        assertEquals(0L, day.readings)
        assertEquals(0L, day.batchesGivenUp)
    }

    @Test
    fun aNewDayStartsItsOwnCountAndAWeekIsKept() {
        note(recording = true)
        repeat(12) {
            pass(24 * 60)
            meter.save(now, wall)
        }
        val days = days()
        assertEquals(CaptureMeter.KEPT_DAYS, days.size)
        assertEquals((20_006L..20_012L).toList(), days.map { it.epochDay })
        assertTrue(days.all { it.recordingMs == DAY })
    }

    @Test
    fun aClockThatWasSetBackKeepsTheOrderOfTheDays() {
        note(recording = true)
        pass(10)
        meter.save(now, wall)
        wall -= 3L * DAY
        meter.save(now, wall)
        pass(10)
        assertEquals(20L * MINUTE, days().single().recordingMs)
    }

    @Test
    fun lateDeliveriesAndAlarmsAreCounted() {
        val allowed = CaptureMeter.allowedAgeMs(maxUpdateDelayMs = 5_000L)
        assertEquals(15_000L, allowed)
        assertEquals(60_000L, CaptureMeter.allowedAgeMs(maxUpdateDelayMs = 30_000L))
        meter.delivered(5_000L, allowed, wall)
        meter.delivered(16_000L, allowed, wall)
        meter.alarm(60_000L, wall)
        meter.alarm(CaptureMeter.LATE_ALARM_MS + 1L, wall)
        meter.satellitesWoke(3_000L, wall)
        meter.satellitesWoke(12_000L, wall)

        val day = days().single()
        assertEquals(listOf(2L, 1L, 16_000L), listOf(day.deliveries, day.lateDeliveries, day.slowestDeliveryMs))
        assertEquals(
            listOf(2L, 1L, CaptureMeter.LATE_ALARM_MS + 1L),
            listOf(day.alarms, day.lateAlarms, day.slowestAlarmMs),
        )
        assertEquals(
            listOf(2L, 1L, 12_000L),
            listOf(day.satelliteWakes, day.lateSatelliteWakes, day.slowestSatelliteWakeMs),
        )
    }

    @Test
    fun countingGoesOnAfterARestartAndDamagedValuesAreDropped() {
        note(recording = true)
        pass(10)
        meter.save(now, wall)
        val next = CaptureMeter(preferences)
        next.note(true, stopProfile = false, lowPower = false, now, wall)
        pass(10)
        next.save(now, wall)
        assertEquals(20L * MINUTE, CaptureMeter.stored(preferences).single().recordingMs)

        preferences.edit().putString("days", "1,2;x;;${List(16) { 7 }.joinToString(",")}").apply()
        assertEquals(listOf(7L), CaptureMeter.stored(preferences).map { it.epochDay })
    }

    private companion object {
        const val MINUTE = 60_000L
        const val DAY = 24L * 60L * MINUTE
    }
}
