package com.music.bitchord.data.sources

import com.music.bitchord.data.http.Http
import com.music.bitchord.data.http.CredentialPolicy
import com.music.bitchord.data.model.SearchHit
import com.music.bitchord.data.settings.AppSettings
import io.ktor.http.URLBuilder
import io.ktor.http.takeFrom
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.Serializable
import kotlinx.serialization.builtins.ListSerializer
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.intOrNull

/**
 * Pluggable sources: a JSON HTTP endpoint and/or a Spine module index.
 *
 * Custom source contract:
 *   GET {base}/health
 *   GET {base}/stream?title=&artist=&quality=LOSSLESS|HIGH|LOW
 *     → { "streamUrl": "...", "codec": "flac", "kbps": 1411, "bitDepth": 16, "sampleRate": 44100 }
 *
 * Module index: upstream Spine JSON; JS execution happens in Swift.
 */
object SourceBridge {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val json = Json { ignoreUnknownKeys = true; isLenient = true }

    fun interface HealthCallback {
        fun onResult(ok: Boolean, detail: String)
    }

    fun interface StreamCallback {
        fun onResult(json: String?, message: String?)
    }

    fun interface IndexCallback {
        fun onResult(json: String?, message: String?)
    }

    fun interface RowCallback {
        fun onResult(json: String?, message: String?)
    }

    /** How long one addon may take before the search moves on without it. */
    private const val ADDON_SEARCH_TIMEOUT_MS = 12_000L
    /** Rows asked of each addon; the merged list interleaves them round-robin. */
    private const val ADDON_SEARCH_LIMIT = 20
    internal const val INDEX_BYTES = 1_048_576
    private const val SCRIPT_BYTES = 2_097_152

    /**
     * A query answered by every enabled addon at once, upstream `runAddonSearch`.
     *
     * Each addon's answer is waited on independently and a slow one is left
     * behind after [ADDON_SEARCH_TIMEOUT_MS]; the rows are interleaved
     * round-robin so no single catalogue buries the others. [Song.sourceQuality]
     * rides along for the search badge.
     */
    fun searchAddons(query: String, callback: RowCallback) {
        scope.launch {
            val addons = try { SourceRegistry.active().filterIsInstance<AddonSource>() }
            catch (_: Exception) {
                callback.onResult(null, "Sources could not be loaded. Unlock your device or Keychain and try again.")
                return@launch
            }
            if (addons.isEmpty()) {
                callback.onResult(null, "No addons are enabled.")
                return@launch
            }
            val perAddon = coroutineScope {
                addons.map { addon ->
                    async {
                        withTimeoutOrNull(ADDON_SEARCH_TIMEOUT_MS) {
                            runCatching { addon.search(query, limit = ADDON_SEARCH_LIMIT) }
                                .getOrDefault(emptyList())
                        } ?: emptyList()
                    }
                }.map { it.await() }
            }
            val merged = buildList {
                val longest = perAddon.maxOfOrNull { it.size } ?: 0
                for (index in 0 until longest) {
                    perAddon.forEach { rows -> rows.getOrNull(index)?.let(::add) }
                }
            }
            val hits = merged.map { song ->
                SearchHit(
                    kind = "track",
                    videoId = song.videoId,
                    title = song.title,
                    subtitle = song.artist,
                    thumbnailUrl = song.thumbnailUrl,
                    durationText = song.durationText,
                    albumName = song.albumName,
                    artistId = song.artistId,
                    albumId = song.albumId,
                    isVideo = song.isVideo,
                    setVideoId = song.setVideoId,
                    sourceQuality = song.sourceQuality,
                )
            }
            callback.onResult(json.encodeToString(ListSerializer(SearchHit.serializer()), hits), null)
        }
    }

    fun health(url: String, callback: HealthCallback) {
        scope.launch {
            val target = url.trim().trimEnd('/')
            if (sourceUrl(target) == null || !CredentialPolicy.canSendCredentials(target)) {
                callback.onResult(false, "Enter a valid HTTPS or local server URL")
                return@launch
            }
            val body = runCatching { Http.getText("$target/health", timeoutMillis = 8_000) }.getOrNull()
            if (body != null) {
                callback.onResult(true, body.take(120).ifBlank { "Ok" })
            } else {
                val index = runCatching { Http.getText(target, timeoutMillis = 8_000) }.getOrNull()
                if (index != null && (index.contains("\"download\"") || index.contains("category:"))) {
                    callback.onResult(true, "Module index reachable")
                } else {
                    callback.onResult(false, "Unreachable")
                }
            }
        }
    }

    fun resolveCustom(
        title: String,
        artist: String,
        quality: String,
        callback: StreamCallback,
    ) {
        scope.launch {
            val base = AppSettings.customSourceUrl.value.trim().trimEnd('/')
            if (sourceUrl(base) == null || !CredentialPolicy.canSendCredentials(base)) {
                callback.onResult(null, "No custom source")
                return@launch
            }
            val body = runCatching {
                Http.getText(
                    "$base/stream",
                    query = mapOf("title" to title, "artist" to artist, "quality" to quality),
                    timeoutMillis = 20_000,
                )
            }.getOrNull()
            if (body.isNullOrBlank()) {
                callback.onResult(null, "Custom source returned nothing")
                return@launch
            }
            val payload = parseCustomStream(body)
            if (payload == null) {
                callback.onResult(null, "No streamUrl")
                return@launch
            }
            callback.onResult(json.encodeToString(StreamHit.serializer(), payload), null)
        }
    }

