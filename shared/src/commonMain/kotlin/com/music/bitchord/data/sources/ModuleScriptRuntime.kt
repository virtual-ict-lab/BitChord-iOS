package com.music.bitchord.data.sources

import com.dokar.quickjs.QuickJs
import com.dokar.quickjs.binding.function
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.Json
import kotlin.concurrent.Volatile
import kotlin.io.encoding.Base64
import kotlin.time.TimeSource

/** The only two operations a module can ask the platform for. Both run on its worker. */
interface ModuleScriptHost {
    fun fetchText(url: String, method: String, headersJson: String, body: String?): String
    fun pause(milliseconds: Int)
}

/**
 * One interpreter per checked-out engine. Serial access, including [dispose], belongs
 * to the Apple worker. No script exceptions cross the Kotlin/Native boundary.
 */
class ModuleScriptRuntime {
    @Volatile private var engine: QuickJs? = null
    @Volatile private var revoked = false
    private var initialized = false
    private var reusable = false
    private var requests = 0

    fun initialize(script: String, host: ModuleScriptHost, budgetMillis: Long): Boolean {
        if (revoked || initialized || budgetMillis <= 0 || script.length > SCRIPT_LIMIT) return false
        initialized = true
        try {
            val vm = QuickJs.create(Dispatchers.Default)
            engine = vm
            vm.memoryLimit = 16L * 1024 * 1024
            // Leave room for Kotlin, Foundation and a host call on an Apple worker stack.
            vm.maxStackSize = 192L * 1024
            vm.function("__fetchText") { args: Array<Any?> ->
                val url = args.getOrNull(0) as? String
                val method = args.getOrNull(1) as? String
                val headers = args.getOrNull(2) as? String
                val body = args.getOrNull(3) as? String
                if (url == null || method == null || headers == null || requests >= MAX_REQUESTS) {
                    REJECTED
                } else {
                    requests++
                    host.fetchText(url, method, headers, body)
                }
            }
            vm.function("__pause") { args: Array<Any?> ->
                val delay = (args.firstOrNull() as? Number)?.toInt()?.coerceIn(0, 10_000) ?: 0
                if (delay > 0) host.pause(delay)
                0
            }
            vm.function("__encode") { args: Array<Any?> ->
                val text = args.firstOrNull() as? String
                if (text == null || text.length > RESULT_LIMIT) "" else Base64.encode(text.encodeToByteArray())
            }
            vm.function("__decode") { args: Array<Any?> ->
                val text = args.firstOrNull() as? String
                if (text == null || text.length > RESULT_LIMIT) "" else runCatching {
                    Base64.Mime.decode(text).decodeToString(throwOnInvalidSequence = true)
                }.getOrDefault("")
            }
            if (evaluate(vm, budgetMillis, bootstrap + "\n__install(" + Json.encodeToString(script) + ");") == "ready" && !revoked) {
                reusable = true
                return true
            }
        } catch (_: Throwable) {
            // Do not log source text or values from the module.
        }
        dispose()
        return false
    }

    fun runExport(name: String, input: String, quality: String, budgetMillis: Long): String? {
        val vm = engine ?: return null
        if (!reusable || budgetMillis <= 0 || input.length > ARG_LIMIT ||
            name !in exports || quality !in qualities
        ) return null
        requests = 0
        val start = TimeSource.Monotonic.markNow()
        val budget = budgetMillis.coerceAtMost(MAX_EVAL_MS)
        try {
            val command = "__invoke(" + Json.encodeToString(name) + "," + Json.encodeToString(input) +
                "," + Json.encodeToString(quality) + ");"
            // QuickJS drains the microtask queue before returning. A bare Promise
            // would cross as a description, so read the completed scalar separately.
            if (evaluate(vm, budget, command) == "started") {
                val json = evaluate(vm, budget - start.elapsedNow().inWholeMilliseconds, "__take();")
                if (!revoked && json.isNotEmpty() && json.length <= RESULT_LIMIT && json.encodeToByteArray().size <= RESULT_LIMIT) {
                    reusable = vm.memoryUsage.mallocSize <= IDLE_LIMIT
                    return json
                }
            }
        } catch (_: Throwable) {
            // An interrupted or unresolved call must never complete inside the next one.
        }
        dispose()
        return null
    }

    fun canReuse(): Boolean = !revoked && reusable

    /** The only cross-thread operation. The worker still owns final disposal. */
    fun interrupt() {
        revoked = true
        try {
            engine?.interruptEvaluation()
        } catch (_: Throwable) {
            // Closing may already have won the race with revocation.
        }
    }

    fun dispose() {
        val vm = engine
        engine = null
        reusable = false
        try { vm?.close() } catch (_: Throwable) { /* Never propagate into Swift. */ }
    }

