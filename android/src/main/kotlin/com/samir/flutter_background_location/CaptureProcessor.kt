package com.samir.flutter_background_location

import android.content.Context
import android.content.SharedPreferences
import android.os.PowerManager

/** Work that needs the processor, and the longest it may take. */
internal enum class ProcessorWork(
    val limitMs: Long,
    /** Whether it goes on when the capture ends. */
    val outlivesCapture: Boolean = false,
    /**
     * Whether it may take longer than its limit without anything being wrong:
     * the recording doesn't depend on how long the network or Play services
     * need.
     */
    val mayRunOver: Boolean = false,
) {
    /** From a command to the running capture, with the check of the journal. */
    START(60_000L, outlivesCapture = true, mayRunOver = true),

    /** Storing the fixes of one delivery and handing them to the app. */
    DELIVERY(10_000L),

    /** An activity reading, steps, or a change of the phone's settings. */
    READING(10_000L),

    /** The minute's upkeep, and reading the step counter for it. */
    UPKEEP(5_000L),

    /** The 15-minute check, with time for the app to look after its own. */
    ALARM(5_000L),

    /** Until Play services have a new request, which the phone sleeps on. */
    REQUEST(10_000L, mayRunOver = true),

    /** The fresh fix after a stop. */
    PROBE(20_000L),

    /** The next heartbeat, which notices that a stop began. */
    STOP_ENTRY(65_000L),

    /** Repeating a location request that Play services refused. */
    RETRY(150_000L),

    /** Asking a silent provider again, and waiting for its answer. */
    SILENCE(60_000L),

    /** The last fixes and steps of a route. */
    STOP(10_000L, outlivesCapture = true),

    /** One batch the app uploads. */
    UPLOAD(30_000L, outlivesCapture = true, mayRunOver = true),
}

/**
 * When a recording keeps the processor awake. One wake lock used to cover the
 * whole recording, which costs a phone at a stop more than its GPS. Each piece
 * of [ProcessorWork] now holds that lock only for as long as it takes, and the
 * phone may sleep in between: Play services, the step counter and an alarm
 * wake it when there is something to do.
 *
 * Not every phone wakes in time, so nothing is taken for granted:
 *
 * - After an update of the app the lock covers the recording as before for
 *   [PROOF_MS], at a stop that delivers hardly anything for three times as
 *   long. It is let go only if everything done meanwhile was covered by a
 *   piece of work ([needs]). Fixes, the check and the minute's upkeep say
 *   that the time is over ([upkeep]): at a quiet stop only the last one runs.
 * - When fixes or alarms arrive late although nothing holds the lock, it
 *   covers the recording again, for this one and those of the next
 *   [RETURN_MS].
 *
 * Fixes arrive on the provider's thread, everything else on the main thread.
 */