    internal fun parseCustomStream(body: String): StreamHit? {
        val obj = runCatching { json.parseToJsonElement(body) as? JsonObject }.getOrNull() ?: return null
        val url = obj.text("streamUrl") ?: obj.text("url") ?: return null
        if (sourceUrl(url) == null) return null
        val codec = obj.text("codec") ?: guessCodec(url)
        fun number(key: String) = (obj[key] as? JsonPrimitive)?.intOrNull?.takeIf { it > 0 } ?: 0
        return StreamHit(
            url = url, codec = codec, kbps = number("kbps"), bitDepth = number("bitDepth"),
            sampleRate = number("sampleRate"), lossless = codec.lowercase() in listOf("flac", "alac", "wav", "pcm"),
            recordingIdentity = obj.text("recordingIdentity") ?: obj.text("id"),
        )
    }

    fun fetchIndex(url: String, callback: IndexCallback) {
        scope.launch {
            val body = runCatching { sourceDocument(url.trim(), INDEX_BYTES, 15_000) }.getOrNull()
            if (body == null) {
                callback.onResult(null, "Index unreachable")
                return@launch
            }
            val modules = parseIndex(body, url.trim())
            callback.onResult(json.encodeToString(IndexListing.serializer(), IndexListing(modules)), null)
        }
    }

    fun downloadScript(url: String, owner: ModuleSource, callback: StreamCallback) {
        scope.launch {
            // Always complete the Swift continuation, even if release cancels
            // the HTTP child while the enclosing request is waiting for it.
            val body = runCatching {
                owner.download {
                    if (owner.allowsExecution()) sourceDocument(url, SCRIPT_BYTES, 20_000) else null
                }
            }.getOrNull()?.takeIf { owner.allowsExecution() }
            callback.onResult(body, if (body == null) "Download failed" else null)
        }
    }

    private fun JsonObject.text(key: String) = (get(key) as? JsonPrimitive)?.contentOrNull?.takeIf { it.isNotBlank() }

    private fun scriptUrl(indexUrl: String, raw: String?): String {
        if (raw.isNullOrBlank()) return ""
        if (raw.contains("://")) return raw.takeIf { sourceUrl(it, httpsOnly = true) != null }.orEmpty()
        return runCatching {
            URLBuilder().takeFrom(indexUrl).apply { parameters.clear(); fragment = "" }.takeFrom(raw).buildString()
        }.getOrNull()?.takeIf { sourceUrl(it, httpsOnly = true) != null }.orEmpty()
    }

    internal fun parseIndex(body: String, indexUrl: String): List<ModuleCard> {
        val root = runCatching { json.parseToJsonElement(body) }.getOrNull() ?: return emptyList()
        val bags = mutableListOf<JsonArray>()
        when (root) {
            is JsonArray -> bags += root
            is JsonObject -> {
                root.values.filterIsInstance<JsonArray>().forEach { bags += it }
                root.values.filterIsInstance<JsonObject>().forEach { nested ->
                    nested.values.filterIsInstance<JsonArray>().forEach { bags += it }
                }
            }
            else -> Unit
        }
        return bags.flatMap { arr ->
            arr.mapNotNull { el ->
                val o = el as? JsonObject ?: return@mapNotNull null
                val id = o.text("id") ?: return@mapNotNull null
                val tags = listOf("tags", "labels").flatMap { key ->
                    (o[key] as? JsonArray)?.mapNotNull { (it as? JsonPrimitive)?.contentOrNull }.orEmpty()
                }
                ModuleCard(
                    id = id,
                    name = o.text("name") ?: id,
                    author = o.text("author").orEmpty(),
                    version = o.text("version").orEmpty(),
                    download = scriptUrl(indexUrl, o.text("download")),
                    lossless = tags.any { it.contains("LOSSLESS", true) || it.contains("FLAC", true) || it.contains("HI-RES", true) },
                )
            }
        }.distinctBy { it.id }
    }

    private fun guessCodec(url: String): String {
        val ext = url.substringBefore('?').substringAfterLast('.').lowercase()
        return when (ext) {
            "flac" -> "FLAC"
            "alac" -> "ALAC"
            "mp3" -> "MP3"
            "m4a", "aac", "mp4" -> "AAC"
            else -> "unknown"
        }
    }

    @Serializable
    data class StreamHit(
        val url: String,
        val codec: String,
        val kbps: Int,
        val bitDepth: Int,
        val sampleRate: Int,
        val lossless: Boolean,
        val recordingIdentity: String? = null,
    )

    @Serializable
    data class ModuleCard(
        val id: String,
        val name: String,
        val author: String,
        val version: String,
        val download: String,
        val lossless: Boolean,
    )

    @Serializable
    data class IndexListing(val modules: List<ModuleCard>)
}
