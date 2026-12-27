package com.music.bitchord.data.sources

import com.music.bitchord.data.http.Http
import com.music.bitchord.data.http.CredentialPolicy
import io.ktor.http.Url

/** A remote provider must never select a device file or a non-network URL. */
internal fun sourceUrl(raw: String, httpsOnly: Boolean = false): Url? {
    if (raw.isBlank() || raw.any { it.isWhitespace() || it.isISOControl() || it == '\\' }) return null
    if (httpsOnly && !raw.startsWith("https://", ignoreCase = true)) return null
    return runCatching { CredentialPolicy.origin(raw) }.getOrNull()
}

internal fun validSourceAddress(kind: SourceKind, address: String): Boolean = when (kind) {
    // An addon's opaque path may be its credential. The headers alone cannot
    // tell us whether it is safe to transmit over a public connection.
    SourceKind.ADDON -> '?' !in address && '#' !in address && sourceUrl(address) != null &&
        CredentialPolicy.canSendCredentials(address)
    SourceKind.MODULE, SourceKind.CUSTOM_MODULE -> sourceUrl(address, httpsOnly = true) != null
    else -> true
}

/** Request framing and routing belong to the HTTP client, even with custom provider headers. */
private val managedHeaders = setOf(
    "host", "content-length", "transfer-encoding", "connection", "upgrade",
    "proxy-authorization", "proxy-connection", "te", "trailer",
)
private val headerName = Regex("[a-zA-Z0-9!#$%&'*+.^_`|~-]+")

internal fun validStreamHeaders(url: String, headers: Map<String, String>): Boolean {
    if (headers.keys.any(CredentialPolicy::credentialHeader) && !CredentialPolicy.canSendCredentials(url)) return false
    val names = mutableSetOf<String>()
    return headers.all { (name, value) ->
        val lower = name.lowercase()
        lower !in managedHeaders && names.add(lower) && headerName.matches(name) &&
            value.none { it.isISOControl() && it != '\t' }
    }
}

/** Limit documents as they arrive. A truncated script must never reach the interpreter. */
internal suspend fun sourceDocument(url: String, maxBytes: Int, timeoutMillis: Long): String? {
    if (sourceUrl(url, httpsOnly = true) == null) return null
    val response = Http.getBytesRaw(url, maxBytes = maxBytes + 1, timeoutMillis = timeoutMillis)
    return completeSourceDocument(response.status, response.body, maxBytes)
}

internal fun completeSourceDocument(status: Int, body: ByteArray?, maxBytes: Int): String? {
    if (status != 200 || body == null || body.size !in 1..maxBytes) return null
    return runCatching { body.decodeToString(throwOnInvalidSequence = true) }.getOrNull()
}
