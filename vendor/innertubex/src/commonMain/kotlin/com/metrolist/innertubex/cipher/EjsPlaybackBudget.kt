package com.metrolist.innertubex.cipher

import kotlin.concurrent.atomics.AtomicReference
import kotlin.concurrent.atomics.ExperimentalAtomicApi
import kotlin.time.Duration
import kotlin.time.Duration.Companion.seconds
import kotlin.time.TimeSource

/** Shared across session changes and retries. Only the lifecycle flag crosses threads. */
object EjsPlayback {
    private val origin = TimeSource.Monotonic.markNow()
    internal val budget = EjsPlaybackBudget { origin.elapsedNow() }
    var backgrounded: Boolean
        get() = budget.backgrounded
        set(value) { budget.backgrounded = value }
}

/**
 * Confined to QuickJsEngine's single dispatcher. iOS has killed background playback
 * at 48 CPU seconds in a minute. Reserve most of that for decoding and playback.
 * We can gate entry to synchronous JavaScriptCore, not interrupt a running call.
 */
@OptIn(ExperimentalAtomicApi::class)
internal class EjsPlaybackBudget(private val now: () -> Duration) {
    private class Phase(val backgrounded: Boolean)
    private val phase = AtomicReference(Phase(false))
    var backgrounded: Boolean
        get() = phase.load().backgrounded
        set(value) {
            // Lifecycle writes arrive serially from the main actor.
            if (value != backgrounded) phase.store(Phase(value))
        }

    private class Charge(val second: Long, var elapsed: Duration)
    private val charges = ArrayDeque<Charge>()

    fun <T> run(requiresForeground: Boolean = false, evaluate: () -> T): T? {
        val initial = phase.load()
        val started = now()
        while (charges.isNotEmpty() && started.inWholeSeconds - charges.first().second > 60) {
            charges.removeFirst()
        }
        if (initial.backgrounded) {
            if (requiresForeground) return null
            val spent = charges.fold(Duration.ZERO) { total, charge -> total + charge.elapsed }
            if (spent >= 8.seconds) return null
        }
        try {
            return evaluate()
        } finally {
            // Identity catches a lock and unlock inside one synchronous call.
            // Pure foreground work leaves the next cached lookup available.
            if (initial.backgrounded || phase.load() !== initial) {
                val finished = now()
                val second = finished.inWholeSeconds
                if (charges.lastOrNull()?.second != second) charges.addLast(Charge(second, Duration.ZERO))
                charges.last().elapsed += finished - started
            }
        }
    }
}
