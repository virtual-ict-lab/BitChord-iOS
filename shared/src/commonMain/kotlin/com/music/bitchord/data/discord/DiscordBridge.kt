package com.music.bitchord.data.discord

import com.music.bitchord.data.http.Http
import com.music.bitchord.data.settings.AppSettings
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.getAndUpdate
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.doubleOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlin.time.Clock
import kotlin.time.ExperimentalTime

/**
 * Discord Rich Presence payloads for the user gateway (same unofficial path
 * as upstream Kizzy). The live socket lives in Swift (`DiscordGateway`).
 */
@OptIn(ExperimentalTime::class)
object DiscordBridge {
    // Process-local only. Neither preferences nor backups can grant access.
    private val session = MutableStateFlow<CoroutineScope?>(null)

    fun isAllowed(): Boolean = session.value != null

    fun beginSession() {
        val next = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        session.getAndUpdate { next }?.cancel()
    }

    fun endSession() {
        session.getAndUpdate { null }?.cancel()
    }
    private val json = Json { ignoreUnknownKeys = true }
    /** Same application id as upstream so Discord keeps buttons and artwork on the card. */
    private const val APPLICATION_ID = "1411019391843172514"

    fun interface TokenCallback {
        fun onResult(ok: Boolean, username: String?)
    }

    internal fun validatedUsername(body: String): String? = runCatching {
        (json.parseToJsonElement(body).jsonObject["username"] as? JsonPrimitive)
            ?.takeIf { it.isString }?.content?.takeIf { it.isNotBlank() }
    }.getOrNull()

    fun validateToken(token: String, callback: TokenCallback) {
        val current = session.value ?: return callback.onResult(false, null)
        current.launch {
            val user = runCatching {
                Http.getText(
                    "https://discord.com/api/v9/users/@me",
                    headers = mapOf(
                        "Authorization" to token,
                        "User-Agent" to "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) Discord/1.0",
                    ),
                )
            }.getOrNull()
            // Only the still-visible consenting screen may commit the result.
            if (session.value !== current) return@launch
            val name = user?.let(::validatedUsername)
            callback.onResult(name != null, name)
        }
    }

    fun interface ArtworkCallback {
        fun onResult(asset: String?, retrySeconds: Double)
    }

    fun resolveArtwork(token: String, url: String, callback: ArtworkCallback) {
        val current = session.value ?: return callback.onResult(null, 0.0)
        current.launch {
            val result = runCatching {
                require(isPublicArtwork(url))
                val response = Http.postBytes(
                    "https://discord.com/api/v9/applications/$APPLICATION_ID/external-assets",
                    """{"urls":[${jsonStr(url)}]}""".encodeToByteArray(),
                    "application/json", mapOf("Authorization" to token), timeoutMillis = 4_000,
                )
                artworkResult(response.status, response.body?.decodeToString().orEmpty(), response.retryAfter)
            }.getOrDefault(null to 0.0)
            if (session.value === current) callback.onResult(result.first, result.second)
        }
    }

    fun artworkCandidates(catalogueUrl: String?, thumbnailUrl: String?, videoId: String?): List<String> {
        val videoThumbnail = videoId?.takeIf { videoThumbnailId.matches(it) }
            ?.let { "https://i.ytimg.com/vi/$it/hqdefault.jpg" }
        return listOfNotNull(catalogueUrl, thumbnailUrl, videoThumbnail)
            .filter(::isPublicArtwork)
            .distinct()
    }

    private fun isPublicArtwork(url: String): Boolean =
        url.length <= 2048 && publicArtworkUrl.matches(url)

    private val videoThumbnailId = Regex("[A-Za-z0-9_-]{11}")

    fun identifyPayload(token: String): String =
        """{"op":2,"d":{"token":${jsonStr(token)},"properties":{"os":"Mac OS X","browser":"Discord Client","device":""},"compress":false,"intents":0}}"""

