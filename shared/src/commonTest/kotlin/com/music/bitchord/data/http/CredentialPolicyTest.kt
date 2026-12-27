package com.music.bitchord.data.http

import kotlin.test.*

class CredentialPolicyTest {
    @Test fun credentialRedirectsAreBoundToTheFullOrigin() {
        val origin = "https://example.invalid:8443/dav"
        assertTrue(CredentialPolicy.mayRedirect(origin, "$origin/folder", true))
        assertFalse(CredentialPolicy.mayRedirect(origin, "https://example.invalid:8444/dav", true))
        assertFalse(CredentialPolicy.mayRedirect(origin, "https://foreign.invalid/dav", true))
        assertFalse(CredentialPolicy.mayRedirect(origin, "http://example.invalid:8443/dav", true))
        assertFalse(CredentialPolicy.mayRedirect(origin, "https://user:password@example.invalid:8443/dav", true))
    }
    @Test fun publicRedirectsMayCrossOriginsButNeverDowngradeHTTPS() {
        assertTrue(CredentialPolicy.mayRedirect("https://one.invalid", "https://two.invalid", false))
        assertFalse(CredentialPolicy.mayRedirect("https://one.invalid", "http://two.invalid", false))
        assertTrue(CredentialPolicy.sameOrigin("https://EXAMPLE.invalid", "https://example.invalid:443/path"))
    }
    @Test fun onlyAbsoluteWebOriginsCanBeComparedForCredentialReuse() {
        for (value in listOf("/relative", "https:///missing", "http://:8443", "file:///folder", "https://user@example.invalid",
            "https://@example.invalid", "https://example.invalid:65536", "http://localhost:0")) {
            assertFalse(CredentialPolicy.sameOrigin(value, value), value)
            assertFalse(CredentialPolicy.mayRedirect("http://example.invalid", value, false), value)
        }
        assertTrue(CredentialPolicy.sameOrigin("http://[::1]", "http://[::1]:80/folder"))
    }
    @Test fun providerTokensAndQueryKeysDoNotLeaveTheirOrigin() {
        for (name in listOf("Client-Token", "X-Tidal-Token", "x-api-key", "proxy-authorization", "X-Goog-AuthUser")) {
            assertTrue(CredentialPolicy.credentialHeader(name))
        }
        assertFalse(CredentialPolicy.credentialHeader("User-Agent"))
        for (name in listOf("api_key", "APIKEY", "access_token", "token")) {
            val signed = "https://one.invalid/?$name=fixture"
            assertFalse(CredentialPolicy.mayRedirect(signed, "https://two.invalid", false))
            assertTrue(CredentialPolicy.mayRedirect(signed, "https://one.invalid/target", false))
        }
    }
    @Test fun privateRequestsRequireHttpsOutsideExplicitLocalNetworks() {
        assertTrue(CredentialPolicy.canSendCredentials("https://example.invalid"))
        for (host in listOf("localhost", "box.LOCAL.", "127.0.0.1", "10.0.1.2", "192.168.2.3",
            "172.16.0.1", "172.31.2.3", "169.254.2.3", "[::1]", "[fc00::1]", "[fe80::1]")) {
            assertTrue(CredentialPolicy.canSendCredentials("http://$host:8080"), host)
        }
        for (host in listOf("example.invalid", "localhost.example.invalid", "box.local.example.invalid",
            "192.168.1.1.example.invalid", "010.0.0.1", "172.15.1.2", "172.32.0.1", "[2001:db8::1]")) {
            assertFalse(CredentialPolicy.canSendCredentials("http://$host:8080"), host)
        }
    }
}
