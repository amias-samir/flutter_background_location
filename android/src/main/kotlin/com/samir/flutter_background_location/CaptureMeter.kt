package com.samir.flutter_background_location

import android.content.SharedPreferences

/**
 * What recording cost the phone, day by day, for the support report: how long
 * it recorded, kept the processor awake, let the phone sleep and asked for
 * fewer fixes at stops, and how late fixes and alarms arrived. Times and counts only; nothing says
 * where the phone was.
 *
 * Fixes arrive on the provider's thread, everything else on the main thread.
 */
internal class CaptureMeter(private val preferences: SharedPreferences) {
    /** One UTC day. Every time is in milliseconds. */
    data class Day(
        val epochDay: Long,
        val recordingMs: Long = 0L,
        val processorHeldMs: Long = 0L,
        val stopProfileMs: Long = 0L,
        val deliveries: Long = 0L,
        val lateDeliveries: Long = 0L,
        val slowestDeliveryMs: Long = 0L,
        val alarms: Long = 0L,
        val lateAlarms: Long = 0L,
        val slowestAlarmMs: Long = 0L,
        val lowPowerMs: Long = 0L,
        val satelliteWakes: Long = 0L,
        val lateSatelliteWakes: Long = 0L,
        val slowestSatelliteWakeMs: Long = 0L,
        val asleepMs: Long = 0L,
        val uncoveredWork: Long = 0L,
    ) {
        fun toMap(): Map<String, Long> = KEYS.zip(values()).toMap()

        internal fun values(): List<Long> = listOf(
            epochDay, recordingMs, processorHeldMs, stopProfileMs, deliveries,
            lateDeliveries, slowestDeliveryMs, alarms, lateAlarms, slowestAlarmMs,
            lowPowerMs, satelliteWakes, lateSatelliteWakes, slowestSatelliteWakeMs,
            asleepMs, uncoveredWork,
        )

        companion object {
            private val KEYS = listOf(
                "epochDay", "recordingMs", "processorHeldMs", "stopProfileMs", "deliveries",
                "lateDeliveries", "slowestDeliveryMs", "alarms", "lateAlarms", "slowestAlarmMs",
                "lowPowerMs", "satelliteWakes", "lateSatelliteWakes", "slowestSatelliteWakeMs",
                "asleepMs", "uncoveredWork",
            )

            fun of(values: List<Long>): Day? = if (values.size != KEYS.size) {
                null
            } else {
                Day(
                    values[0], values[1], values[2], values[3], values[4],
                    values[5], values[6], values[7], values[8], values[9],
                    values[10], values[11], values[12], values[13], values[14],
                    values[15],
                )
            }
        }
    }

    private data class State(
        val recording: Boolean = false,
        val stopProfile: Boolean = false,
        val lowPower: Boolean = false,
    )

    private val days = ArrayDeque<Day>().apply { addAll(stored(preferences)) }
    private var state = State()
    private var countedUntilMs = 0L

    // How long the phone has slept since it was started.
    private var sleptUntilNowMs: Long? = null

    /**
     * What holds from now on. The time since the last call counts as what held
     * until now. [nowMs] is the time since boot, [wallMs] the phone's clock.
     */
    @Synchronized
    fun note(
        recording: Boolean,
        stopProfile: Boolean,
        lowPower: Boolean,
        nowMs: Long,
        wallMs: Long,
    ) {
        count(nowMs, wallMs)
        state = State(
            recording = recording,
            stopProfile = recording && stopProfile,
            lowPower = recording && lowPower,
        )
    }

    /**
     * The app kept the processor awake for [heldMs] more. [sleptSinceBootMs]
     * is how long the phone has slept in all since it was started; what was
     * added while it recorded counts.
     */
    @Synchronized
    fun processor(heldMs: Long, sleptSinceBootMs: Long, wallMs: Long) {
        val slept = sleptUntilNowMs?.takeIf { state.recording }
            ?.let { (sleptSinceBootMs - it).coerceAtLeast(0L) } ?: 0L
        sleptUntilNowMs = sleptSinceBootMs
        if (heldMs == 0L && slept == 0L) return
        change(wallMs) {
            it.copy(processorHeldMs = it.processorHeldMs + heldMs, asleepMs = it.asleepMs + slept)
        }
    }

