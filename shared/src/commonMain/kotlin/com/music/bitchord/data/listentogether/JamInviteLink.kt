package com.music.bitchord.data.listentogether

import io.ktor.http.encodeURLParameter

/**
 * A party code out of a link, wherever the link came from.
 *
 * A code on its own is not enough. A party lives on *a* server, and somebody
 * running their own needs the invite to carry its address — otherwise the link
 * silently joins the wrong party, or fails against a server that has never heard
 * of it. So the server is carried alongside whenever the link has one, and the
 * host's own configured server is used when it does not.
 */
data class ParsedJamInvite(
    val code: String,
    val serverUrl: String? = null,
)

/**
 * Reads party invites, from a web link or the custom scheme.
 *
 * ## What is refused, and why each refusal is a refusal
 *
 * This parses a string that arrived from outside the app — a link somebody
 * tapped, an `onOpenURL` from another application — into a code that will be sent
 * to a server as a credential-free join request. So it is deliberately strict
 * about the two things that could go wrong: the code's length, which is checked
 * against what a code actually looks like rather than merely being non-empty, and
 * the server, which is only accepted if it parses as a host.
 *
 * A permissive parser here does not fail visibly. It produces a code that does not
 * exist, and the symptom is "invite links do not work" on somebody else's device.
 */
object JamInviteLink {

    const val ORIGIN = "https://bitchord.kushagrasingh.in"

    const val HOST = "bitchord.kushagrasingh.in"
    const val CUSTOM_SCHEME = "bitchord"
    const val CUSTOM_HOST = "party"

    /**
     * How long a party code is.
     *
     * Named here rather than taken from the client so the link format and the
     * server agree by construction: a code of a different length is a code for a
     * different protocol, not one this parser should try.
     */
    const val CODE_LENGTH = 6

    fun appLink(code: String, serverUrl: String): String? {
        val inviteCode = cleanCode(code) ?: return null
        val server = sanitizeServerUrl(serverUrl) ?: return null
        return "$CUSTOM_SCHEME://$CUSTOM_HOST/$inviteCode?server=${server.encodeURLParameter()}"
    }

    /** Chat clients can surround a URL with a caption and angle brackets. */
    fun messageUrls(value: String): List<String> =
        MESSAGE_SEPARATOR.splitToSequence(value).filter { it.contains("://") }.toList()

    fun linkInMessage(value: String): String? {
        return messageUrls(value).asSequence()
            .filter { parseInvite(it) != null }
            .distinct().take(2).singleOrNull()
    }

    /**
     * Read an invite from a URL, or null when this is not one.
     *
     * Two shapes are accepted, because both are real: a custom-scheme link, which
     * is what the app's own share sheet produces, and the web domain, which is
     * what somebody pasting into a chat gets.
     */
    fun parseInvite(value: String?): ParsedJamInvite? {
        val raw = value?.trim()?.substringBefore('#').orEmpty()
        if (raw.isEmpty()) return null
        val scheme = raw.substringBefore("://", "").lowercase()
        val host = raw.substringAfter("://", "").substringBefore('/').substringBefore('?').lowercase()
        if (scheme.isEmpty() || host.isEmpty()) return null

        val path = raw.substringBefore('?').substringAfter("://", "").substringAfter('/', "")
        val query = raw.substringAfter('?', "").substringBefore('#')
        val servers = query.split('&').filter { percentDecode(it.substringBefore('=')).equals("server", ignoreCase = true) }
        val server = when (servers.size) {
            0 -> null
            1 -> sanitizeServerUrl(percentDecode(servers.single().substringAfter('=', ""), strict = true)) ?: return null
            else -> return null
        }

        // A custom scheme: `bitchord://party/<CODE>` or `bitchord://party?code=<CODE>`.
        if (scheme == CUSTOM_SCHEME && host == CUSTOM_HOST) {
            val fromPath = path.trim('/').takeIf { it.isNotEmpty() }
            val candidate = fromPath ?: queryParam(query, "code") ?: return null
            if ('/' in candidate) return null
            val code = cleanCode(candidate) ?: return null
            return ParsedJamInvite(code = code, serverUrl = server)
        }

        // The web domain: `https://bitchord.kushagrasingh.in/invite/<CODE>`.
        if (scheme == "https" && host == HOST) {
            val match = INVITE_PATH.matchEntire(path) ?: return null
            return ParsedJamInvite(code = match.groupValues[1].uppercase(), serverUrl = server)
        }

        return null
    }

