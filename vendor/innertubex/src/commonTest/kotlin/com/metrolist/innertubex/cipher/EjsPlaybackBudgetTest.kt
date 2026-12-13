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
    @Test fun backgroundUsesCachedScriptAcrossLocks() = runBlocking {
        val engine = QuickJsEngine()
        val solver = EjsChallengeSolver(engine, InnerTubeLogger.NONE)
        solver.cachePreprocessedPlayer("test", "_result.n = x => x.toUpperCase();")
        try {
            for (locked in listOf(false, true, true, false, true)) {
                EjsPlayback.setBackgrounded(locked)
                val out = solver.solve("test", { error("unexpected cache miss") }, listOf("n" to listOf("fixture")))
                assertEquals("FIXTURE", out.nByChallenge["fixture"])
            }
        } finally {
            EjsPlayback.setBackgrounded(false)
            engine.dispose()
        }
    }

    @Test fun exhaustedBudgetAlsoStopsScriptSetupAndFunctionCalls() = runBlocking {
        var locked = false
        var now = Duration.ZERO
        val budget = EjsPlaybackBudget({ locked }) { now }
        val engine = QuickJsEngine(budget)
        try {
            engine.initialize()
            engine.execute("globalThis.fixture = x => x.toUpperCase();")
            locked = true
            budget.run { now += 9.seconds; "done" }
            assertNull(engine.callFunction("fixture", "test"))
            assertFailsWith<IllegalStateException> { engine.execute("globalThis.fixture = null;") }
            locked = false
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
        var locked = false
        var now = Duration.ZERO
        val budget = EjsPlaybackBudget({ locked }) { now }
        budget.run(requiresForeground = true) { locked = true; now += 10.seconds; "done" }
        assertNull(budget.run<String> { error("over budget") })
        locked = false
        assertEquals("foreground", budget.run(requiresForeground = true) { "foreground" })
    }
}
