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
    @Test fun lockAndUnlockInsideOneCallStillCounts() {
        var now = Duration.ZERO
        val budget = EjsPlaybackBudget { now }
        budget.run {
            budget.backgrounded = true
            now += 9.seconds
            budget.backgrounded = false
        }
        budget.backgrounded = true
        assertNull(budget.run<String> { error("over budget after relock") })
    }

    @Test fun foregroundWorkDoesNotBlockTheFirstCachedBackgroundLookup() {
        var now = Duration.ZERO
        val budget = EjsPlaybackBudget { now }
        budget.run(requiresForeground = true) { now += 12.seconds; "ready" }
        budget.backgrounded = true
        assertEquals("cached", budget.run { "cached" })
    }

    @Test fun backgroundUsesCachedScriptAcrossLocks() = runBlocking {
        val engine = QuickJsEngine()
        val solver = EjsChallengeSolver(engine, InnerTubeLogger.NONE)
        solver.cachePreprocessedPlayer("test", "_result.n = x => x.toUpperCase();")
        try {
            for (locked in listOf(false, true, true, false, true)) {
                EjsPlayback.backgrounded = locked
                val out = solver.solve("test", { error("unexpected cache miss") }, listOf("n" to listOf("fixture")))
                assertEquals("FIXTURE", out.nByChallenge["fixture"])
            }
        } finally {
            EjsPlayback.backgrounded = false
            engine.dispose()
        }
    }

    @Test fun exhaustedBudgetAlsoStopsScriptSetupAndFunctionCalls() = runBlocking {
        var now = Duration.ZERO
        val budget = EjsPlaybackBudget { now }
        val engine = QuickJsEngine(budget)
        try {
            engine.initialize()
            engine.execute("globalThis.fixture = x => x.toUpperCase();")
            budget.backgrounded = true
            budget.run { now += 9.seconds; "done" }
            assertNull(engine.callFunction("fixture", "test"))
            assertFailsWith<IllegalStateException> { engine.execute("globalThis.fixture = null;") }
            budget.backgrounded = false
            assertEquals("TEST", engine.callFunction("fixture", "test"))
        } finally {
            engine.dispose()
        }
    }

    @Test fun backgroundMissDoesNotLoadFullPlayerAndForegroundCanRetry() = runBlocking {
        val engine = QuickJsEngine()
        val solver = EjsChallengeSolver(engine, InnerTubeLogger.NONE)
        var loads = 0
        suspend fun request() = solver.solve("test", { loads++; null }, listOf("n" to listOf("test")))
        try {
            EjsPlayback.backgrounded = true
            repeat(10) { request() }
            assertEquals(0, loads)
            EjsPlayback.backgrounded = false
            request()
            assertEquals(1, loads)
        } finally {
            EjsPlayback.backgrounded = false
            engine.dispose()
        }
    }

    @Test fun cachedWorkIsBoundedEvenAfterFailureAndRecovers() {
        var now = Duration.ZERO
        val budget = EjsPlaybackBudget { now }.apply { backgrounded = true }
        assertNull(budget.run<String>(requiresForeground = true) { error("cold parse") })
        assertEquals("cached", budget.run { now += 3.seconds; "cached" })
        assertFailsWith<IllegalStateException> {
            budget.run<String> { now += 6.seconds; error("evaluation failed") }
        }
        assertNull(budget.run<String> { error("over budget") })
        now += 1.seconds
        assertNull(budget.run<String> { error("rapid retry") })
        now += 60.seconds
        assertEquals("retry", budget.run { "retry" })
    }

    @Test fun lockDuringEvaluationChargesElapsedTimeAndUnlockRestoresColdPath() {
        var now = Duration.ZERO
        val budget = EjsPlaybackBudget { now }
        budget.run(requiresForeground = true) { budget.backgrounded = true; now += 10.seconds; "done" }
        assertNull(budget.run<String> { error("over budget") })
        budget.backgrounded = false
        assertEquals("foreground", budget.run(requiresForeground = true) { "foreground" })
    }
}
