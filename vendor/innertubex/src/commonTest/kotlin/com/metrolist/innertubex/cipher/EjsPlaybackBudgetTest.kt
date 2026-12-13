package com.metrolist.innertubex.cipher

import com.metrolist.innertubex.InnerTubeLogger
import kotlinx.coroutines.runBlocking
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertNull
import kotlin.time.Duration
import kotlin.time.Duration.Companion.seconds

class EjsPlaybackBudgetTest {
    @Test fun backgroundMissDoesNotLoadFullPlayerAndForegroundCanRetry() = runBlocking {
        val engine = QuickJsEngine()
        val solver = EjsChallengeSolver(engine, InnerTubeLogger.NONE)
        var loads = 0
        suspend fun request() = solver.solve("test", { loads++; null }, listOf("n" to listOf("test")))
        try {
            EjsPlayback.setBackgrounded(true)
            repeat(10) { request() }
            assertEquals(0, loads)
            EjsPlayback.setBackgrounded(false)
            request()
            assertEquals(1, loads)
        } finally {
            EjsPlayback.setBackgrounded(false)
            engine.dispose()
        }
    }

    @Test fun cachedWorkIsBoundedEvenAfterFailureAndRecovers() {
        var now = Duration.ZERO
        val budget = EjsPlaybackBudget({ true }) { now }
        assertNull(budget.run(preprocessed = false) { error("cold parse") })
        assertEquals("cached", budget.run(true) { now += 3.seconds; "cached" })
        assertFailsWith<IllegalStateException> {
            budget.run(true) { now += 6.seconds; error("evaluation failed") }
        }
        assertNull(budget.run(true) { error("over budget") })
        now += 1.seconds
        assertNull(budget.run(true) { error("rapid retry") })
        now += 60.seconds
        assertEquals("retry", budget.run(true) { "retry" })
    }

    @Test fun lockDuringEvaluationChargesElapsedTimeAndUnlockRestoresColdPath() {
        var locked = false
        var now = Duration.ZERO
        val budget = EjsPlaybackBudget({ locked }) { now }
        budget.run(false) { locked = true; now += 10.seconds; "done" }
        assertNull(budget.run(true) { error("over budget") })
        locked = false
        assertEquals("foreground", budget.run(false) { "foreground" })
    }
}
