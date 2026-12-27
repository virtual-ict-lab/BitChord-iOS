package com.music.bitchord.data.canvas

import com.music.bitchord.data.http.Http
import com.music.bitchord.data.settings.AppSettings
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonObject
import kotlin.io.encoding.Base64
import kotlin.io.encoding.ExperimentalEncodingApi
import kotlin.uuid.ExperimentalUuidApi
import kotlin.uuid.Uuid

/** Identity, not just the bearer text, binds work to the session which issued it. */
internal class SpotifyAuthorization(val token: String, val expiresAt: Long, val clientId: String?)

internal fun validSpotifyCookie(value: String): Boolean = value.isNotEmpty() &&
    value.all { it in '!'..'~' && it != '"' && it != ',' && it != ';' && it != '\\' }

private fun String.validToken(): Boolean = isNotEmpty() && all { it in '!'..'~' }

private fun JsonObject.text(name: String): String? =
    (get(name) as? JsonPrimitive)?.takeIf { it.isString }?.content?.takeIf { it.validToken() }

/**
 * Bearer token for Spotify Canvas, minted from the listener's `sp_dc` cookie.
 *
 * No WebView on Apple: cookie HTTP + scraping the web player HTML. Swift may
 * also inject a harvested token via [injectAccessToken] if this returns null.
 */
object SpotifyToken {

    private const val DEFAULT_TOKEN_LIFETIME_MS = 3_600_000L

    private val json = Json { ignoreUnknownKeys = true; isLenient = true }
    private val harvestMutex = Mutex()
    private val clientMutex = Mutex()

    private data class SessionInfo(val clientVersion: String, val deviceId: String)
    private class Session(val cookie: String) {
        @kotlin.concurrent.Volatile var access: SpotifyAuthorization? = null
        @kotlin.concurrent.Volatile var info: SessionInfo? = null
        @kotlin.concurrent.Volatile var client: SpotifyAuthorization? = null
        fun headers() = mapOf("User-Agent" to CANVAS_UA, "Cookie" to "sp_dc=$cookie")
    }
    private val current = MutableStateFlow<Session?>(null)

    private fun configuredSession(): Session {
        while (true) {
            val previous = current.value
            // A read before the first unlock can be empty. Ask settings again
            // even if that first read did not produce a usable session.
            val cookie = AppSettings.spotifySpdc.value
            if (previous != null && previous.cookie == cookie) return previous
            val next = Session(cookie)
            if (current.compareAndSet(previous, next)) {
                // Older builds put the user's cookie into the shared provider jar.
                if (previous == null) Http.setHostCookies("https://open.spotify.com/", mapOf("sp_dc" to ""))
                return next
            }
        }
    }

    /** Rotate the whole cache. A suspended request can only update its original session. */
    internal fun clearSession() {
        current.value = Session(AppSettings.spotifySpdc.value)
        Http.setHostCookies("https://open.spotify.com/", mapOf("sp_dc" to ""))
    }

    private fun Session.isCurrent() = this === current.value && validSpotifyCookie(cookie) &&
        cookie == AppSettings.spotifySpdc.value

    internal fun isCurrent(access: SpotifyAuthorization): Boolean {
        val owner = current.value ?: return false
        return owner.access === access && access.expiresAt > canvasNowMs() && owner.isCurrent()
    }

    /** Swift WKWebView harvest fallback — call if [accessToken] is null with a cookie set. */
    fun injectAccessToken(token: String, expiresAtMs: Long, clientId: String?) {
        val session = configuredSession()
        val now = canvasNowMs()
        if (!token.validToken() || !session.isCurrent() || (expiresAtMs != 0L && expiresAtMs <= now)) return
        val expires = if (expiresAtMs > 0) expiresAtMs else now + DEFAULT_TOKEN_LIFETIME_MS
        session.access = SpotifyAuthorization(token, expires, clientId?.takeIf { it.validToken() })
    }

    suspend fun accessToken(): String? = authorization()?.token

    internal suspend fun authorization(): SpotifyAuthorization? {
        val session = configuredSession()
        if (!session.isCurrent()) return null
        session.access?.let { if (it.expiresAt > canvasNowMs() + 30_000) return it }

        return harvestMutex.withLock {
            if (!session.isCurrent()) return@withLock null
            session.access?.let { if (it.expiresAt > canvasNowMs() + 30_000) return@withLock it }
            val harvested = mintFromGetAccessToken(session)
                ?: (if (session.isCurrent()) mintFromApiToken(session) else null)
                ?: (if (session.isCurrent()) scrapeFromHome(session) else null)
                ?: return@withLock null
            if (!session.isCurrent()) return@withLock null
            session.access = harvested
            harvested
        }
    }

