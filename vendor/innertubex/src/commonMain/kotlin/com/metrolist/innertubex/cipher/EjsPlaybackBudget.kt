package com.metrolist.innertubex.cipher

import kotlin.concurrent.atomics.AtomicBoolean
import kotlin.concurrent.atomics.ExperimentalAtomicApi
import kotlin.time.Duration
import kotlin.time.Duration.Companion.seconds
import kotlin.time.TimeSource

/** Shared across session changes and retries. Only the lifecycle flag crosses threads. */
@OptIn(ExperimentalAtomicApi::class)
object EjsPlayback {
    private val background = AtomicBoolean(false)
    fun setBackgrounded(value: Boolean) = background.store(value)
    internal val backgrounded get() = background.load()
    private val origin = TimeSource.Monotonic.markNow()
    internal val budget = EjsPlaybackBudget({ backgrounded }) { origin.elapsedNow() }
}

/**
 * Confined to QuickJsEngine's single dispatcher. iOS has killed background playback
 * at 48 CPU seconds in a minute. Reserve most of that for decoding and playback.
 * We can gate entry to synchronous JavaScriptCore, not interrupt a running call.
 */
internal class EjsPlaybackBudget(
    private val backgrounded: () -> Boolean,
    private val now: () -> Duration,
) {
    private class Charge(val second: Long, var elapsed: Duration)
    private val charges = ArrayDeque<Charge>()

    fun <T> run(requiresForeground: Boolean = false, evaluate: () -> T): T? {
        val started = now()
        while (charges.isNotEmpty() && started.inWholeSeconds - charges.first().second > 60) {
            charges.removeFirst()
        }
        if (backgrounded()) {
            if (requiresForeground) return null
            val spent = charges.fold(Duration.ZERO) { total, charge -> total + charge.elapsed }
            if (spent >= 8.seconds) return null
        }
        try {
            return evaluate()
        } finally {
            // Count the whole minute, including a lock and unlock inside a
            // synchronous evaluation. Only background calls are throttled.
            val finished = now()
            val second = finished.inWholeSeconds
            if (charges.lastOrNull()?.second != second) charges.addLast(Charge(second, Duration.ZERO))
            charges.last().elapsed += finished - started
        }
    }
}