    /** Something ran that a sleeping phone would have put off. */
    @Synchronized
    fun uncoveredWork(wallMs: Long) = change(wallMs) {
        it.copy(uncoveredWork = it.uncoveredWork + 1L)
    }

    /** A delivery whose oldest fix is [ageMs] old and may be [allowedMs]. */
    @Synchronized
    fun delivered(ageMs: Long, allowedMs: Long, wallMs: Long) = change(wallMs) {
        it.copy(
            deliveries = it.deliveries + 1L,
            lateDeliveries = it.lateDeliveries + if (ageMs > allowedMs) 1L else 0L,
            slowestDeliveryMs = maxOf(it.slowestDeliveryMs, ageMs),
        )
    }

    /** An alarm that came [lateMs] after its time. */
    @Synchronized
    fun alarm(lateMs: Long, wallMs: Long) = change(wallMs) {
        it.copy(
            alarms = it.alarms + 1L,
            lateAlarms = it.lateAlarms + if (lateMs > LATE_ALARM_MS) 1L else 0L,
            slowestAlarmMs = maxOf(it.slowestAlarmMs, lateMs),
        )
    }

    /** Satellites answered [afterMs] after a low-power stop asked for them. */
    @Synchronized
    fun satellitesWoke(afterMs: Long, wallMs: Long) = change(wallMs) {
        it.copy(
            satelliteWakes = it.satelliteWakes + 1L,
            lateSatelliteWakes = it.lateSatelliteWakes +
                if (afterMs > StopSamplingPolicy.SLOW_WAKE_MS) 1L else 0L,
            slowestSatelliteWakeMs = maxOf(it.slowestSatelliteWakeMs, afterMs),
        )
    }

    /** Counts up to now and keeps it across a restart of the app. */
    @Synchronized
    fun save(nowMs: Long, wallMs: Long) {
        count(nowMs, wallMs)
        val text = days.joinToString(";") { it.values().joinToString(",") }
        runCatching { preferences.edit().putString(KEY_DAYS, text).apply() }
    }

    private fun count(nowMs: Long, wallMs: Long) {
        val passed = (nowMs - countedUntilMs).coerceAtLeast(0L)
        countedUntilMs = nowMs
        if (passed == 0L || !state.recording) return
        change(wallMs) {
            it.copy(
                recordingMs = it.recordingMs + passed,
                stopProfileMs = it.stopProfileMs + if (state.stopProfile) passed else 0L,
                lowPowerMs = it.lowPowerMs + if (state.lowPower) passed else 0L,
            )
        }
    }

    private fun change(wallMs: Long, by: (Day) -> Day) {
        val today = wallMs.floorDiv(DAY_MS)
        // A clock that was set back goes on counting on the newest day.
        if (days.isEmpty() || days.last().epochDay < today) days.addLast(Day(today))
        while (days.size > KEPT_DAYS) days.removeFirst()
        days.addLast(by(days.removeLast()))
    }

    companion object {
        const val PREFERENCES_NAME = "flutter_background_location_meter"
        const val KEPT_DAYS = 7
        const val LATE_ALARM_MS = 30L * 60L * 1_000L
        private const val DAY_MS = 24L * 60L * 60L * 1_000L
        private const val KEY_DAYS = "days"
        private const val SHORTEST_LATE_MS = 15_000L

        /** The days counted so far, oldest first. */
        fun stored(preferences: SharedPreferences): List<Day> =
            runCatching { preferences.getString(KEY_DAYS, null) }.getOrNull().orEmpty()
                .split(";")
                .mapNotNull { day -> Day.of(day.split(",").mapNotNull(String::toLongOrNull)) }
                .takeLast(KEPT_DAYS)

        /**
         * How old the oldest fix of a delivery may be when the provider was
         * asked to deliver within [maxUpdateDelayMs].
         */
        fun allowedAgeMs(maxUpdateDelayMs: Long): Long =
            maxOf(SHORTEST_LATE_MS, maxUpdateDelayMs * 2L)
    }
}
