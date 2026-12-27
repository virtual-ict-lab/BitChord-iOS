package com.music.bitchord.data.innertube

import com.music.bitchord.data.DebugLog
import com.music.bitchord.data.LikeState
import com.music.bitchord.data.http.HttpStatusException
import com.music.bitchord.data.model.LikeStatus
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.Json
import kotlin.test.*

class SessionRequestTest {
    private fun signedIn() {
        Innertube.cookie = "SAPISID=synthetic"
        Innertube.adoptSessionScope("default-page", "default-sync", "2", "visitor", "live-version", true)
        Innertube.adoptPageScope(null, "selected-sync", "3")
    }
    private suspend fun fixture(body: suspend () -> Unit) {
        val transport = Innertube.musicTransport
        val scopeTransport = Innertube.scopeTransport
        val playerTransport = Innertube.playerTransport
        try { body() } finally {
            Innertube.musicTransport = transport
            Innertube.scopeTransport = scopeTransport
            Innertube.playerTransport = playerTransport
            Innertube.cookie = null
            Innertube.adoptPageScope(null, null, null)
        }
    }
    @Test fun selectedChannelNeverInheritsDefaultPage() = runTest {
        fixture {
            signedIn()
            var captured: Innertube.MusicRequest? = null
            Innertube.musicTransport = { captured = it; "{}" }
            Innertube.browse("FEmusic_history")
            val request = assertNotNull(captured)
            assertEquals("3", request.headers["X-Goog-AuthUser"])
            assertNull(request.headers["X-Goog-PageId"])
            assertTrue(request.headers["Authorization"]!!.startsWith("SAPISIDHASH "))
            assertTrue(request.body.contains("selected-sync"))
            assertFalse(request.body.contains("default-sync"))
            assertFalse(request.body.contains("default-page"))
        }
    }

    @Test fun japaneseCatalogDoesNotChangePlaybackRequestLocale() = runTest {
        fixture {
            signedIn()
            val requests = mutableListOf<Innertube.MusicRequest>()
            Innertube.musicTransport = { requests += it; "{}" }
            Innertube.search("曲")
            Innertube.browse("FEmusic_home")
            Innertube.searchSuggestions("曲")
            Innertube.next("abcdefghijk")
            Innertube.playbackTracking("abcdefghijk", signatureTimestamp = null)

            assertEquals(5, requests.size)
            assertTrue(requests.take(4).all { it.body.contains("\"hl\":\"ja\"") })
            assertTrue(requests.take(4).all { it.headers["Accept-Language"]?.startsWith("ja-JP") == true })
            assertTrue(requests.all { it.body.contains("\"gl\":\"US\"") })
            assertTrue(requests.last().body.contains("\"hl\":\"en\""))
            assertNull(requests.last().headers["Accept-Language"])
        }
    }
    @Test fun selectedAccountWithoutChannelIdsDoesNotFallBack() = runTest {
        fixture {
            signedIn()
            Innertube.adoptPageScope(null, null, "7")
            Innertube.musicTransport = {
                assertEquals("7", it.headers["X-Goog-AuthUser"])
                assertNull(it.headers["X-Goog-PageId"])
                assertFalse(it.body.contains("default-sync"))
                "{}"
            }
            Innertube.browse("FEmusic_history")
        }
    }
    @Test fun trackingCredentialsRejectForeignOrigins() = runTest {
        fixture {
            signedIn()
            for (url in listOf("https://foreign.invalid/stats", "http://music.youtube.com/stats",
                "https://music.youtube.com:8443/stats", "https://user:password@music.youtube.com/stats")) {
                assertFailsWith<IllegalArgumentException> { Innertube.pingPlayback(url, "fixture") }
            }
        }
    }
    @Test fun guestRequestsCarryNoAccountCredentials() = runTest {
        fixture {
            Innertube.cookie = null
            Innertube.adoptPageScope(null, null, null)
            Innertube.musicTransport = {
                assertFalse(it.headers.containsKey("Cookie"))
                assertFalse(it.headers.containsKey("Authorization"))
                assertFalse(it.headers.containsKey("X-Goog-AuthUser"))
                "{}"
            }
            Innertube.search("fixture")
        }
    }
    @Test fun personalReadsRequireIdentity() = runTest {
        fixture {
            Innertube.cookie = null
            var requests = 0
            Innertube.musicTransport = { requests++; "{}" }
            assertFailsWith<Innertube.NotSignedInException> { Innertube.browse("FEmusic_history") }
            assertFailsWith<Innertube.NotSignedInException> { Innertube.accountMenu() }
            assertFailsWith<Innertube.NotSignedInException> { Innertube.next("song", requireIdentity = true) }
            assertEquals(0, requests)
        }
    }
    @Test fun accountSwitchDiscardsAnInflightSongMenu() = runTest {
        fixture {
            signedIn()
            Innertube.musicTransport = {
                assertEquals("3", it.headers["X-Goog-AuthUser"])
                Innertube.adoptPageScope("new-page", "new-sync", "4")
                "{}"
            }
            assertFailsWith<Innertube.SessionChangedException> { Innertube.next("song", requireIdentity = true) }
        }
    }
    @Test fun delayedRatingAndMenuCannotUseTheNextAccountsCredentials() = runTest {
        fixture {
            signedIn()
            val generation = Innertube.sessionGeneration
            Innertube.adoptPageScope("new-page", "new-sync", "4")
            var requests = 0
            Innertube.musicTransport = { requests++; "{}" }
            assertFailsWith<Innertube.SessionChangedException> { Innertube.rate("song", LikeStatus.LIKE, generation) }
            assertFailsWith<Innertube.SessionChangedException> {
                Innertube.next("song", requireIdentity = true, generation = generation)
            }
            assertEquals(0, requests)
        }
    }
    @Test fun aRatingReadCannotRefreshAndReplayUnderANewChannel() = runTest {
        fixture {
            signedIn()
            var requests = 0
            Innertube.musicTransport = {
                requests++
                Innertube.adoptPageScope("new-page", "new-sync", "4")
                throw HttpStatusException(401)
            }
            assertFailsWith<Innertube.SessionChangedException> { Innertube.next("song", requireIdentity = true) }
            assertEquals(1, requests)
        }
    }

