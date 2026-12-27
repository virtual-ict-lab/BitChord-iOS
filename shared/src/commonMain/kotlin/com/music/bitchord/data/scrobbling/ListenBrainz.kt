package com.music.bitchord.data.scrobbling

import com.music.bitchord.data.http.Http
import com.music.bitchord.data.settings.AppSettings
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.addJsonObject
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonArray
import kotlinx.serialization.json.putJsonObject

object ListenBrainz {
    private const val API = "https://api.listenbrainz.org/1/submit-listens"

    suspend fun playingNow(artist: String, title: String, album: String?, durationMs: Long, positionMs: Long) {
        submit("playing_now", artist, title, album, durationMs, positionMs, listenedAt = null)
    }

    suspend fun scrobble(artist: String, title: String, album: String?, durationMs: Long, listenedAtSec: Long) {
        submit("single", artist, title, album, durationMs, positionMs = 0, listenedAt = listenedAtSec)
    }

    private suspend fun submit(
        type: String,
        artist: String,
        title: String,
        album: String?,
        durationMs: Long,
        positionMs: Long,
        listenedAt: Long?,
    ) {
        val token = AppSettings.listenBrainzToken.value
        if (token.isBlank()) return
        val body = payload(type, artist, title, album, durationMs, positionMs, listenedAt)
        runCatching {
            Http.postJson(
                API,
                body,
                headers = mapOf(
                    "Authorization" to "Token $token",
                    "Content-Type" to "application/json",
                ),
            )
        }
    }

    internal fun payload(
        type: String, artist: String, title: String, album: String?,
        durationMs: Long, positionMs: Long, listenedAt: Long?,
    ): String = buildJsonObject {
        put("listen_type", type)
        putJsonArray("payload") {
            addJsonObject {
                if (listenedAt != null) put("listened_at", listenedAt)
                putJsonObject("track_metadata") {
                    put("artist_name", artist)
                    put("track_name", title)
                    if (!album.isNullOrBlank()) put("release_name", album)
                    putJsonObject("additional_info") {
                        if (durationMs > 0) put("duration_ms", durationMs)
                        put("position_ms", positionMs.coerceAtLeast(0))
                        put("submission_client", "BitChord")
                    }
                }
            }
        }
    }.toString()
}