    private fun evaluate(vm: QuickJs, budgetMillis: Long, command: String): String {
        check(!revoked && budgetMillis > 0)
        vm.evaluationTimeoutMillis = budgetMillis.coerceAtMost(MAX_EVAL_MS)
        return runBlocking { vm.evaluate<String>(command) }
    }

    private companion object {
        const val MAX_EVAL_MS = 30_000L
        const val MAX_REQUESTS = 32
        const val SCRIPT_LIMIT = 2 * 1024 * 1024
        const val ARG_LIMIT = 64 * 1024
        const val RESULT_LIMIT = 4 * 1024 * 1024
        const val IDLE_LIMIT = 4L * 1024 * 1024
        const val REJECTED = """{"status":0,"ok":false,"body":""}"""
        val exports = setOf("searchTracks", "getTrackStreamUrl")
        val qualities = setOf("", "LOW", "HIGH", "LOSSLESS")

        // Remove the raw native callbacks before compiling any source. Only bounded
        // primitives may reach the native argument converter, even if the module
        // changes the global constructors or hands fetch() an object.
        val bootstrap = """
            (function (g) {
                'use strict';
                const send = g.__fetchText, pause = g.__pause, encode = g.__encode, decode = g.__decode;
                delete g.__fetchText;
                delete g.__pause;
                delete g.__encode;
                delete g.__decode;
                const parse = JSON.parse, stringify = JSON.stringify, text = String, number = Number;
                const finite = Number.isFinite, compile = Function, apply = Reflect.apply;
                function bounded(value, limit) {
                    const s = text(value);
                    if (s.length > limit) throw new Error('Input too large');
                    return s;
                }
                const empty = function () {};
                g.console = {log:empty, info:empty, warn:empty, error:empty, debug:empty};
                g.atob = value => decode(bounded(value, 4194304));
                g.btoa = value => encode(bounded(value, 4194304));
                g.clearTimeout = empty;
                g.setTimeout = function (fn, ms, ...args) {
                    const n = number(ms);
                    if (finite(n) && n > 0) pause(n < 10000 ? n : 10000);
                    if (typeof fn === 'function') apply(fn, undefined, args);
                    return 0;
                };
                g.AbortController = function () { this.signal = {aborted: false}; };
                g.AbortController.prototype.abort = function () { this.signal.aborted = true; };
                g.URL = function (url) {
                    this.href = text(url);
                    const parts = this.href.match(/^https?:\/\/([^/]+)(\/.*)?$/);
                    if (parts) { this.hostname = parts[1]; this.pathname = parts[2] || '/'; }
                };
                g.fetch = async function (url, options) {
                    const opt = options || {};
                    if (opt.signal && opt.signal.aborted) throw new Error('Aborted');
                    const h = opt.headers, b = opt.body;
                    const headers = typeof h === 'string' ? h : stringify(h || {});
                    const body = b == null ? null : bounded(typeof b === 'string' ? b : stringify(b), 4194304);
                    const endpoint = bounded(url, 16384);
                    const raw = parse(send(endpoint, bounded(opt.method || 'GET', 16), bounded(headers, 65536), body));
                    const resp = {
                        ok: raw.ok, status: raw.status, statusText: raw.ok ? 'OK' : 'Error', url: endpoint,
                        json: () => parse(raw.body), text: () => raw.body, blob: () => raw.body,
                        arrayBuffer: () => { throw new Error('Not implemented'); },
                        clone: () => resp, headers: {get: () => null}
                    };
                    return resp;
                };
                let loaded = false, busy = false, api, result = '';
                Object.defineProperties(g, {
                    __install: {value: function (source) {
                        if (loaded) return '';
                        loaded = true;
                        const mod = {exports: {}};
                        compile('module', 'exports', 'self', source)(mod, mod.exports, {});
                        api = mod.exports;
                        return api && (typeof api.searchTracks === 'function' ||
                            typeof api.getTrackStreamUrl === 'function') ? 'ready' : '';
                    }},
                    __invoke: {value: function (name, input, quality) {
                        if (busy || !api) return '';
                        busy = true;
                        result = '';
                        (async function () {
                            try {
                                const fn = api[name];
                                if (typeof fn !== 'function') return;
                                const ctx = {settings: quality ? {quality: {value: quality}} : {}};
                                const r = await fn(input, name === 'searchTracks' ? 50 : quality, ctx);
                                const value = typeof r === 'string' ? r : stringify(r);
                                if (typeof value === 'string' && value.length <= 4194304) result = value;
                            } catch (_) {
                                result = '';
                            }
                        })();
                        return 'started';
                    }},
                    __take: {value: function () {
                        const value = result;
                        result = '';
                        busy = false;
                        return value;
                    }}
                });
            })(globalThis);
        """.trimIndent()
    }
}