    @Test fun delayedLibraryChangesCannotBeSubmittedToAnotherChannel() = runTest {
        fixture {
            signedIn()
            val old = Innertube.sessionGeneration
            Innertube.adoptPageScope("new-page", "new-sync", "4")
            var requests = 0
            Innertube.musicTransport = { requests++; "{}" }
            val changes = listOf<suspend () -> Unit>(
                { Innertube.ratePlaylist("list", true, old) },
                { Innertube.setSubscribed("artist", true, old) },
                { Innertube.sendFeedback("fixture", old) },
                { Innertube.createPlaylist("list", com.music.bitchord.data.model.PlaylistPrivacy.PRIVATE, generation = old) },
                { Innertube.deletePlaylist("list", old) },
                { Innertube.addToPlaylist("list", listOf("song"), old) },
                { Innertube.removeFromPlaylist("list", listOf("row" to "song"), old) },
                { Innertube.renamePlaylist("list", "title", old) },
                { Innertube.setPlaylistPrivacy("list", "PRIVATE", old) },
                { Innertube.movePlaylistItem("list", "row", null, old) },
            )
            for (change in changes) assertFailsWith<Innertube.SessionChangedException> { change() }
            assertEquals(0, requests)
        }
    }

    @Test fun successfulHttpStatusDoesNotTurnAnErrorIntoALibraryEdit() = runTest {
        fixture {
            signedIn()
            Innertube.musicTransport = { """{"responseContext":{"mainAppWebResponseContext":{"loggedOut":true}}}""" }
            assertFailsWith<Innertube.AuthenticationException> { Innertube.deletePlaylist("list") }
            assertFailsWith<Innertube.AuthenticationException> { Innertube.sendFeedback("fixture") }
            Innertube.musicTransport = { """{"error":{"code":400}}""" }
            assertFailsWith<Innertube.PlaylistEditRejectedException> { Innertube.addToPlaylist("list", listOf("song")) }
            assertFailsWith<IllegalStateException> { Innertube.deletePlaylist("list") }
            Innertube.musicTransport = { """{"status":"STATUS_FAILED"}""" }
            assertFailsWith<IllegalStateException> { Innertube.deletePlaylist("list") }
            Innertube.musicTransport = { """{"status":"STATUS_SUCCEEDED","error":null}""" }
            Innertube.renamePlaylist("list", "name")
        }
    }