    /** Whether this looks like an invite at all, for deciding to offer to open it. */
    fun looksLikeInvite(value: String?): Boolean {
        val location = value?.trim().orEmpty().substringBefore('#').substringBefore('?')
        val scheme = location.substringBefore("://", "").lowercase()
        val afterScheme = location.substringAfter("://", "")
        val host = afterScheme.substringBefore('/').lowercase()
        val path = afterScheme.substringAfter('/', "")
        return (scheme == CUSTOM_SCHEME && host == CUSTOM_HOST) ||
            (scheme == "https" && host == HOST && (path == "invite" || path.startsWith("invite/")))
    }

    /**
     * A party code, or null when this is not one.
     *
     * Everything that is not a letter or a digit is dropped, then the *length* is
     * checked. Both halves matter and they are not redundant: the filter is what
     * lets a code survive being pasted with a stray character, and the length is
     * what stops a whole sentence being accepted as a code and then failing
     * silently against the server.
     */
    internal fun cleanCode(raw: String): String? {
        val letters = raw.filter { it.isLetterOrDigit() }
        return letters.takeIf { INVITE_CODE.matches(it) }?.uppercase()
    }

    /**
     * The server an invite names, or null when it names none or names nonsense.
     *
     * A missing scheme is filled in rather than refused, because `server=jam.example`
     * is what a person types and `server=https://jam.example` is what a tool
     * produces. A missing *host* is refused, because that is not a server address.
     */
    internal fun sanitizeServerUrl(raw: String?): String? {
        val trimmed = raw?.trim()?.takeIf { it.isNotEmpty() } ?: return null
        val authorityAndPath = trimmed.substringAfter("://")
        if ('@' in authorityAndPath.substringBefore('/') ||
            '\\' in trimmed || trimmed.any { it.isISOControl() }) return null
        for (segment in authorityAndPath.substringAfter('/', "").split('/')) {
            val decoded = percentDecode(segment, strict = true) ?: return null
            if (decoded == "." || decoded == ".." || decoded.any { it == '/' || it == '\\' || it.isISOControl() }) return null
        }
        return ServerUrl.parseAndNormalize(trimmed).normalizedOrNull?.takeIf { it.isNotEmpty() }
    }

    /** A query parameter, percent-decoded, matching the name case-insensitively. */
    internal fun queryParam(query: String, name: String): String? {
        if (query.isBlank()) return null
        return query.split('&').asSequence()
            .map { it.split('=', limit = 2) }
            .firstOrNull { it.size == 2 && percentDecode(it[0]).equals(name, ignoreCase = true) }
            ?.get(1)
            ?.let { percentDecode(it) }
    }

    /** Keep literal plus signs. Server addresses require well-formed escapes at both encoding layers. */
    private fun percentDecode(value: String, strict: Boolean = false): String? {
        if ('%' !in value) return value
        val out = StringBuilder(value.length)
        val bytes = ByteArray(value.length)
        var index = 0
        while (index < value.length) {
            if (value[index] != '%') {
                out.append(value[index++])
                continue
            }
            var count = 0
            while (index < value.length && value[index] == '%') {
                if (index + 2 >= value.length) break
                val hex = value.substring(index + 1, index + 3)
                if (hex.any { it !in "0123456789ABCDEFabcdef" }) break
                bytes[count++] = hex.toInt(16).toByte()
                index += 3
            }
            if (count == 0) {
                if (strict) return null
                out.append(value[index++])
                continue
            }
            try {
                out.append(bytes.decodeToString(endIndex = count, throwOnInvalidSequence = strict))
            } catch (_: CharacterCodingException) {
                return null
            }
        }
        return out.toString()
    }

    private val INVITE_PATH = Regex("""^/?invite/([A-Za-z0-9]{$CODE_LENGTH})/?$""")
    private val INVITE_CODE = Regex("""[A-Za-z0-9]{$CODE_LENGTH}""")
    private val MESSAGE_SEPARATOR = Regex("""[\s<>]+""")
}
