package com.samir.flutter_background_location

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class CaptureProcessorTest {
    /** A wake lock as Android's: a limit ends it without a word. */
    private inner class PhoneLock : CaptureProcessor.Lock {
        var untilMs: Long? = null
        var calls = 0

        val held: Boolean get() = untilMs.let { it != null && it > now }

        override fun hold(forMs: Long?) {
            calls += 1
            untilMs = if (forMs == null) Long.MAX_VALUE else now + forMs
        }

        override fun release() {
            calls += 1
            untilMs = null
        }
    }

    private val preferences = FakeSharedPreferences()
    private var now = 1_000_000L
    private var wall = 1_700_000_000_000L
    private var uncovered = 0
    private val lock = PhoneLock()
    private var processor = create()

    private fun create() = CaptureProcessor(
        lock = lock,
        preferences = preferences,
        clock = { now },
        wallClock = { wall },
        onUncovered = { uncovered += 1 },
    )

    private fun pass(ms: Long) {
        now += ms
        wall += ms
    }

    private fun deliver(ageMs: Long = 5_000L, allowedMs: Long = 15_000L) {
        val work = processor.begin(ProcessorWork.DELIVERY)
        processor.needs()
        processor.delivered(ageMs, allowedMs)
        processor.end(work)
    }

    private fun deliverFor(ms: Long, everyMs: Long = 30_000L) {
        repeat((ms / everyMs).toInt()) {
            pass(everyMs)
            deliver()
        }
    }

    /** A capture on a phone that has proven itself. */
    private fun beginProven() {
        processor.beginCapture(null, VERSION)
        deliverFor(CaptureProcessor.PROOF_MS)
        assertNull(processor.coversRecording)
    }

    @Test
    fun workHoldsTheLockForAsLongAsItTakes() {
        val first = processor.begin(ProcessorWork.DELIVERY)
        assertTrue(lock.held)
        pass(300L)
        val second = processor.begin(ProcessorWork.PROBE)
        processor.end(first)
        assertTrue(lock.held)
        pass(5_000L)
        processor.end(second, afterMs = 500L)
        assertTrue(lock.held)
        assertTrue(processor.isHeld)
        pass(500L)
        assertFalse(lock.held)
        assertFalse(processor.isHeld)
        assertEquals(5_800L, processor.takeHeldMs())
        pass(60_000L)
        assertEquals(0L, processor.takeHeldMs())
    }

    @Test
    fun workThatNeverEndsLetsGoAtItsLimit() {
        processor.begin(ProcessorWork.DELIVERY)
        processor.hold(ProcessorWork.ALARM)
        pass(ProcessorWork.DELIVERY.limitMs)
        assertFalse(lock.held)
        assertEquals(ProcessorWork.DELIVERY.limitMs, processor.takeHeldMs())
    }

    @Test
    fun endingTwiceOrLaterThanTheHandOverChangesNothing() {
        beginProven()
        val work = processor.begin(ProcessorWork.DELIVERY)
        processor.end(work, afterMs = 500L)
        pass(2_000L)
        processor.end(work)
        processor.end(null)
        processor.end(processor.begin(ProcessorWork.READING))
        assertFalse(lock.held)
        assertEquals(0, uncovered)
    }

    @Test
    fun aPhoneProvesItselfBeforeItMaySleep() {
        processor.beginCapture(null, VERSION)
        assertEquals(CaptureProcessor.BECAUSE_PROVING, processor.coversRecording)
        deliverFor(CaptureProcessor.PROOF_MS - 30_000L)
        assertTrue(lock.held)
        deliverFor(30_000L)
        assertNull(processor.coversRecording)
        assertFalse(lock.held)

        // Known from now on, also after a restart, until the app is updated.
        processor.endCapture()
        processor = create()
        processor.beginCapture(null, VERSION)
        assertNull(processor.coversRecording)
        processor.beginCapture(null, VERSION + 1)
        assertEquals(CaptureProcessor.BECAUSE_PROVING, processor.coversRecording)
    }

    @Test
    fun atAStopFewDeliveriesAreProofEnoughAfterAWhile() {
        processor.beginCapture(null, VERSION)
        pass(CaptureProcessor.PROOF_MS)
        processor.alarm(0L)
        assertTrue(lock.held)
        pass(CaptureProcessor.PROOF_MS * 2L)
        processor.alarm(0L)
        assertFalse(lock.held)
    }

    /** The minute's upkeep, as the service runs it. */
    private fun keepUpFor(ms: Long) {
        repeat((ms / 60_000L).toInt()) {
            pass(60_000L)
            val work = processor.begin(ProcessorWork.UPKEEP)
            processor.needs()
            processor.upkeep()
            processor.end(work)
        }
    }

    @Test
    fun atAQuietStopTheProofEndsWithoutAFixOrACheck() {
        // On a table no fix arrives, and the check is put off every minute
        // for as long as the lock keeps the phone awake.
        processor.beginCapture(null, VERSION)
        keepUpFor(CaptureProcessor.PROOF_MS * 3L - 60_000L)
        assertTrue(lock.held)
        keepUpFor(60_000L)
        assertNull(processor.coversRecording)
        assertFalse(lock.held)
        assertEquals(0, uncovered)
    }

    @Test
    fun newSettingsDoNotStartTheProofAgain() {
        processor.beginCapture(null, VERSION)
        deliverFor(CaptureProcessor.PROOF_MS - 30_000L)
        processor.beginCapture(null, VERSION)
        assertEquals(CaptureProcessor.BECAUSE_PROVING, processor.coversRecording)
        deliverFor(30_000L)
        assertNull(processor.coversRecording)

        // A capture that began again proves itself from its start.
        processor.endCapture()
        processor.beginCapture(null, VERSION + 1)
        deliverFor(CaptureProcessor.PROOF_MS - 30_000L)
        assertEquals(CaptureProcessor.BECAUSE_PROVING, processor.coversRecording)
    }

    @Test
    fun workNobodyCoveredKeepsTheLock() {
        processor.beginCapture(null, VERSION)
        deliver()
        processor.needs()
        assertEquals(1, uncovered)
        assertEquals(CaptureProcessor.BECAUSE_UNCOVERED, processor.coversRecording)
        deliverFor(CaptureProcessor.PROOF_MS * 2L)
        assertTrue(lock.held)
        assertEquals(CaptureProcessor.BECAUSE_UNCOVERED, CaptureProcessor.foundOut(preferences))
    }

    @Test
    fun aSlowNetworkIsNoReasonToKeepThePhoneAwake() {
        processor.beginCapture(null, VERSION)
        for (work in listOf(ProcessorWork.UPLOAD, ProcessorWork.REQUEST, ProcessorWork.START)) {
            val token = processor.begin(work)
            pass(work.limitMs * 4L)
            processor.end(token)
        }
        assertEquals(0, uncovered)
        assertEquals(CaptureProcessor.BECAUSE_PROVING, processor.coversRecording)
        deliverFor(CaptureProcessor.PROOF_MS)
        assertNull(processor.coversRecording)
    }

    @Test
    fun workThatOutlivesItsLimitWasNotCovered() {
        processor.beginCapture(null, VERSION)
        val work = processor.begin(ProcessorWork.DELIVERY)
        pass(ProcessorWork.DELIVERY.limitMs + 1L)
        processor.end(work)
        assertEquals(1, uncovered)
        assertEquals(CaptureProcessor.BECAUSE_UNCOVERED, processor.coversRecording)
    }

    @Test
    fun lateFixesBringTheLockBackForAWeek() {
        beginProven()
        deliverFor(5L * 60_000L)
        repeat(2) {
            pass(30_000L)
            deliver(ageMs = 20_000L)
        }
        assertNull(processor.coversRecording)
        pass(30_000L)
        deliver(ageMs = 20_000L)
        assertEquals(CaptureProcessor.BECAUSE_LATE_FIXES, processor.coversRecording)
        assertTrue(lock.held)

        processor.endCapture()
        assertFalse(lock.held)
        pass(CaptureProcessor.RETURN_MS - 60_000L)
        processor.beginCapture(null, VERSION)
        assertEquals(CaptureProcessor.BECAUSE_LATE_FIXES, processor.coversRecording)
        processor.endCapture()
        pass(60_000L)
        processor.beginCapture(null, VERSION)
        assertEquals(CaptureProcessor.BECAUSE_PROVING, processor.coversRecording)
    }

    @Test
    fun aFewLateFixesAmongManyAreNormal() {
        beginProven()
        repeat(2_000) { index ->
            pass(5_000L)
            // 3 of 120 within ten minutes.
            deliver(ageMs = if (index % 40 == 0) 20_000L else 2_000L)
        }
        assertNull(processor.coversRecording)
    }

    @Test
    fun oneFixThatIsFarTooLateIsEnough() {
        beginProven()
        deliver(ageMs = CaptureProcessor.FAR_TOO_LATE_MS, allowedMs = 60_000L)
        assertNull(processor.coversRecording)
        deliver(ageMs = CaptureProcessor.FAR_TOO_LATE_MS + 1L, allowedMs = 60_000L)
        assertEquals(CaptureProcessor.BECAUSE_LATE_FIXES, processor.coversRecording)
    }

    @Test
    fun twoLateAlarmsBringTheLockBack() {
        beginProven()
        processor.alarm(CaptureMeter.LATE_ALARM_MS)
        processor.alarm(CaptureMeter.LATE_ALARM_MS + 1L)
        assertNull(processor.coversRecording)
        processor.alarm(CaptureMeter.LATE_ALARM_MS + 1L)
        assertEquals(CaptureProcessor.BECAUSE_LATE_ALARMS, processor.coversRecording)
    }

    @Test
    fun aProviderThatAnswersOnlyAPhoneThatIsAwakeBringsTheLockBack() {
        beginProven()
        // Nothing to see of the sky: no answer while the phone waits awake.
        processor.asksSilentProvider(sleptMs = 200_000L)
        assertTrue(lock.held)
        pass(ProcessorWork.SILENCE.limitMs)
        assertFalse(lock.held)
        pass(200_000L)
        deliver()
        // The phone was awake during the silence.
        processor.asksSilentProvider(sleptMs = 1_000L)
        assertFalse(lock.held)
        deliver()
        assertNull(processor.coversRecording)

        repeat(2) {
            assertNull(processor.coversRecording)
            processor.asksSilentProvider(sleptMs = 200_000L)
            pass(3_000L)
            deliver()
        }
        assertEquals(CaptureProcessor.BECAUSE_SILENT_ASLEEP, processor.coversRecording)
        assertEquals(0, uncovered)
    }

    @Test
    fun someRoutesKeepTheLockForAsLongAsTheyRecord() {
        processor.beginCapture(CaptureProcessor.BECAUSE_OLDER_ROUTE, VERSION)
        val calls = lock.calls
        deliverFor(CaptureProcessor.PROOF_MS * 2L)
        processor.needs()
        deliver(ageMs = 900_000L)
        assertEquals(CaptureProcessor.BECAUSE_OLDER_ROUTE, processor.coversRecording)
        assertEquals("the lock is asked for once", calls, lock.calls)
        assertEquals(0, uncovered)
        assertNull(CaptureProcessor.foundOut(preferences))
        processor.endCapture()
        assertFalse(lock.held)
        assertEquals(CaptureProcessor.PROOF_MS * 2L, processor.takeHeldMs())
    }

    @Test
    fun theEndOfACaptureLeavesOnlyWhatEndsTheRoute() {
        beginProven()
        val delivery = processor.begin(ProcessorWork.DELIVERY)
        val stop = processor.begin(ProcessorWork.STOP)
        processor.endCapture()
        assertTrue(lock.held)
        processor.end(delivery)
        processor.end(stop)
        assertFalse(lock.held)
        processor.begin(ProcessorWork.START)
        processor.close()
        assertFalse(lock.held)
        assertEquals(0, uncovered)
    }

    private companion object {
        const val VERSION = 42L
    }
}