    @Test fun anOldChannelsRejectedWriteDoesNotExpireTheNewAccount() = runTest {
        fixture {
            signedIn()
            Innertube.musicTransport = {
                Innertube.adoptPageScope("new-page", "new-sync", "4")
                throw HttpStatusException(401)
            }
            assertFailsWith<Innertube.SessionChangedException> { Innertube.deletePlaylist("list") }
        }
    }
    @Test fun readingSongMenuReturnsServerRatingWithoutOverwritingSessionEdits() = runTest {
        fixture {
            signedIn()
            LikeState.set("song", LikeStatus.LIKE)
            Innertube.musicTransport = {
                """{"playerOverlays":{"playerOverlayRenderer":{"actions":[{"likeButtonRenderer":{
                    "target":{"videoId":"song"},"likeStatus":"DISLIKE"
                }}]}}}"""
            }
            val answer = CompletableDeferred<Pair<String?, String?>>()
            LibraryActionsBridge.songMenu("song") { value, message -> answer.complete(value to message) }
            val (value, error) = answer.await()
            assertNull(error)
            assertEquals("DISLIKE", Json.parseToJsonElement(assertNotNull(value)).s("likeStatus"))
            assertEquals(LikeStatus.LIKE, LikeState.get("song"))
        }
    }
    @Test fun explicitlySignedOutRatingMutationDoesNotReportSuccessOrReplay() = runTest {
        fixture {
            signedIn()
            var requests = 0
            Innertube.musicTransport = {
                requests++
                """{"responseContext":{"serviceTrackingParams":[{"service":"GFEEDBACK","params":[{"key":"logged_in","value":"0"}]}]}}"""
            }
            assertFailsWith<Innertube.AuthenticationException> {
                Innertube.rate("song", LikeStatus.LIKE)
            }
            assertEquals(1, requests)
        }
    }
    @Test fun obsoleteResponsesCannotBeReturnedAfterAccountSwitch() = runTest {
        fixture {
            signedIn()
            val before = Innertube.sessionGeneration
            Innertube.musicTransport = {
                Innertube.adoptPageScope("new-page", "new-sync", "4")
                "{}"
            }
            assertFailsWith<Innertube.SessionChangedException> { Innertube.browse("FEmusic_home") }
            assertTrue(Innertube.sessionGeneration > before)
        }
    }
    @Test fun immutableSnapshotKeepsItsIdentityAfterSwitch() {
        try {
            signedIn()
            val old = Innertube.requestSession()
            Innertube.adoptPageScope("new-page", "new-sync", "4")
            assertEquals("3", Innertube.authHeaders(old, "https://music.youtube.com")["X-Goog-AuthUser"])
            assertNull(Innertube.authHeaders(old, "https://music.youtube.com")["X-Goog-PageId"])
            assertFailsWith<IllegalArgumentException> { Innertube.authHeaders(old, "https://example.invalid") }
        } finally { Innertube.cookie = null; Innertube.adoptPageScope(null, null, null) }
    }
    @Test fun anonymousPlayerStaysAnonymousWhileSignedIn() = runTest {
        fixture {
            signedIn()
            Innertube.playerTransport = {
                assertNull(it.headers["Cookie"])
                assertNull(it.headers["Authorization"])
                assertFalse(it.body.contains("selected-sync"))
                "{}"
            }
            Innertube.player("fixture", PlayerClient.IOS, authenticated = false)
        }
    }
    @Test fun authenticatedPlayerUsesOneSnapshot() = runTest {
        fixture {
            signedIn()
            Innertube.playerTransport = {
                assertEquals("3", it.headers["X-Goog-AuthUser"])
                assertEquals("SAPISID=synthetic", it.headers["Cookie"])
                assertTrue(it.body.contains("selected-sync"))
                assertTrue(it.url.startsWith("https://music.youtube.com/"))
                "{}"
            }
            Innertube.player("fixture", PlayerClient.WEB_REMIX, authenticated = true)
        }
    }
    @Test fun authenticatedDevicePlayerNamesTheOriginThatWasSigned() = runTest {
        fixture {
            signedIn()
            Innertube.playerTransport = {
                assertEquals("https://www.youtube.com", it.headers["Origin"])
                assertEquals("https://www.youtube.com", it.headers["X-Origin"])
                assertEquals("3", it.headers["X-Goog-AuthUser"])
                assertTrue(it.url.startsWith("https://www.youtube.com/"))
                "{}"
            }
            Innertube.player("fixture", PlayerClient.ANDROID_MUSIC, authenticated = true)
        }
    }
    @Test fun deviceClientRejectionDoesNotDeclareAValidatedAccountExpired() = runTest {
        fixture {
            signedIn()
            var calls = 0
            Innertube.scopeTransport = { """{"LOGGED_IN":true,"SESSION_INDEX":2}""" }
            Innertube.playerTransport = { calls++; throw HttpStatusException(401) }
            assertFailsWith<Innertube.PlayerAuthenticationException> {
                Innertube.player("fixture", PlayerClient.ANDROID_MUSIC, authenticated = true)
            }
            assertEquals(2, calls)
            assertNotNull(Innertube.requestSession().cookie)
        }
    }
    @Test fun mutationIsNeverAutomaticallyReplayed() = runTest {
        fixture {
            signedIn()
            var calls = 0
            Innertube.musicTransport = { calls++; throw HttpStatusException(401) }
            assertFailsWith<Innertube.AuthenticationException> { Innertube.createPlaylist("fixture", com.music.bitchord.data.model.PlaylistPrivacy.PRIVATE) }
            assertEquals(1, calls)
            assertEquals("SAPISID=synthetic", Innertube.cookie)
        }
    }
    @Test fun safeReadRefreshesOnceAndPreservesSelectedChannel() = runTest {
        fixture {
            signedIn()
            var calls = 0
            var shells = 0
            Innertube.scopeTransport = {
                shells++
                """{"LOGGED_IN":true,"DATASYNC_ID":"default-sync||delegated","SESSION_INDEX":2,"INNERTUBE_CLIENT_VERSION":"new-version"}"""
            }
            Innertube.musicTransport = {
                calls++
                if (calls == 1) throw HttpStatusException(401)
                assertEquals("3", it.headers["X-Goog-AuthUser"])
                assertTrue(it.body.contains("selected-sync"))
                "{}"
            }
            Innertube.browse("FEmusic_home")
            assertEquals(2, calls); assertEquals(1, shells)
        }
    }
    @Test fun expiredShellDoesNotBecomeAGuestSession() = runTest {
        fixture {
            signedIn()
            Innertube.musicTransport = { throw HttpStatusException(401) }
            Innertube.scopeTransport = { """{"LOGGED_IN":false,"INNERTUBE_CLIENT_VERSION":"version"}""" }
            assertFailsWith<Innertube.AuthenticationException> { Innertube.browse("FEmusic_history") }
            assertEquals("SAPISID=synthetic", Innertube.cookie)
        }
    }
    @Test fun unresolvedIdentityDoesNotSendAPersonalRequest() = runTest {
        fixture {
            Innertube.cookie = "SAPISID=unresolved"
            Innertube.scopeTransport = { error("offline") }
            var calls = 0
            Innertube.musicTransport = { calls++; "{}" }
            assertFails { Innertube.browse("FEmusic_history") }
            assertEquals(0, calls)
            assertEquals("SAPISID=unresolved", Innertube.cookie)
        }
    }
    @Test fun missingAccountIndexIsNotSilentlyZero() = runTest {
        fixture {
            Innertube.cookie = "SAPISID=unresolved-index"
            Innertube.scopeTransport = { """{"LOGGED_IN":true,"DATASYNC_ID":"unresolved","INNERTUBE_CLIENT_VERSION":"version"}""" }
            var calls = 0
            Innertube.musicTransport = { calls++; "{}" }
            assertFailsWith<Innertube.SessionUnavailableException> { Innertube.browse("FEmusic_history") }
            assertEquals(0, calls)
            assertEquals("SAPISID=unresolved-index", Innertube.cookie)
        }
    }
    @Test fun diagnosticsDoNotExposeCredentialsOrSignedURLs() {
        val text = DebugLog.sanitize("Authorization: Bearer synthetic\nhttps://user:password@example.invalid/private?token=synthetic\nSAPISID=synthetic")
        assertFalse(text.contains("synthetic")); assertFalse(text.contains("password"))
    }

    @Test fun diagnosticsMaskProviderHeadersAndDetachedFields() {
        for (line in listOf(
            "X-Tidal-Token: privateValue", "x-goog-api-key: privateValue", "API_KEY=privateValue",
            "wss://privateValue.invalid/", "source=/Users/privateValue/Music",
            """{"access_token": "user privateValue"}""", "Bearer privateValue",
        )) {
            val result = DebugLog.sanitize("status ok\n$line")
            assertTrue(result.contains("status ok"))
            assertFalse(result.contains("privateValue"))
            assertFalse(result.contains('\n'))
        }
    }
}
