package com.music.bitchord.data.discord

import com.music.bitchord.data.http.Http
import com.music.bitchord.data.settings.AppSettings
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch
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
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val json = Json { ignoreUnknownKeys = true }
    /** Same application id as upstream so Discord keeps buttons and artwork on the card. */
    private const val APPLICATION_ID = "1411019391843172514"

    fun interface TokenCallback {
        fun onResult(ok: Boolean, username: String?)
    }

    fun validateToken(token: String, callback: TokenCallback) {
        scope.launch {
            val user = runCatching {
                Http.getText(
                    "https://discord.com/api/v9/users/@me",
                    headers = mapOf(
                        "Authorization" to token,
                        "User-Agent" to "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) Discord/1.0",
                    ),
                )
            }.getOrNull()
            val name = user?.let {
                runCatching {
                    json.parseToJsonElement(it).jsonObject["username"]?.jsonPrimitive?.content
                }.getOrNull()
            }
            if (name != null) {
                AppSettings.setDiscordToken(token)
                AppSettings.setDiscordUsername(name)
            }
            callback.onResult(name != null, name)
        }
    }

    fun interface ArtworkCallback {
        fun onResult(asset: String?, retrySeconds: Double)
    }

    fun resolveArtwork(token: String, url: String, callback: ArtworkCallback) {
        scope.launch {
            val result = runCatching {
                require(isPublicArtwork(url))
                val response = Http.postBytes(
                    "https://discord.com/api/v9/applications/$APPLICATION_ID/external-assets",
                    """{"urls":[${jsonStr(url)}]}""".encodeToByteArray(),
                    "application/json", mapOf("Authorization" to token), timeoutMillis = 4_000,
                )
                artworkResult(response.status, response.body?.decodeToString().orEmpty(), response.retryAfter)
            }.getOrDefault(null to 0.0)
            callback.onResult(result.first, result.second)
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
        val now = Clock.System.now().toEpochMilliseconds()
        val speedSafe = if (speed <= 0.01f) 1f else speed
        val start = now - (positionMs / speedSafe).toLong()
        val end = if (durationMs > 0) start + (durationMs / speedSafe).toLong() else start + 1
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
            return null to seconds.coerceAtLeast(0.001)
        }
        if (status !in 200..299) return null to 0.0
        val path = runCatching {
            Json.parseToJsonElement(body).jsonArray.single().jsonObject["external_asset_path"]
                ?.jsonPrimitive?.content?.removePrefix("/")
        }.getOrNull()
        return path?.takeIf { it.length <= 4096 && externalPath.matches(it) }?.let { "mp:$it" } to 0.0
    }

    private val externalPath = Regex("""external/[A-Za-z0-9_-]+/https/[^\s"<>\\]+""")
    private val publicArtworkUrl = Regex(
        """https://(?:[a-z0-9-]+\.)*(?:googleusercontent\.com|ggpht\.com|ytimg\.com)/[^\s"<>]+""",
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
