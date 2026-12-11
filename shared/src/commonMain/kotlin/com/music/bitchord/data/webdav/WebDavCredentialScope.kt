package com.music.bitchord.data.webdav

import com.music.bitchord.data.http.CredentialPolicy
import com.music.bitchord.data.remote.WebDavConfig

/** A saved secret belongs to an origin and account, not to the settings form. */
object WebDavCredentialScope {
    fun mayReuse(savedUrl: String, savedUsername: String, url: String, username: String): Boolean {
        val before = WebDavConfig.normalizeUrl(savedUrl)
        val after = WebDavConfig.normalizeUrl(url)
        return WebDavConfig.isConfigured(before) && WebDavConfig.isConfigured(after) &&
            savedUsername.trim() == username.trim() && CredentialPolicy.sameOrigin(before, after)
    }

    fun resolve(savedUrl: String, savedUsername: String, savedPassword: String,
                url: String, username: String, password: String?): String =
        password ?: if (mayReuse(savedUrl, savedUsername, url, username)) savedPassword else ""
}
