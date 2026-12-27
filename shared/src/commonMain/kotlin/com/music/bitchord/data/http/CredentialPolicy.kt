package com.music.bitchord.data.http

import io.ktor.http.Url

/** Scheme/host/port form a credential boundary, including on redirects. */
object CredentialPolicy {
    // Ktor can resolve relative input against a default host. Only explicit,
    // usable web origins are meaningful for credential checks.
    internal fun origin(value: String): Url? {
        if (!value.startsWith("https://", true) && !value.startsWith("http://", true)) return null
        val authority = value.substringAfter("://").substringBefore('/').substringBefore('?').substringBefore('#')
        if (authority.isBlank() || authority.startsWith(':') || authority.startsWith("[]") ||
            authority.any { it == '@' || it == '%' || it == '\\' || it.isWhitespace() || it.isISOControl() }
        ) return null
        // Url treats the sentinel port 0 as an omitted port. Validate an
        // explicitly supplied port before parsing, including IPv6 literals.
        if (authority.lastIndexOf(':') > authority.lastIndexOf(']')) {
            val port = authority.substringAfterLast(':')
            if (port.any { it !in '0'..'9' } || (port.toIntOrNull() ?: 0) !in 1..65535) return null
        }
        return runCatching { Url(value) }.getOrNull()?.takeIf {
            it.host.isNotBlank() && it.port in 1..65535 && it.user == null && it.password == null
        }
    }

    /** Allow explicit LAN and loopback servers without trusting public HTTP addresses. */
    fun isLocalHost(host: String): Boolean {
        val name = host.lowercase().removeSuffix(".")
        if (name == "localhost" || (name.length > 6 && name.endsWith(".local"))) return true
        if (name.startsWith('[') && name.endsWith(']')) {
            val ipv6 = name.drop(1).dropLast(1)
            if (ipv6 == "::1") return true
            val prefix = ipv6.substringBefore(':', "").toIntOrNull(16) ?: return false
            return prefix in 0xfc00..0xfdff || prefix in 0xfe80..0xfebf
        }
        val octets = name.split('.')
        if (octets.size != 4) return false
        val ip = octets.map { octet ->
            val number = octet.toIntOrNull() ?: return false
            if (number !in 0..255 || number.toString() != octet) return false
            number
        }
        return ip[0] == 127 || ip[0] == 10 ||
            (ip[0] == 172 && ip[1] in 16..31) ||
            (ip[0] == 192 && ip[1] == 168) ||
            (ip[0] == 169 && ip[1] == 254)
    }

    fun canSendCredentials(url: String): Boolean {
        val endpoint = origin(url) ?: return false
        return endpoint.protocol.name == "https" || isLocalHost(endpoint.host)
    }

    internal fun credentialHeader(name: String): Boolean =
        name.equals("Authorization", true) || name.equals("Proxy-Authorization", true) ||
            name.equals("Cookie", true) || name.equals("X-Api-Key", true) ||
            name.startsWith("X-Goog-", true) || name.endsWith("-Token", true)

    internal fun credentialParameter(name: String): Boolean =
        name.equals("api_key", true) || name.equals("apikey", true) ||
            name.equals("access_token", true) || name.equals("token", true)

    private fun Url.sameOriginAs(other: Url): Boolean =
        protocol == other.protocol && host.equals(other.host, ignoreCase = true) && port == other.port

    fun sameOrigin(first: String, second: String): Boolean = runCatching {
        val a = origin(first) ?: return false
        val b = origin(second) ?: return false
        a.sameOriginAs(b)
    }.getOrDefault(false)

    fun mayRedirect(from: String, to: String, carriesCredentials: Boolean): Boolean = runCatching {
        val a = origin(from) ?: return false
        val b = origin(to) ?: return false
        val privateQuery = a.parameters.names().any(::credentialParameter)
        !(a.protocol.name == "https" && b.protocol.name != "https") &&
            (!(carriesCredentials || privateQuery) || a.sameOriginAs(b))
    }.getOrDefault(false)
}
