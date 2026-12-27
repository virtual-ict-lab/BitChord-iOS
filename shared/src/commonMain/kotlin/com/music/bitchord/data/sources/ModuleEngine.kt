package com.music.bitchord.data.sources

import kotlinx.coroutines.suspendCancellableCoroutine
import kotlin.concurrent.Volatile
import kotlin.coroutines.resume

/**
 * Source discovery and authorization live in the registry. The Apple host
 * serializes access to [ModuleScriptRuntime] and owns the HTTP sessions.
 * A queued request must still belong to the same enabled source instance.
 */
object ModuleEngine {

    interface Impl {
        /** Release the old interpreter pools when this source is disabled or replaced. */
        fun revoke(namespace: String)

        /** Tracks the module holds for [query], as raw JSON rows. */
        fun search(moduleId: String, scriptUrl: String, query: String, tier: String?, owner: ModuleSource, callback: RowsCallback)

        /** A playable URL for one of the module's own track ids, as raw JSON. */
        fun stream(moduleId: String, scriptUrl: String, trackId: String, tier: String?, owner: ModuleSource, callback: StreamCallback)
    }

    fun interface RowsCallback {
        fun onResult(json: String?, error: String?)
    }

    fun interface StreamCallback {
        fun onResult(json: String?, error: String?)
    }

    @Volatile
    private var impl: Impl? = null

    fun setImpl(value: Impl?) {
        impl = value
    }

    internal fun revoke(namespace: String) {
        impl?.revoke(namespace)
    }

    internal suspend fun search(owner: ModuleSource, entry: ModuleEntry, query: String, tier: String?): List<ModuleRow> {
        if (!owner.allowsExecution()) return emptyList()
        val bridge = impl ?: return emptyList()
        val raw: String? = suspendCancellableCoroutine { cont ->
            val done = RowsCallback { json, _ -> if (cont.isActive) cont.resume(json) }
            bridge.search(owner.poolId(entry), entry.download, query, tier, owner, done)
        }
        return raw?.takeIf { owner.allowsExecution() }?.let { ModuleEngineJson.decodeRows(it) }.orEmpty()
    }

    internal suspend fun stream(
        owner: ModuleSource,
        entry: ModuleEntry,
        trackId: String,
        tier: String?,
    ): ModuleStream? {
        if (!owner.allowsExecution()) return null
        val bridge = impl ?: return null
        val raw: String? = suspendCancellableCoroutine { cont ->
            val done = StreamCallback { json, _ -> if (cont.isActive) cont.resume(json) }
            bridge.stream(owner.poolId(entry), entry.download, trackId, tier, owner, done)
        }
        return raw?.takeIf { owner.allowsExecution() }?.let { ModuleEngineJson.decodeStream(it) }
    }

}
