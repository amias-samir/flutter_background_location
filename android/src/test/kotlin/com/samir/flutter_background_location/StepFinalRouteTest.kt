package com.samir.flutter_background_location

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/** A generation's final steps belong to the route it recorded, whatever starts next. */
class StepFinalRouteTest {
    private val store = testStateStore()

    private fun steps(generationId: String, count: Long) =
        StepSnapshot(generationId, count, StepCoverage.UNAVAILABLE)

    @Test
    fun `steps a dead process left behind stay with their own route`() {
        store.begin("route-a", TrackingConfiguration.fromMap(null))
        store.beginCaptureGeneration("new_track", generationId = "generation-a")
        store.checkpointSteps(steps("generation-a", 3_441L))
        // The process dies. The user starts another route.
        store.begin("route-b", TrackingConfiguration.fromMap(null))
        store.beginCaptureGeneration("new_track", generationId = "generation-b")

        val final = store.stepFinal()!!
        assertEquals("generation-a", final["captureGenerationId"])
        assertEquals("route-a", final["trackId"])
    }

    @Test
    fun `the steps of a dead process are told without waiting for a command`() {
        store.begin("route-a", TrackingConfiguration.fromMap(null))
        store.finalizeSteps(steps("generation-a", 3_441L))
        store.beginCaptureGeneration("resume", generationId = "generation-b")
        store.checkpointSteps(steps("generation-b", 512L))
        // While the generation runs, only the one before it has ended.
        assertEquals("generation-a", store.stepFinal(serviceAlive = true)!!["captureGenerationId"])

        val final = store.stepFinal(serviceAlive = false)!!
        assertEquals("generation-b", final["captureGenerationId"])
        assertEquals("route-a", final["trackId"])
        assertEquals(512L, final["stepCount"])
        assertEquals("ended_unflushed", (final["stepCoverage"] as Map<*, *>)["state"])
    }

    @Test
    fun `the last reading names the route it counted, not the one just started`() {
        store.begin("route-a", TrackingConfiguration.fromMap(null))
        store.beginCaptureGeneration("new_track", generationId = "generation-a")
        // The next route is on record before the old capture has ended.
        store.begin("route-b", TrackingConfiguration.fromMap(null))
        store.finalizeSteps(steps("generation-a", 3_441L), trackId = "route-a")
        assertEquals("route-a", store.stepFinal()!!["trackId"])

        store.beginCaptureGeneration("new_track", generationId = "generation-b")
        assertEquals("generation-a", store.stepFinal()!!["captureGenerationId"])
        assertEquals("route-a", store.stepFinal()!!["trackId"])
    }

    @Test
    fun `erasing a route forgets its steps and no others`() {
        store.begin("route-a", TrackingConfiguration.fromMap(null))
        store.finalizeSteps(steps("generation-a", 3_441L))

        store.clearSteps("route-b")
        assertEquals("route-a", store.stepFinal()!!["trackId"])
        store.clearSteps("route-a")
        assertNull(store.stepFinal())
    }
}
