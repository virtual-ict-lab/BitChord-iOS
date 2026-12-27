package com.music.bitchord.data.scrobbling

import com.music.bitchord.data.http.Http
import com.music.bitchord.data.settings.AppSettings
import io.ktor.http.encodeURLParameter
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.sync.Mutex
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive

/** One browser authorization owns the eventual session write. Settings edits
 * and that write must not interleave, even after the network call returns. */
internal class LastFmAuthorization {
    private class Attempt(val id: String, val token: String? = null)
    private val active = MutableStateFlow<Attempt?>(null)
    private val edits = Mutex()
    private var sequence = 0L

    fun begin(): String? {
        if (!edits.tryLock()) return null
        return try {
            val attempt = Attempt((++sequence).toString())
            active.value = attempt
            attempt.id
        } finally {
            edits.unlock()
        }
    }

    fun issued(id: String, token: String): Boolean {
        val request = active.value ?: return false
        if (request.id != id || request.token != null || token.isBlank()) return false
        return active.compareAndSet(request, Attempt(id, token))
    }

    fun providerToken(id: String): String? = active.value?.takeIf { it.id == id }?.token

    fun cancel(id: String? = null) {
        val request = active.value ?: return
        if (id == null || request.id == id) active.compareAndSet(request, null)
    }

    fun finish(id: String, save: () -> Boolean): Boolean {
        if (!edits.tryLock()) return false
        try {
            val request = active.value ?: return false
            if (request.id != id || request.token == null || !active.compareAndSet(request, null)) return false
            return save()
        } finally {
            edits.unlock()
        }
    }

    fun edit(save: () -> Boolean): Boolean {
        if (!edits.tryLock()) return false
        return try {
            save().also { if (it) cancel() }
        } finally {
            edits.unlock()
        }
    }
}

object LastFM {
    const val ENDPOINT = "https://ws.audioscrobbler.com/2.0/"
    internal val authorization = LastFmAuthorization()

    // Error responses can be HTML, a JSON error, or a partial document. Never let
    // a parse failure escape the coroutine that must complete Swift's callback.
    private fun response(body: String): JsonObject? =
        runCatching { Json.parseToJsonElement(body) as? JsonObject }.getOrNull()

    private fun JsonObject.text(key: String): String? =
        (get(key) as? JsonPrimitive)?.takeIf { it.isString }?.content
            ?.takeIf { text -> text.isNotBlank() && text.none { it.isISOControl() } }

    internal fun parseToken(body: String): String? =
        response(body)?.text("token")

    internal fun parseSession(body: String): Pair<String, String>? {
        val session = response(body)?.get("session") as? JsonObject ?: return null
        val key = session.text("key") ?: return null
        val name = session.text("name") ?: return null
        return name to key
    }

    suspend fun getToken(): String? {
        val body = call("auth.getToken") ?: return null
        return parseToken(body)
    }

    fun authUrl(token: String): String {
        val key = AppSettings.lastFmApiKey.value
        return "https://www.last.fm/api/auth/?api_key=${key.encodeURLParameter()}&token=${token.encodeURLParameter()}"
    }

    suspend fun getSession(token: String): Pair<String, String>? {
        val body = call("auth.getSession", mapOf("token" to token)) ?: return null
        return parseSession(body)
    }

    suspend fun updateNowPlaying(artist: String, track: String, album: String?, durationSec: Int?) {
        val extra = mutableMapOf("artist" to artist, "track" to track)
        if (!album.isNullOrBlank()) extra["album"] = album
        if (durationSec != null && durationSec > 0) extra["duration"] = durationSec.toString()
        call("track.updateNowPlaying", extra, signedSession = true)
    }

    suspend fun scrobble(artist: String, track: String, album: String?, timestampSec: Long, durationSec: Int?) {
        val extra = mutableMapOf(
            "artist" to artist,
            "track" to track,
            "timestamp" to timestampSec.toString(),
        )
        if (!album.isNullOrBlank()) extra["album"] = album
        if (durationSec != null && durationSec > 0) extra["duration"] = durationSec.toString()
        call("track.scrobble", extra, signedSession = true)
    }

    private suspend fun call(
        method: String,
        extra: Map<String, String> = emptyMap(),
        signedSession: Boolean = false,
    ): String? {
        val apiKey = AppSettings.lastFmApiKey.value
        val secret = AppSettings.lastFmSecret.value
        if (apiKey.isBlank() || secret.isBlank()) return null
        val params = mutableMapOf(
            "method" to method,
            "api_key" to apiKey,
        )
        params.putAll(extra)
        if (signedSession) {
            val sk = AppSettings.lastFmSession.value
            if (sk.isBlank()) return null
            params["sk"] = sk
        }
        val sigBase = params.entries.sortedBy { it.key }.joinToString("") { it.key + it.value } + secret
        params["api_sig"] = Md5.hex(sigBase)
        params["format"] = "json"
        return runCatching { Http.postForm(ENDPOINT, params) }.getOrNull()
    }
}
