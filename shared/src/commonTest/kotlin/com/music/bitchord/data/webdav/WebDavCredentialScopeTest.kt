package com.music.bitchord.data.webdav

import kotlin.test.Test
import kotlin.test.assertEquals

class WebDavCredentialScopeTest {
    @Test fun omittedPasswordIsScopedToOriginAndAccount() {
        val saved = "https://example.com/Music"
        fun resolve(url: String, user: String = "alice", password: String? = null) =
            WebDavCredentialScope.resolve(saved, "alice", "secret", url, user, password)
        assertEquals("secret", resolve(" example.com/Other/ ", " alice "))
        assertEquals("secret", resolve("https://EXAMPLE.com:443/Other"))
        for (url in listOf("https://other.example/Music", "http://example.com/Music", "https://example.com:444/Music", "")) {
            assertEquals("", resolve(url))
        }
        assertEquals("", resolve(saved, "bob"))
        assertEquals("", resolve(saved, "Alice"))
        assertEquals("", resolve(saved, password = ""))
        assertEquals("new", resolve("https://other.example", password = "new"))
    }
}
