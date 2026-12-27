package com.music.bitchord.data.canvas

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import com.music.bitchord.data.settings.AppSettings

object CanvasBridge {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val json = Json { encodeDefaults = true }
    private val cache = CanvasLookupCache(scope)

    fun interface CanvasCallback {
        fun onResult(json: String?)
    }

    fun lookup(title: String, artist: String, album: String?, callback: CanvasCallback) {
        scope.launch {
            val art = runCatching {
                val cleanTitle = title.cleanedForCanvas()
                val cleanArtist = artist.cleanedForCanvas()
                if (cleanTitle.isBlank() || cleanArtist.isBlank()) return@runCatching null
                val cleanAlbum = album?.cleanedForCanvas()?.takeIf { it.isNotBlank() }
                val spotifyFirst = AppSettings.prioritizeSpotifyCanvas.value
                val key = cacheKey("song", spotifyFirst, cleanTitle, cleanArtist, cleanAlbum.orEmpty())
                cache.resolve(key) {
                    if (spotifyFirst) firstHit(
                        { SpotifyCanvas.search(cleanTitle, cleanArtist, cleanAlbum) },
                        { AppleMusicCanvas.search(cleanTitle, cleanArtist, cleanAlbum) },
                        { TidalCanvas.search(cleanTitle, cleanArtist, cleanAlbum) },
                        { CommunityCanvas.search(cleanTitle, cleanArtist, cleanAlbum) },
                    ) { it.matches(cleanTitle, cleanArtist, cleanAlbum) }
                    else firstHit(
                        { AppleMusicCanvas.search(cleanTitle, cleanArtist, cleanAlbum) },
                        { TidalCanvas.search(cleanTitle, cleanArtist, cleanAlbum) },
                        { CommunityCanvas.search(cleanTitle, cleanArtist, cleanAlbum) },
                        { SpotifyCanvas.search(cleanTitle, cleanArtist, cleanAlbum) },
                    ) { it.matches(cleanTitle, cleanArtist, cleanAlbum) }
                }
            }.getOrNull()
            callback.onResult(art?.encode())
        }
    }

    /**
     * Album-page canvas: ask each catalogue for the release itself (Spotify last).
     * A separate lookup rather than the first track's.
     */
    fun lookupAlbum(album: String, artist: String, callback: CanvasCallback) {
        scope.launch {
            val art = runCatching {
                val name = album.cleanedForCanvas()
                val credit = artist.cleanedForCanvas()
                if (name.isBlank() || credit.isBlank()) return@runCatching null
                val spotifyFirst = AppSettings.prioritizeSpotifyCanvas.value
                val key = cacheKey("album", spotifyFirst, name, credit)
                cache.resolve(key) {
                    if (spotifyFirst) firstHit(
                        { SpotifyCanvas.searchAlbum(name, credit) },
                        { AppleMusicCanvas.searchAlbum(name, credit) },
                        { TidalCanvas.searchAlbum(name, credit) },
                        { CommunityCanvas.searchAlbum(name, credit) },
                    ) { it.matches(name, credit, name) }
                    else firstHit(
                        { AppleMusicCanvas.searchAlbum(name, credit) },
                        { TidalCanvas.searchAlbum(name, credit) },
                        { CommunityCanvas.searchAlbum(name, credit) },
                        { SpotifyCanvas.searchAlbum(name, credit) },
                    ) { it.matches(name, credit, name) }
                }
            }.getOrNull()
            callback.onResult(art?.encode())
        }
    }

    private fun CanvasArtworkDto.encode(): String? =
        json.encodeToString(Payload.serializer(), Payload(url, source, fallbackUrl))

    private fun cacheKey(kind: String, spotifyFirst: Boolean, vararg fields: String): String =
        fields.joinToString(separator = "", prefix = "$kind|$spotifyFirst|") { field ->
            val value = field.lowercase()
            "${value.length}:$value"
        }

    private suspend fun firstHit(
        vararg sources: suspend () -> CanvasArtworkDto?,
        accept: (CanvasArtworkDto) -> Boolean,
    ): CanvasArtworkDto? {
        for (source in sources) {
            currentCoroutineContext().ensureActive()
            val found = runCatching { source() }.getOrNull()?.publicClip() ?: continue
            if (!accept(found)) continue
            return found
        }
        return null
    }

    @Serializable
    private data class Payload(
        val url: String,
        val source: String,
        val fallbackUrl: String? = null,
    )
}
