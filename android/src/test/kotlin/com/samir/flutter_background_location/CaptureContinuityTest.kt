package com.samir.flutter_background_location

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class CaptureContinuityTest {
    @Test
    fun providerFixIdentityIsStableWithinGeneration() {
        val first = NativeLocationFixIdentity.eventId(
            captureGenerationId = "generation-a",
            provider = "fused",
            providerTimestampMs = 1_000L,
            elapsedRealtimeNanos = 2_000L,
            latitude = 27.0,
            longitude = 85.0,
        )
        val duplicate = NativeLocationFixIdentity.eventId(
            captureGenerationId = "generation-a",
            provider = "fused",
            providerTimestampMs = 1_000L,
            elapsedRealtimeNanos = 2_000L,
            latitude = 27.0,
            longitude = 85.0,
        )
        val resumed = NativeLocationFixIdentity.eventId(
            captureGenerationId = "generation-b",
            provider = "fused",
            providerTimestampMs = 1_000L,
            elapsedRealtimeNanos = 2_000L,
            latitude = 27.0,
            longitude = 85.0,
        )

        assertEquals(first, duplicate)
        assertNotEquals(first, resumed)
    }

    @Test
    fun aFixWithoutAPlaceIsNotRecorded() {
        assertTrue(FixCoordinates.areValid(27.0, 85.0))
        assertTrue(FixCoordinates.areValid(-90.0, 180.0))
        assertFalse(FixCoordinates.areValid(Double.NaN, 85.0))
        assertFalse(FixCoordinates.areValid(27.0, Double.NaN))
        assertFalse(FixCoordinates.areValid(Double.POSITIVE_INFINITY, 85.0))
        assertFalse(FixCoordinates.areValid(90.1, 85.0))
        assertFalse(FixCoordinates.areValid(27.0, -180.1))
    }

    @Test
    fun recentFixDeduplicatorIsBoundedAndResettable() {
        val deduplicator = RecentFixDeduplicator(capacity = 2)

        assertTrue(deduplicator.accept("a"))
        assertFalse(deduplicator.accept("a"))
        assertTrue(deduplicator.accept("b"))
        assertTrue(deduplicator.accept("c"))
        assertTrue(deduplicator.accept("a"))
        deduplicator.clear()
        assertTrue(deduplicator.accept("a"))
    }

    @Test
    fun stationaryExitProbeCompletesOnlyOnce() {
        val coordinator = StationaryExitProbeCoordinator()
        val token = coordinator.begin()

        assertTrue(coordinator.beginCurrentFixRequest(token))
        assertFalse(coordinator.beginCurrentFixRequest(token))
        assertTrue(coordinator.complete(token))
        assertFalse(coordinator.complete(token))

        val next = coordinator.begin()
        assertNotEquals(token, next)
        assertFalse(coordinator.complete(token))
        assertTrue(coordinator.complete(next))
    }

    @Test
    fun aFixIsTimedByItsAgeNotByTheProvidersClock() {
        // Satellite time ten minutes ahead of the phone, delivered 3 s late.
        assertEquals(
            97_000L,
            FixCaptureTime.ofFix(
                providerTimeMs = 697_000L,
                fixNanos = 7_000_000_000L,
                receivedAtMs = 100_000L,
                receivedNanos = 10_000_000_000L,
            ),
        )
        // A provider that agrees with the phone keeps its time.
        assertEquals(
            97_000L,
            FixCaptureTime.ofFix(97_000L, 7_000_000_000L, 100_000L, 10_000_000_000L),
        )
    }

    @Test
    fun withoutASteadyTimeTheProvidersIsUsed() {
        assertEquals(97_000L, FixCaptureTime.ofFix(97_000L, 0L, 100_000L, 10_000_000_000L))
        assertEquals(
            97_000L,
            FixCaptureTime.ofFix(97_000L, 11_000_000_000L, 100_000L, 10_000_000_000L),
        )
        assertEquals(100_000L, FixCaptureTime.ofFix(0L, 0L, 100_000L, 10_000_000_000L))
    }
}