    fun presencePayload(
        title: String,
        artist: String,
        album: String?,
        positionMs: Long,
        durationMs: Long,
        speed: Float,
        videoId: String?,
    ): String {
        val swap = AppSettings.discordSwapTitle.value
        val detailsRaw = if (swap) artist else title
        val stateRaw = if (swap) title else artist
        val now = Clock.System.now().toEpochMilliseconds().coerceIn(0, Long.MAX_VALUE - 1)
        val speedSafe = speed.takeIf { it.isFinite() && it > 0.01f } ?: 1f
        val start = now - (positionMs / speedSafe.toDouble()).toLong().coerceIn(0L, now)
        val end = start + (durationMs / speedSafe.toDouble()).toLong().coerceIn(1L, Long.MAX_VALUE - start)
        val details = if (speedSafe != 1f) "$detailsRaw [${speedSafe}x]" else detailsRaw
        val activityName = AppSettings.discordActivityName.value.ifBlank { "BitChord" }
        val activityType = when (AppSettings.discordActivityType.value.lowercase()) {
            "playing" -> 0
            "streaming" -> 1
            "watching" -> 3
            "competing" -> 5
            else -> 2
        }
        val status = AppSettings.discordStatus.value.ifBlank { "online" }
        val displayType = if (AppSettings.discordUseDetails.value) 2 else 1
        val buttonUrls = mutableListOf<String>()
        val youtubeId = videoId?.takeIf { it.matches(Regex("[A-Za-z0-9_-]{1,128}")) }
        val buttonLabels = buildList {
            if (AppSettings.discordButton1Visible.value && youtubeId != null) {
                add(
                    resolveVariables(
                        AppSettings.discordButton1Text.value.ifBlank { "Listen on YouTube Music" },
                        title, artist, album,
                    ).let { buttonLabel(it, "Listen on YouTube Music") },
                )
                buttonUrls.add("https://music.youtube.com/watch?v=$youtubeId")
            }
            if (AppSettings.discordButton2Visible.value) {
                add(
                    resolveVariables(
                        AppSettings.discordButton2Text.value.ifBlank { "Visit BitChord" },
                        title, artist, album,
                    ).let { buttonLabel(it, "Visit BitChord") },
                )
                buttonUrls.add("https://github.com/kushagrasinghx/BitChord")
            }
        }
        val buttons = if (buttonLabels.isEmpty()) "" else {
            // User gateway format (as used by Kizzy): labels and URLs are
            // parallel arrays, unlike the local RPC's label/url objects.
            ""","buttons":[${buttonLabels.joinToString(",") { jsonStr(it) }}],"metadata":{"button_urls":[${buttonUrls.joinToString(",") { jsonStr(it) }}]}"""
        }
        return """{"op":3,"d":{"since":$now,"status":${jsonStr(status)},"afk":false,"activities":[{"name":${jsonStr(activityName)},"application_id":"$APPLICATION_ID","type":$activityType,"details":${jsonStr(details)},"state":${jsonStr(stateRaw)},"status_display_type":$displayType,"timestamps":{"start":$start,"end":$end}$buttons}]}}"""
    }

    internal fun artworkResult(status: Int, body: String, retryAfter: String? = null): Pair<String?, Double> {
        if (status == 429) {
            val bodySeconds = runCatching {
                Json.parseToJsonElement(body).jsonObject["retry_after"]?.jsonPrimitive?.doubleOrNull
            }.getOrNull()
            val seconds = listOfNotNull(bodySeconds, retryAfter?.toDoubleOrNull())
                .filter { it.isFinite() && it >= 0 }.maxOrNull() ?: 60.0
            // Positive marks a rate limit to Swift, even for an immediate retry.
            return null to seconds.coerceIn(0.001, 86_400.0)
        }
        if (status !in 200..299) return null to 0.0
        val path = runCatching {
            Json.parseToJsonElement(body).jsonArray.single().jsonObject["external_asset_path"]
                ?.jsonPrimitive?.content?.removePrefix("/")
        }.getOrNull()
        return path?.takeIf {
            it.length <= 4096 && externalPath.matches(it) &&
                isPublicArtwork("https://" + it.substringAfter("/https/"))
        }?.let { "mp:$it" } to 0.0
    }

    private val externalPath = Regex("""external/[A-Za-z0-9_-]+/https/[^\s"<>\\]+""")
    // Only share public catalogue paths. A saved thumbnail may have a signed
    // query, a fragment or an encoded delimiter. Fall back to a plain cover.
    private val publicArtworkUrl = Regex(
        """https://(?:i[0-9]*\.ytimg\.com|(?:lh|yt)[0-9]+\.(?:googleusercontent\.com|ggpht\.com))/[A-Za-z0-9_/.=+~,:-]+""",
        RegexOption.IGNORE_CASE,
    )

    private fun resolveVariables(text: String, title: String, artist: String, album: String?): String =
        text
            .replace("{song_name}", title)
            .replace("{artist_name}", artist)
            .replace("{album_name}", album.orEmpty())

    fun heartbeatPayload(seq: Long): String = """{"op":1,"d":$seq}"""

    private fun buttonLabel(text: String, fallback: String): String =
        text.take(32).dropLastWhile { it.isHighSurrogate() }.ifBlank { fallback }

    private fun jsonStr(s: String): String =
        JsonPrimitive(s).toString()
}
