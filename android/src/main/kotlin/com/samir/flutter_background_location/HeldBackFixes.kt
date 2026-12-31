package com.samir.flutter_background_location

/**
 * Tells whether a flush has brought the positions Play services held back.
 * They answer the flush and deliver the positions separately, and the answer
 * can come first (seen with 25.08): a pause that relied on it alone lost up to
 * half a minute of the route.
 */
internal class HeldBackFixes {
    // Written on the provider's thread, read on the main thread.
    @Volatile
    private var newestMs: Long? = null

    /** Another capture begins; what an earlier one delivered says nothing. */
    fun reset() {
        newestMs = null
    }

    /** Takes the times of one delivery's positions, since boot. */
    fun onDelivery(timesMs: List<Long>) {
        val newest = timesMs.maxOrNull() ?: return
        val before = newestMs
        if (before == null || newest > before) newestMs = newest
    }

    /** How old the newest position of this capture is at [nowMs]; null without one. */
    fun newestAgeMs(nowMs: Long): Long? = newestMs?.let { (nowMs - it).coerceAtLeast(0L) }

    /**
     * Whether Play services may hold back positions of the request [plan], so
     * that a flush brings something. Those of 2021 (21.42) are asked to hold
     * back nothing ([BatchCheck.handsOverOnlyTheNewest]), and can answer a
     * flush only after seconds: a pause then waited until its limit, which
     * leaves no time to ask for the last fix ([FinalFix]).
     */
    fun mayBeHeldBack(plan: LocationRequestPlan?): Boolean =
        plan == null || plan.maxUpdateDelayMs > 0L

    /**
     * Whether positions can still be on their way at [nowMs]. Without GPS they
     * never come, so nobody should wait for them for long.
     */
    fun mayBeOnTheirWay(plan: LocationRequestPlan, nowMs: Long): Boolean {
        if (plan.maxUpdateDelayMs <= plan.providerIntervalMs) return false
        val newest = newestMs ?: return true
        return nowMs - newest > plan.providerIntervalMs + POSITION_AGE_MS
    }

    private companion object {
        /** How old a position can be when the provider gets it. */
        const val POSITION_AGE_MS = 1_000L
    }
}
