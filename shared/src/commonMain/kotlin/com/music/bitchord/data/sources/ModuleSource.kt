package com.music.bitchord.data.sources

import com.music.bitchord.data.DebugLog
import com.music.bitchord.data.model.Song
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.supervisorScope
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import kotlinx.serialization.Serializable
import kotlin.concurrent.Volatile
import kotlin.time.Duration.Companion.minutes
import kotlin.time.TimeMark
import kotlin.time.TimeSource
import kotlin.uuid.Uuid

/**
 * Port of upstream `data/sources/ModuleSource.kt` — a module index, expressed
 * through [MusicSource].
 *
 * ## Why this is still a source kind
 *
 * The module protocol is the *legacy* one: a JSON index listing JS plugin
 * descriptors, each shipping a JavaScript file that exports `searchTracks()` and
 * `getTrackStreamUrl()`. [SourceKind.ADDON] exists to replace it, and an index
 * configured by an earlier build keeps working through this.
 *
 * Each approved source instance owns its own interpreter and cookie namespace.
 * A health check only reads the index. It cannot authorize module execution.
 *
 * ## Why it is a separate kind from [SourceKind.CUSTOM_MODULE] despite sharing
 * this implementation
 *
 * Only its rank differs. Two kinds sharing a position would have made the
 * user-dragged order between them unexpressible, and the kinds are separate
 * because one is offered by the sources screen and the other is not.
 */
class ModuleSource(override val config: SourceConfig) : MusicSource, ConfigBacked {

    private val searchSlots = Semaphore(4)
    private val namespace = Uuid.random().toString()
    private val released = CompletableDeferred<Unit>()

    internal fun poolId(entry: ModuleEntry): String = "$namespace:${entry.engineId}"

    /** Checked on the platform worker again before every request and callback. */
    fun allowsExecution(): Boolean = !released.isCompleted && SourceRegistry.isCurrentModule(this)

    /** Index and script downloads begin before a Swift interpreter pool exists.
     * Tie these requests to both their caller and this exact source instance. */
    internal suspend fun <T : Any> download(fetch: suspend () -> T?): T? = supervisorScope {
        if (released.isCompleted) return@supervisorScope null
        val request = async(start = CoroutineStart.LAZY) { fetch() }
        val registration = released.invokeOnCompletion { request.cancel() }
        try {
            request.await()?.takeUnless { released.isCompleted }
        } catch (cancelled: CancellationException) {
            currentCoroutineContext().ensureActive()
            if (!released.isCompleted) throw cancelled
            null
        } finally {
            registration.dispose()
        }
    }

    @Volatile
    private var index: List<ModuleEntry> = emptyList()

    @Volatile
    private var indexFetchedAt: TimeMark? = null

    override val configId: String get() = config.id
    override val kind: SourceKind get() = config.kind
    override val displayName: String get() = config.displayName

    /**
     * The index, fetched at most once per [INDEX_TTL].
     *
     * Cached because it is the cheap half of this protocol: one document that
     * changes almost never, against `searchTracks` and `getTrackStreamUrl` which
     * are live calls into somebody else's backend. Measured upstream, walking an
     * index's backends takes 7-13s, which is why [SourceKind.worthPrefetching] is
     * false for this kind — but the index itself is worth keeping.
     */
    private suspend fun entries(): List<ModuleEntry> {
        if (released.isCompleted) return emptyList()
        val url = SourceRegistry.baseUrlOf(config)
        if (url.isBlank()) return emptyList()
        val fetchedAt = indexFetchedAt
        if (index.isNotEmpty() && fetchedAt != null && fetchedAt.elapsedNow() < INDEX_TTL) {
            return index
        }
        val body = runCatching { download { sourceDocument(url, SourceBridge.INDEX_BYTES, 15_000) } }
            .onFailure {
                if (it is CancellationException) throw it
                DebugLog.w("Module index unreachable", it)
            }
            .getOrNull() ?: return if (released.isCompleted) emptyList() else index
        val parsed = SourceBridge.parseIndex(body, url).map { card ->
            ModuleEntry(card.id, card.download, config.id)
        }
        if (released.isCompleted) return emptyList()
        if (parsed.isNotEmpty()) {
            index = parsed
            indexFetchedAt = TimeSource.Monotonic.markNow()
        }
        return index
    }

    /**
     * The index reachable, and whether anything in it can actually search and
     * stream.
     *
     * An index whose entries all lack the two functions is a configuration error
     * rather than an outage, and saying so is the difference between a user fixing
     * a URL and a user waiting for a server that was never going to answer.
     */
    override suspend fun health(): SourceHealth {
        val url = SourceRegistry.baseUrlOf(config)
        if (url.isBlank()) return SourceHealth.Rejected("No module index configured")
        val found = runCatching { entries() }
            .getOrElse { failure ->
                if (failure is CancellationException) throw failure
                return SourceHealth.Unreachable("Index unreachable")
            }
        if (found.isEmpty()) return SourceHealth.Unreachable("Index listed no modules")
        val usable = found.count { it.download.isNotBlank() }
        if (usable == 0) return SourceHealth.Rejected("No module here ships an executable script")
        return SourceHealth.Ok("${found.size} module(s) · $usable executable")
    }