internal class CaptureProcessor(
    private val lock: Lock,
    private val preferences: SharedPreferences,
    private val clock: () -> Long,
    private val wallClock: () -> Long,
    private val onUncovered: () -> Unit = {},
) {
    interface Lock {
        /** Holds the lock for [forMs] from now on, or without a limit. */
        fun hold(forMs: Long?)

        fun release()
    }

    class Token internal constructor(val work: ProcessorWork, internal var untilMs: Long) {
        internal var ended = false
    }

    private val tokens = ArrayList<Token>()
    private var capturing = false

    /** Why the lock covers the whole recording, a `BECAUSE_` code; else null. */
    @get:Synchronized
    var coversRecording: String? = null
        private set

    @get:Synchronized
    val isHeld: Boolean get() = heldUntilMs.let { it != null && it > clock() }

    // Long.MAX_VALUE without a limit, null when released.
    private var heldUntilMs: Long? = null
    private var countedFromMs = 0L
    private var heldMs = 0L

    private var appVersion = 0L
    private var provingSinceMs = 0L
    private var provingDeliveries = 0

    private data class Arrival(val atMs: Long, val late: Boolean)

    private val arrivals = ArrayDeque<Arrival>()
    private var lateAlarms = 0
    private var silence: Token? = null
    private var wokenAnswers = 0

    /**
     * A capture begins. [because] says why the lock has to cover it, null when
     * the phone may sleep. [appVersion] changes with every update of the app.
     */
    @Synchronized
    fun beginCapture(because: String?, appVersion: Long) {
        // New settings for a capture that goes on leave its proof as it is.
        val proofGoesOn = capturing && coversRecording == BECAUSE_PROVING &&
            this.appVersion == appVersion
        capturing = true
        this.appVersion = appVersion
        arrivals.clear()
        lateAlarms = 0
        wokenAnswers = 0
        silence = null
        if (!proofGoesOn) {
            provingSinceMs = clock()
            provingDeliveries = 0
        }
        coversRecording = because ?: when (preferences.getLong(KEY_VERSION, Long.MIN_VALUE)) {
            appVersion -> returnedBecause()
            else -> BECAUSE_PROVING
        }
        apply()
    }

    @Synchronized
    fun endCapture() {
        capturing = false
        coversRecording = null
        silence = null
        tokens.removeAll { !it.work.outlivesCapture }
        apply()
    }

    /** The service ends; nothing is left to do. */
    @Synchronized
    fun close() {
        capturing = false
        coversRecording = null
        silence = null
        tokens.clear()
        apply()
    }

    @Synchronized
    fun begin(work: ProcessorWork, limitMs: Long = work.limitMs): Token {
        val token = Token(work, clock() + limitMs)
        tokens += token
        apply()
        return token
    }

    /** Holds the lock for the whole limit of [work], whose end nobody reports. */
    @Synchronized
    fun hold(work: ProcessorWork, limitMs: Long = work.limitMs) {
        begin(work, limitMs).ended = true
    }

    /**
     * [token]'s work is done; the lock stays for [afterMs] more, for what it
     * started elsewhere. Work that took longer than its limit was not covered.
     */
    @Synchronized
    fun end(token: Token?, afterMs: Long = 0L) {
        if (token == null || token.ended) return
        token.ended = true
        val now = clock()
        if (token.untilMs <= now) {
            if (tokens.remove(token) && !token.work.mayRunOver) uncovered()
        } else if (afterMs <= 0L) {
            tokens.remove(token)
        } else {
            token.untilMs = minOf(token.untilMs, now + afterMs)
        }
        apply()
    }

    /** Something runs that a sleeping phone would put off: work has to cover it. */
    @Synchronized
    fun needs() {
        val now = clock()
        if (tokens.none { it.untilMs > now }) uncovered()
    }

    /** A delivery whose oldest fix is [ageMs] old and may be [allowedMs]. */
    @Synchronized
    fun delivered(ageMs: Long, allowedMs: Long) {
        if (!capturing) return
        val now = clock()
        silence?.let { asked ->
            silence = null
            if (now < asked.untilMs) {
                tokens.remove(asked)
                apply()
                wokenAnswers += 1
                if (wokenAnswers >= WOKEN_ANSWERS_ALLOWED) return coverAgain(BECAUSE_SILENT_ASLEEP)
            }
        }
        if (coversRecording == BECAUSE_PROVING) {
            provingDeliveries += 1
            return prove(now)
        }
        if (coversRecording != null) return
        arrivals.addLast(Arrival(now, ageMs > allowedMs))
        while (now - arrivals.first().atMs > WINDOW_MS) arrivals.removeFirst()
        val late = arrivals.count { it.late }
        val often = late >= LATE_ARRIVALS && late * LATE_SHARE > arrivals.size
        if (often || ageMs > maxOf(FAR_TOO_LATE_MS, allowedMs * 2L)) coverAgain(BECAUSE_LATE_FIXES)
    }

    /** The check came [lateMs] after its time. */
    @Synchronized
    fun alarm(lateMs: Long) {
        if (!capturing) return
        if (coversRecording == BECAUSE_PROVING) return prove(clock())
        if (coversRecording != null || lateMs <= CaptureMeter.LATE_ALARM_MS) return
        lateAlarms += 1
        if (lateAlarms >= LATE_ALARMS_ALLOWED) coverAgain(BECAUSE_LATE_ALARMS)
    }

    /**
     * The minute's upkeep ran. At a quiet stop nothing else says that time
     * passed: no fix arrives, and the check is put off for as long as the
     * lock keeps the phone awake.
     */
    @Synchronized
    fun upkeep() {
        if (capturing && coversRecording == BECAUSE_PROVING) prove(clock())
    }

    /**
     * A silent provider is asked again. When it answers at once although it
     * was silent while the phone slept, sleeping is what kept it from
     * reporting. [sleptMs] is how long the phone slept during the silence.
     */
    @Synchronized
    fun asksSilentProvider(sleptMs: Long) {
        if (!capturing || coversRecording != null || sleptMs < SLEPT_MS) return
        silence?.let(tokens::remove)
        silence = begin(ProcessorWork.SILENCE).also { it.ended = true }
    }

    /** How long the lock was held since the last call. */
    @Synchronized
    fun takeHeldMs(): Long {
        count()
        return heldMs.also { heldMs = 0L }
    }

    private fun prove(now: Long) {
        val passed = now - provingSinceMs
        if (passed < PROOF_MS) return
        // At a stop hardly anything is delivered.
        if (provingDeliveries < PROOF_DELIVERIES && passed < PROOF_MS * 3L) return
        remember(null)
        coversRecording = null
        apply()
    }

    private fun uncovered() {
        if (!capturing) return
        when (coversRecording) {
            null -> onUncovered()
            BECAUSE_PROVING -> {
                onUncovered()
                coverAgain(BECAUSE_UNCOVERED)
            }
            else -> Unit
        }
    }

    private fun coverAgain(because: String) {
        coversRecording = because
        remember(because)
        apply()
    }

    /** What this version of the app found out on this phone. */
    private fun remember(because: String?) = preferences.edit()
        .putLong(KEY_VERSION, appVersion)
        .putLong(KEY_FOUND_AT, wallClock())
        .putString(KEY_BECAUSE, because)
        .apply()

    /** After [RETURN_MS] the phone may prove itself again. */
    private fun returnedBecause(): String? {
        val because = foundOut(preferences) ?: return null
        val since = wallClock() - preferences.getLong(KEY_FOUND_AT, 0L)
        return if (since in 0L until RETURN_MS) because else BECAUSE_PROVING
    }

    /** Brings the lock in line with the work at hand. */
    private fun apply() {
        val now = clock()
        // Work still running counts as uncovered once it ends, unless it never does.
        tokens.removeAll { it.untilMs <= if (it.ended) now else now - FORGOTTEN_MS }
        val until = when {
            coversRecording != null -> Long.MAX_VALUE
            else -> tokens.maxOfOrNull { it.untilMs }?.takeIf { it > now }
        }
        if (until == heldUntilMs) return
        count()
        val wasHeld = heldUntilMs != null
        heldUntilMs = until
        when {
            until == Long.MAX_VALUE -> lock.hold(null)
            until != null -> lock.hold(until - now)
            wasHeld -> lock.release()
        }
    }

    private fun count() {
        val now = clock()
        heldUntilMs?.let { heldMs += (minOf(now, it) - countedFromMs).coerceAtLeast(0L) }
        countedFromMs = now
    }

    companion object {
        /** The route was started with rules that kept the processor awake. */
        const val BECAUSE_OLDER_ROUTE = "older_route"

        /** Sensor fusion reads sensors that don't wake the phone. */
        const val BECAUSE_SENSOR_FUSION = "sensor_fusion"
        const val BECAUSE_PROVING = "proving"
        const val BECAUSE_UNCOVERED = "uncovered_work"
        const val BECAUSE_LATE_FIXES = "late_fixes"
        const val BECAUSE_LATE_ALARMS = "late_alarms"
        const val BECAUSE_SILENT_ASLEEP = "silent_while_asleep"

        /** For the app to store what it was handed; the journal has it anyway. */
        const val HAND_OVER_MS = 500L

        const val PROOF_MS = 10L * 60L * 1_000L
        const val PROOF_DELIVERIES = 20
        const val RETURN_MS = 7L * 24L * 60L * 60L * 1_000L

        /** More than 5 % late within ten minutes, but never a single one. */
        const val WINDOW_MS = 10L * 60L * 1_000L
        const val LATE_ARRIVALS = 3
        private const val LATE_SHARE = 20

        /** So late that one is enough. */
        const val FAR_TOO_LATE_MS = 2L * 60L * 1_000L
        const val LATE_ALARMS_ALLOWED = 2
        const val WOKEN_ANSWERS_ALLOWED = 2
        const val SLEPT_MS = 60_000L

        private const val FORGOTTEN_MS = 5L * 60L * 1_000L

        private const val KEY_VERSION = "processor_version"
        private const val KEY_FOUND_AT = "processor_found_at"
        private const val KEY_BECAUSE = "processor_because"

        /**
         * Why this phone keeps the processor awake during a recording; null
         * when it need not, or has not found out yet.
         */
        fun foundOut(preferences: SharedPreferences): String? =
            runCatching { preferences.getString(KEY_BECAUSE, null) }.getOrNull()
    }
}

/** The partial wake lock of the recording service. */
internal class CaptureWakeLock(context: Context) : CaptureProcessor.Lock {
    private val lock = (context.getSystemService(Context.POWER_SERVICE) as PowerManager)
        .newWakeLock(
            PowerManager.PARTIAL_WAKE_LOCK,
            "${context.packageName}:flutter_background_location:active_capture",
        )
        // Each call sets a new limit instead of adding one.
        .apply { setReferenceCounted(false) }

    override fun hold(forMs: Long?) {
        if (forMs == null) lock.acquire() else lock.acquire(forMs)
    }

    override fun release() {
        // Its limit can have ended it a moment before.
        runCatching { if (lock.isHeld) lock.release() }
    }
}
