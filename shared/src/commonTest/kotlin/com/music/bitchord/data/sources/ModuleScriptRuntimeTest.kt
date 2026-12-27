package com.music.bitchord.data.sources

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

class ModuleScriptRuntimeTest {
    private class Host(private val onPause: () -> Unit = {}) : ModuleScriptHost {
        val urls = mutableListOf<String>()
        val waits = mutableListOf<Int>()
        var lastBody: String? = null
        var lastMethod = ""
        var lastHeaders = ""

        override fun fetchText(url: String, method: String, headersJson: String, body: String?): String {
            urls += url
            lastMethod = method
            lastBody = body
            lastHeaders = headersJson
            return """{"ok":true,"status":200,"body":"{\"id\":\"fixture\"}"}"""
        }
        override fun pause(milliseconds: Int) {
            waits += milliseconds
            onPause()
        }
    }

    private fun withRuntime(script: String, run: (ModuleScriptRuntime, Host) -> Unit) {
        val runtime = ModuleScriptRuntime()
        try {
            val host = Host()
            assertTrue(runtime.initialize(script, host, 5_000))
            run(runtime, host)
        } finally {
            runtime.dispose()
            runtime.dispose()
            assertFalse(runtime.canReuse())
        }
    }

    @Test fun statefulPromisesAndBoundedPrimitives() = withRuntime("""
        let id;
        exports.searchTracks = async (q, limit, ctx) => {
            const r = await fetch('/list', {method:'POST', headers:{Accept:'text/plain'}, body:{q}});
            const row = await r.clone().json();
            await new Promise(done => setTimeout(v => { id = v; done(); }, 5, row.id));
            return [{id, limit, quality:ctx.settings.quality.value, title:atob(btoa(q))}];
        };
        exports.getTrackStreamUrl = async (key, quality, ctx) => ({
            url:id + key, quality, setting:ctx.settings.quality.value
        });
    """) { runtime, host ->
        val q = "雪❄🌻'\""
        assertEquals(
            """[{"id":"fixture","limit":50,"quality":"HIGH","title":"雪❄🌻'\""}]""",
            runtime.runExport("searchTracks", q, "HIGH", 5000),
        )
        assertEquals(listOf("/list"), host.urls)
        assertEquals(listOf(5), host.waits)
        assertEquals("POST", host.lastMethod)
        assertEquals("""{"q":"雪❄🌻'\""}""", host.lastBody)
        assertEquals("""{"Accept":"text/plain"}""", host.lastHeaders)
        assertTrue(runtime.canReuse())
        assertEquals(
            """{"url":"fixture2","quality":"LOSSLESS","setting":"LOSSLESS"}""",
            runtime.runExport("getTrackStreamUrl", "2", "LOSSLESS", 5000),
        )
    }

    @Test fun failedSetupAndComputationDeadlinesRetireTheEngine() {
        for (script in listOf("?", "throw new Error('fixture')", "let x = 0; for(let i=0;i<1e9;i++) x+=i; exports.searchTracks = () => x;")) {
            val runtime = ModuleScriptRuntime()
            try {
                assertFalse(runtime.initialize(script, Host(), 100))
                assertFalse(runtime.canReuse())
            } finally { runtime.dispose() }
        }
        withRuntime("exports.searchTracks = () => { let x=0; for(let i=0;i<1e9;i++) x+=i; return x; };") { vm, _ ->
            assertNull(vm.runExport("searchTracks", "", "", 100))
            assertFalse(vm.canReuse())
            assertNull(vm.runExport("searchTracks", "again", "", 200))
        }
        withRuntime("exports.searchTracks = () => [];") { vm, _ ->
            assertEquals("[]", vm.runExport("searchTracks", "", "", 2000))
        }
    }

    @Test fun unresolvedAndOversizedResultsCannotCarryOver() {
        for (body in listOf(
            "new Promise(() => {})", "'x'.repeat(4194305)", "'音'.repeat(1500000)",
            "new ArrayBuffer(24*1024*1024)", "Promise.reject('fixture')",
        )) {
            withRuntime("module.exports.searchTracks = () => " + body + ";") { vm, _ ->
                assertNull(vm.runExport("searchTracks", "", "", 5000))
                assertFalse(vm.canReuse())
            }
        }
    }

    @Test fun aRevokedRuntimeCannotServeOrInitializeAgain() {
        withRuntime("exports.searchTracks = () => fetch('/unused');") { vm, host ->
            vm.interrupt()
            assertFalse(vm.canReuse())
            assertNull(vm.runExport("searchTracks", "", "", 2000))
            assertTrue(host.urls.isEmpty())
            vm.interrupt()
        }
        val vm = ModuleScriptRuntime()
        vm.interrupt()
        assertFalse(vm.initialize("exports.searchTracks = () => [];", Host(), 2000))
        vm.dispose()
    }

    @Test fun revokingAnActiveEvaluationInterruptsTheWorker() = runBlocking {
        val entered = CompletableDeferred<Unit>()
        val vm = ModuleScriptRuntime()
        val worker = async(Dispatchers.Default) {
            try {
                val script = """
                    exports.searchTracks = () => {
                        setTimeout(() => {}, 1);
                        let x = 0;
                        for (let i = 0; i < 1e9; i++) x += i;
                        return x;
                    };
                """
                assertTrue(vm.initialize(script, Host { entered.complete(Unit) }, 5_000))
                vm.runExport("searchTracks", "", "", 20_000)
            } finally {
                vm.dispose()
            }
        }
        withTimeout(5_000) { entered.await() }
        vm.interrupt()
        assertNull(withTimeout(5_000) { worker.await() })
        assertFalse(vm.canReuse())
    }

    @Test fun nativeCallbacksArePrivateAndOperationsHaveIndependentBudgets() = withRuntime("""
        exports.searchTracks = async q => {
            for(let i=0; i<33; i++) await fetch('/fixture');
            return [q, typeof __fetchText, typeof __pause, typeof __encode, typeof __decode];
        };
    """) { vm, host ->
        assertNull(vm.runExport("searchTracks", "", "", 0))
        assertNull(vm.runExport("other", "", "", 1000))
        assertNull(vm.runExport("searchTracks", "x".repeat(65537), "", 1000))
        assertTrue(host.urls.isEmpty())
        repeat(2) {
            assertEquals(
                """["a\nb","undefined","undefined","undefined","undefined"]""",
                vm.runExport("searchTracks", "a\nb", "", 5000),
            )
            assertEquals((it + 1) * 32, host.urls.size)
            assertNull(host.lastBody)
            assertEquals("GET", host.lastMethod)
        }
    }
}