    /**
     * Every module in the index, at once.
     *
     * [waitForAll] is upstream's distinction and it is the right one: a fan-out
     * that cancels its stragglers is right while someone is staring at a paused
     * player, where a straggler costs more than the rows it would have added, and
     * wrong for the background pass that runs *during* playback and can afford the
     * slow catalogue that turns out to be the one holding the FLAC.
     *
     * The requests are issued on a scope that outlives this call — see
     * [com.music.bitchord.data.sources.module.SharedCalls] for why — so a cancelled
     * caller drops its await and nothing else.
     */
    override suspend fun search(
        query: String,
        limit: Int,
        waitForAll: Boolean,
        request: StreamRequest?,
    ): List<Song> {
        if (!allowsExecution()) return emptyList()
        val found = entries()
        if (found.isEmpty()) return emptyList()
        val results = coroutineScope {
            found
                .filter { it.download.isNotBlank() }
                .map { entry ->
                    async {
                        searchSlots.withPermit {
                            runCatching { ModuleEngine.search(this@ModuleSource, entry, query, request?.tier) }
                                .onFailure {
                                    if (it is CancellationException) throw it
                                    DebugLog.w("Module search failed", it)
                                }
                                .getOrDefault(emptyList())
                                .map { it.copy(id = entry.trackId(it.id)) }
                        }
                    }
                }
                .awaitAll()
        }
        if (!allowsExecution()) return emptyList()
        val rows = results.flatten()
        if (rows.isEmpty()) return emptyList()
        return rows
            .sortedByDescending { it.rank(request) }
            .take(limit.coerceAtLeast(0))
            .map { it.toSong(config.id) }
    }

    override suspend fun stream(trackId: String, request: StreamRequest): SourceStream? {
        if (!allowsExecution()) return null
        // The resolver already removed the outer src:<config>:: key. The inner key
        // identifies the exact module, even when two modules use the same track id.
        val (entry, rawId) = moduleRoute(entries(), trackId) ?: return null
        val answer = runCatching { ModuleEngine.stream(this, entry, rawId, request.tier) }
            .onFailure {
                if (it is CancellationException) throw it
                DebugLog.w("Module stream failed", it)
            }
            .getOrNull() ?: return null
        if (!allowsExecution() || answer.url.isBlank()) return null
        return SourceStream(
            url = answer.url,
            format = answer.toFormat(),
            headers = answer.headers,
            belowRequest = answer.belowRequest,
            durationSec = answer.durationSec,
            sourceConfigId = config.id,
        )
    }

    /** Everything held, dropped — see [AddonSource.release]. */
    fun release() {
        if (!released.complete(Unit)) return
        index = emptyList()
        indexFetchedAt = null
        ModuleEngine.revoke(namespace)
    }

    private companion object {
        val INDEX_TTL = 30.minutes
    }
}

/** One entry from a module index. */
internal data class ModuleEntry(
    val id: String,
    val download: String,
    val configId: String,
) {
    val engineId: String get() = "${configId.length}:$configId$id"
    fun trackId(raw: String): String = "module:${id.length}:$id$raw"
}

internal fun moduleRoute(entries: List<ModuleEntry>, trackId: String): Pair<ModuleEntry, String>? {
    if (trackId.isBlank()) return null
    val usable = entries.filter { it.download.isNotBlank() }
    if (!trackId.startsWith("module:")) {
        // Older queue entries held the unqualified provider id. Never guess between providers.
        val legacy = usable.singleOrNull() ?: usable.singleOrNull { trackId.startsWith("${it.id}:") }
        return legacy?.let { it to trackId }
    }
    val body = trackId.removePrefix("module:")
    val length = body.substringBefore(':').toIntOrNull() ?: return null
    val data = body.substringAfter(':', "")
    if (length <= 0 || length >= data.length) return null
    val id = data.take(length)
    val raw = data.drop(length).takeIf { it.isNotBlank() } ?: return null
    return usable.singleOrNull { it.id == id }?.let { it to raw }
}

/** What a module answered a search with, before it becomes a [Song]. */
@Serializable
internal data class ModuleRow(
    val id: String = "",
    val title: String = "",
    val artist: String = "",
    val album: String? = null,
    val durationSec: Int? = null,
    val artworkUrl: String? = null,
    val codec: String? = null,
    val kbps: Int? = null,
    val sampleRateHz: Int? = null,
    val bitDepth: Int? = null,
    val explicit: Boolean = false,
    val lossless: Boolean = false,
) {
    fun rank(request: StreamRequest?): Int {
        val losslessRow = lossless || codec?.lowercase() in LOSSY_FREE
        return when {
            request is StreamRequest.Lossless -> if (losslessRow) 10_000 else kbps ?: 0
            losslessRow && request !is StreamRequest.Capped -> 10_000 + (kbps ?: 0).coerceAtMost(Int.MAX_VALUE - 10_000)
            else -> kbps ?: 0
        }
    }

    fun toSong(configId: String): Song = Song(
        videoId = SourceRegistry.trackKey(configId, id),
        title = title,
        artist = artist,
        thumbnailUrl = artworkUrl,
        durationText = mmss(durationSec),
        albumName = album,
        sourceQuality = codec?.uppercase() ?: if (lossless) "LOSSLESS" else null,
    )

    companion object {
        private val LOSSY_FREE = setOf("flac", "alac", "wav", "aiff", "ape", "wv", "dsf", "dff")
    }
}

/** What a module answered a stream request with. */
@Serializable
internal data class ModuleStream(
    val url: String = "",
    val codec: String? = null,
    val kbps: Int? = null,
    val sampleRateHz: Int? = null,
    val bitDepth: Int? = null,
    val mimeType: String? = null,
    val headers: Map<String, String> = emptyMap(),
    val belowRequest: Boolean = false,
    val durationSec: Int? = null,
) {
    fun toFormat(): StreamFormat = StreamFormat(
        codec = codec,
        kbps = kbps,
        sampleRateHz = sampleRateHz,
        bitDepth = bitDepth,
    )
}