    suspend fun clientToken(): String? = clientMutex.withLock {
        val owner = configuredSession()
        if (!owner.isCurrent()) return@withLock null
        val clientId = owner.access?.clientId ?: return@withLock null
        val now = canvasNowMs()
        owner.client?.let { if (clientId == it.clientId && it.expiresAt > now + 30_000) return@withLock it.token }

        val session = session(owner) ?: return@withLock null
        if (!owner.isCurrent()) return@withLock null

        val payload = buildJsonObject {
            putJsonObject("client_data") {
                put("client_version", session.clientVersion)
                put("client_id", clientId)
                putJsonObject("js_sdk_data") {
                    put("device_brand", "unknown")
                    put("device_model", "unknown")
                    put("os", "ios")
                    put("os_version", "")
                    put("device_id", session.deviceId)
                    put("device_type", "smartphone")
                }
            }
        }.toString().encodeToByteArray()

        val response = runCatching {
            Http.postBytes(
                "https://clienttoken.spotify.com/v1/clienttoken",
                payload,
                "application/json",
                headers = mapOf(
                    "Accept" to "application/json",
                    "User-Agent" to CANVAS_UA,
                ),
            )
        }.getOrNull() ?: return@withLock null
        if (response.status !in 200..299 || response.body == null) return@withLock null

        val root = runCatching {
            json.parseToJsonElement(response.body.decodeToString()).jsonObject
        }.getOrNull() ?: return@withLock null
        if (root.text("response_type") != "RESPONSE_GRANTED_TOKEN_RESPONSE") {
            return@withLock null
        }
        val granted = root["granted_token"] as? JsonObject ?: return@withLock null
        val token = granted.text("token") ?: return@withLock null
        val ttlSeconds = if ("expires_after_seconds" in granted) {
            (granted["expires_after_seconds"] as? JsonPrimitive)?.content?.toLongOrNull() ?: return@withLock null
        } else 3600L
        if (!owner.isCurrent() || clientId != owner.access?.clientId || ttlSeconds <= 0) return@withLock null
        owner.client = SpotifyAuthorization(token, now + ttlSeconds.coerceAtMost(86_400L) * 1000, clientId)
        token
    }

    private suspend fun mintFromGetAccessToken(owner: Session): SpotifyAuthorization? {
        val raw = Http.getRaw(
            "https://open.spotify.com/get_access_token",
            headers = owner.headers() + ("Accept" to "application/json"),
            query = mapOf("reason" to "transport", "productType" to "web_player"),
        )
        if (raw.status !in 200..299 || raw.body.isNullOrBlank()) return null
        return parseTokenPayload(raw.body)
    }

    private suspend fun mintFromApiToken(owner: Session): SpotifyAuthorization? {
        val raw = Http.getRaw(
            "https://open.spotify.com/api/token",
            headers = owner.headers() + ("Accept" to "application/json"),
        )
        if (raw.status !in 200..299 || raw.body.isNullOrBlank()) return null
        return parseTokenPayload(raw.body)
    }

    private suspend fun scrapeFromHome(owner: Session): SpotifyAuthorization? {
        val raw = Http.getRaw(
            "https://open.spotify.com/",
            headers = owner.headers(),
        )
        if (raw.status !in 200..299) return null
        val html = raw.body ?: return null
        val token = Regex(""""accessToken"\s*:\s*"([^"]+)"""").find(html)?.groupValues?.get(1)
            ?: return null
        val anonymous = Regex(""""isAnonymous"\s*:\s*(true|false)""").find(html)
            ?.groupValues?.get(1) == "true"
        if (anonymous || !token.validToken()) return null
        val now = canvasNowMs()
        val expiresAt = if ("\"accessTokenExpirationTimestampMs\"" in html) {
            Regex(""""accessTokenExpirationTimestampMs"\s*:\s*"?(\d+)""")
                .find(html)?.groupValues?.get(1)?.toLongOrNull()?.takeIf { it > now } ?: return null
        } else now + DEFAULT_TOKEN_LIFETIME_MS
        val clientId = Regex(""""clientId"\s*:\s*"([^"]+)"""").find(html)?.groupValues?.get(1)
        return SpotifyAuthorization(token, expiresAt, clientId?.takeIf { it.validToken() })
    }

    internal fun parseTokenPayload(body: String, now: Long = canvasNowMs()): SpotifyAuthorization? {
        val root = runCatching { Json.parseToJsonElement(body) as? JsonObject }.getOrNull() ?: return null
        val token = root.text("accessToken") ?: root.text("access_token") ?: return null
        if ("isAnonymous" in root && (root["isAnonymous"] as? JsonPrimitive)?.content != "false") return null
        val expiresAt = if ("accessTokenExpirationTimestampMs" in root) {
            (root["accessTokenExpirationTimestampMs"] as? JsonPrimitive)?.content?.toLongOrNull()
                ?.takeIf { it > now } ?: return null
        } else now + DEFAULT_TOKEN_LIFETIME_MS
        return SpotifyAuthorization(token, expiresAt, root.text("clientId") ?: root.text("client_id"))
    }

    @OptIn(ExperimentalEncodingApi::class, ExperimentalUuidApi::class)
    private suspend fun session(owner: Session): SessionInfo? {
        owner.info?.let { return it }
        val html = runCatching {
            Http.getRaw("https://open.spotify.com", headers = owner.headers()).takeIf { it.status in 200..299 }?.body
        }.getOrNull() ?: return null
        if (!owner.isCurrent()) return null

        val configB64 = Regex("""<script id="appServerConfig" type="text/plain">([^<]+)</script>""")
            .find(html)?.groupValues?.get(1) ?: return null
        val clientVersion = runCatching {
            val padded = configB64.padEnd(configB64.length + (4 - configB64.length % 4) % 4, '=')
            val configJson = Base64.Default.decode(padded).decodeToString()
            json.parseToJsonElement(configJson).jsonObject["clientVersion"]?.jsonPrimitive?.contentOrNull
        }.getOrNull() ?: return null

        val session = SessionInfo(clientVersion, Uuid.random().toString())
        owner.info = session
        return session
    }
}
