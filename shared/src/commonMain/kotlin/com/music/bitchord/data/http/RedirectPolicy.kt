package com.music.bitchord.data.http

import io.ktor.client.request.HttpRequestBuilder
import io.ktor.http.URLBuilder
import io.ktor.http.takeFrom

private val publicRedirectHeaders = setOf("accept", "accept-encoding", "accept-language", "range", "user-agent")
private val absoluteReference = Regex("^[A-Za-z][A-Za-z0-9+.-]*:")

/** Resolve a GET or HEAD Location without carrying the old query into a new resource. */
internal fun HttpRequestBuilder.redirectRequest(location: String, hasProviderCookie: Boolean): HttpRequestBuilder? {
    val reference = location.trim()
    if (reference.isEmpty() || reference.startsWith('#') ||
        reference.any { it.isISOControl() || it == '\\' }
    ) return null
    val from = url.build().toString()
    val target = runCatching {
        when {
            absoluteReference.containsMatchIn(reference) -> CredentialPolicy.origin(reference)
            reference.startsWith("//") -> CredentialPolicy.origin("${url.protocol.name}:$reference")
            // A query-only reference keeps the complete path. Ktor's normal
            // relative-path merge would otherwise drop its last component.
            reference.startsWith('?') -> CredentialPolicy.origin(
                from.substringBefore('#').substringBefore('?') + reference,
            )
            else -> URLBuilder(url).apply {
                // takeFrom(String) appends parameters. It must start empty,
                // even if Location supplies a fresh query with the same key.
                parameters.clear()
                trailingQuery = false
                fragment = ""
                takeFrom(reference)
            }.build()
        }
    }.getOrNull() ?: return null
    val to = target.toString()
    val credentials = hasProviderCookie || headers.names().any(CredentialPolicy::credentialHeader)
    if (!CredentialPolicy.mayRedirect(from, to, credentials)) return null
    if (target.parameters.names().any(CredentialPolicy::credentialParameter) &&
        !CredentialPolicy.canSendCredentials(to)
    ) return null
    return HttpRequestBuilder().apply {
        takeFrom(this@redirectRequest)
        url.parameters.clear()
        url.takeFrom(target)
        if (!CredentialPolicy.sameOrigin(from, to)) {
            // A provider may choose an arbitrary header name for a credential.
            headers.names().filterNot { it.lowercase() in publicRedirectHeaders }.forEach { headers.remove(it) }
        }
    }
}
