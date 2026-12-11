package com.music.bitchord.data.innertube

import kotlinx.coroutines.*
import kotlinx.coroutines.test.runTest
import com.metrolist.innertubex.extraction.StreamAttemptDiagnostic
import com.metrolist.innertubex.extraction.StreamDiagnostics
import com.metrolist.innertubex.extraction.StreamResolveException
import com.music.bitchord.data.http.RawHttpBytes
import kotlin.test.*

/** The production resolver shell around upstream extraction, with synthetic media. */
class StreamResolverRecoveryTest {
    private suspend fun fixture(body: suspend () -> Unit) {
        val extract = StreamResolver.extraction
        try {
            Innertube.cookie = null
            StreamResolver.onSessionChanged()
            body()
        } finally {
            StreamResolver.extraction = extract
            Innertube.cookie = null; StreamResolver.onSessionChanged()
        }
    }
    private fun stream(id: String) = StreamResolver.ResolvedStream(
        "https://media.invalid/$id", 128, "audio/mp4", mapOf("User-Agent" to "synthetic-profile"))

    private fun refused(vararg outcomes: String, botCheck: Boolean = false) = StreamResolveException(
        reason = StreamResolveException.Reason.NO_PLAYABLE_STREAM,
        message = "No playable stream found for this track.",
        diagnostics = StreamDiagnostics(
            attempts = outcomes.mapIndexed { index, outcome ->
                StreamAttemptDiagnostic("CLIENT$index", null, "synthetic-profile", outcome, botCheck)
            },
            usedAuthenticatedWatchPage = true,
        ),
    )

    @Test fun ordinarySignedInFailureDoesNotBlockOtherTracks() = runTest {
        fixture {
            Innertube.cookie = "SAPISID=synthetic"
            val original = refused("selection:po_token", "playability:LOGIN_REQUIRED", "request:IOException")
            StreamResolver.extraction = { _, _ -> throw original }
            assertSame(original, assertFails { StreamResolver.resolve("failed") })
            StreamResolver.extraction = { id, _ -> stream(id) }
            assertEquals(stream("other"), StreamResolver.resolve("other"))
        }
    }

    @Test fun replayAfterATemporaryFailureStartsANewExtraction() = runTest {
        fixture {
            Innertube.cookie = "SAPISID=synthetic"
            val original = refused("request:IOException")
            var attempts = 0
            StreamResolver.extraction = { _, _ -> attempts++; throw original }
            assertSame(original, assertFails { StreamResolver.resolve("failed") })
            StreamResolver.forgetPlaybackUrl("failed")
            StreamResolver.extraction = { id, _ -> attempts++; stream(id) }
            assertEquals(stream("failed"), StreamResolver.resolve("failed"))
            assertEquals(2, attempts)
        }
    }

    @Test fun signedInLoginRequiredAloneIsNotProofOfABotCheck() = runTest {
        fixture {
            Innertube.cookie = "SAPISID=synthetic"
            val original = refused("playability:LOGIN_REQUIRED")
            StreamResolver.extraction = { _, _ -> throw original }
            assertSame(original, assertFails { StreamResolver.resolve("account-gate") })
        }
    }

    @Test fun confirmedVerificationPausesOtherResolutionsWithSignedInWording() = runTest {
        fixture {
            Innertube.cookie = "SAPISID=synthetic"
            val original = refused("playability:LOGIN_REQUIRED", botCheck = true)
            var attempts = 0
            StreamResolver.extraction = { _, _ -> attempts++; throw original }
            for (id in listOf("challenged", "other")) {
                val error = assertFailsWith<StreamResolver.BotCheckException> { StreamResolver.resolve(id) }
                assertContains(error.message.orEmpty(), "even signed in")
                if (id == "challenged") assertSame(original, error.cause) else assertNull(error.cause)
            }
            assertEquals(1, attempts)
            Innertube.cookie = "SAPISID=different-synthetic-account"
            StreamResolver.extraction = { id, _ -> stream(id) }
            assertEquals(stream("other"), StreamResolver.resolve("other"))
        }
    }

    @Test fun recoveryResultIsSharedByBothListenersAndCachedForTheNextOne() = runTest {
        fixture {
            Innertube.cookie = "SAPISID=synthetic"
            val original = refused("request:IOException")
            StreamResolver.extraction = { _, _ -> throw original }
            assertSame(original, assertFails { StreamResolver.resolve("track") })

            val started = CompletableDeferred<Unit>()
            val finish = CompletableDeferred<Unit>()
            var attempts = 0
            StreamResolver.extraction = { id, _ ->
                attempts++
                started.complete(Unit)
                finish.await()
                stream(id)
            }
            val prefetch = async { StreamResolver.resolve("track", retryAfterFailure = true) }
            started.await()
            val playback = async(start = CoroutineStart.UNDISPATCHED) {
                StreamResolver.resolve("track", retryAfterFailure = true)
            }
            finish.complete(Unit)
            assertEquals(stream("track"), prefetch.await())
            assertEquals(stream("track"), playback.await())
            assertEquals(stream("track"), StreamResolver.resolve("track", retryAfterFailure = true))
            assertEquals(1, attempts)
        }
    }

    @Test fun recoveryRetriesOnceAfterSharingAFailedOrdinaryLookup() = runTest {
        fixture {
            val original = refused("request:IOException")
            val ordinaryStarted = CompletableDeferred<Unit>()
            val failOrdinary = CompletableDeferred<Unit>()
            var attempts = 0
            StreamResolver.extraction = { id, _ ->
                if (++attempts == 1) {
                    ordinaryStarted.complete(Unit)
                    failOrdinary.await()
                    throw original
                }
                stream(id)
            }

            val ordinary = async { runCatching { StreamResolver.resolve("track") } }
            ordinaryStarted.await()
            val recovery = async(start = CoroutineStart.UNDISPATCHED) {
                StreamResolver.resolve("track", retryAfterFailure = true)
            }
            failOrdinary.complete(Unit)

            assertSame(original, ordinary.await().exceptionOrNull())
            assertEquals(stream("track"), recovery.await())
            assertEquals(2, attempts)
        }
    }

    @Test fun oneTracksRecoveryDoesNotPreventOtherResolutionsOrNormalReplay() = runTest {
        fixture {
            Innertube.cookie = "SAPISID=synthetic"
            val healthyStarted = CompletableDeferred<Unit>()
            val finishHealthy = CompletableDeferred<Unit>()
            var failedTrackAttempts = 0
            StreamResolver.extraction = { id, _ ->
                if (id == "healthy") {
                    healthyStarted.complete(Unit)
                    finishHealthy.await()
                }
                if (id == "failed" && ++failedTrackAttempts == 1) throw refused("request:IOException")
                stream(id)
            }
            val healthy = async { StreamResolver.resolve("healthy") }
            healthyStarted.await()
            try {
                assertFailsWith<StreamResolveException> { StreamResolver.resolve("failed", retryAfterFailure = true) }
                assertFailsWith<StreamResolver.RecoveryAlreadyAttemptedException> {
                    StreamResolver.resolve("failed", retryAfterFailure = true)
                }
                assertEquals(stream("other"), StreamResolver.resolve("other", retryAfterFailure = true))
                assertEquals(stream("failed"), StreamResolver.resolve("failed"))
                assertEquals(2, failedTrackAttempts)
            } finally {
                finishHealthy.complete(Unit)
            }
            assertEquals(stream("healthy"), healthy.await())
        }
    }

    @Test fun abandoningARecoveryDoesNotBlockTheNextAttempt() = runTest {
        fixture {
            val started = CompletableDeferred<Unit>()
            StreamResolver.extraction = { _, _ -> started.complete(Unit); awaitCancellation() }
            val prefetch = async { StreamResolver.resolve("track", retryAfterFailure = true) }
            started.await()
            prefetch.cancelAndJoin()
            StreamResolver.extraction = { id, _ -> stream(id) }
            assertEquals(stream("track"), StreamResolver.resolve("track", retryAfterFailure = true))
        }
    }

    @Test fun clientDiagnosticsContainsOnlyOutcomesAndKeepsTheOriginalFailure() {
        val failure = refused("playability:LOGIN_REQUIRED", botCheck = true)
        val checked = StreamResolver.BotCheckException(signedIn = true, cause = failure)
        assertEquals("\n[clients] CLIENT0=bot_verification_required", PlayerBridge.clientOutcomes(checked))
        assertEquals("\n[clients] CLIENT0=request:IOException",
            PlayerBridge.clientOutcomes(refused("request:IOException")))
    }

    @Test fun openingRangeMustBePartialMediaAndCannotAcceptTruncatedFullBody() {
        val bytes = ByteArray(MIN_FIRST_RANGE_BYTES) { 7 }
        assertContentEquals(bytes, validateFirstMediaRange(RawHttpBytes(206, bytes, "audio/mp4")))
        assertFailsWith<InvalidFirstMediaRangeException> {
            validateFirstMediaRange(RawHttpBytes(403, bytes, "text/html"))
        }
        assertFailsWith<InvalidFirstMediaRangeException> {
            validateFirstMediaRange(RawHttpBytes(206, bytes, "text/html"))
        }
        assertFailsWith<InvalidFirstMediaRangeException> {
            validateFirstMediaRange(RawHttpBytes(206, bytes, "application/json"))
        }
        assertFailsWith<InvalidFirstMediaRangeException> {
            validateFirstMediaRange(RawHttpBytes(206, bytes, "video/mp4"), "audio/mp4")
        }
        assertFailsWith<InvalidFirstMediaRangeException> {
            validateFirstMediaRange(RawHttpBytes(206, null, "audio/mp4"))
        }
        assertFailsWith<InvalidFirstMediaRangeException> {
            validateFirstMediaRange(RawHttpBytes(206, ByteArray(0), "audio/mp4"))
        }
        assertFailsWith<InvalidFirstMediaRangeException> {
            validateFirstMediaRange(RawHttpBytes(206, ByteArray(1_024), "audio/mp4"))
        }
    }

    @Test fun resolutionReturnsUrlWithoutASeparateMediaProbe() = runTest {
        fixture {
            var attempts = 0
            StreamResolver.extraction = { _, _ -> attempts++; stream("direct") }
            val first = StreamResolver.resolve("track")!!
            val cached = StreamResolver.resolve("track")!!
            assertEquals("https://media.invalid/direct", first.url)
            assertEquals(first, cached)
            assertEquals(1, attempts)
        }
    }
    @Test fun distinctTracksResolveIndependently() = runTest {
        fixture {
            var attempts = 0
            StreamResolver.extraction = { id, _ -> attempts++; stream(id) }
            assertNotNull(StreamResolver.resolve("bad"))
            assertEquals(1, attempts)
            assertNotNull(StreamResolver.resolve("good"))
            assertEquals(2, attempts)
        }
    }
    @Test fun duplicateRequestsShareOneExtraction() = runTest {
        fixture {
            var requests = 0
            val entered = CompletableDeferred<Unit>(); val release = CompletableDeferred<Unit>()
            StreamResolver.extraction = { id, _ -> requests++; entered.complete(Unit); release.await(); stream(id) }
            val first = async { StreamResolver.resolve("shared") }
            entered.await()
            val second = async { StreamResolver.resolve("shared") }
            yield(); release.complete(Unit)
            assertEquals(first.await(), second.await()); assertEquals(1, requests)
        }
    }

    @Test fun aPlaybackRefreshJoinsInFlightPrefetch() = runTest {
        fixture {
            val started = CompletableDeferred<Unit>()
            val release = CompletableDeferred<Unit>()
            var attempts = 0
            StreamResolver.extraction = { id, _ ->
                attempts++
                started.complete(Unit)
                release.await()
                stream(id)
            }
            val prefetch = async { StreamResolver.resolve("track") }
            started.await()
            PlayerBridge.forgetPlaybackUrl("track")
            val playback = async(start = CoroutineStart.UNDISPATCHED) { StreamResolver.resolve("track") }
            release.complete(Unit)
            assertEquals(prefetch.await(), playback.await())
            assertEquals(1, attempts)
        }
    }
    @Test fun freshRetryReplacesPendingExtractionWithoutInvalidatingAnotherTrack() = runTest {
        fixture {
            val started = CompletableDeferred<Unit>()
            val release = CompletableDeferred<Unit>()
            val oldFinished = CompletableDeferred<Unit>()
            val other = stream("other")
            StreamResolver.extraction = { id, _ ->
                if (id == "other") other else {
                    started.complete(Unit)
                    try { withContext(NonCancellable) { release.await() }; stream("old") }
                    finally { oldFinished.complete(Unit) }
                }
            }
            assertEquals(other, StreamResolver.resolve("other"))
            val old = async { StreamResolver.resolve("track") }
            started.await()
            try {
                StreamResolver.forgetPlaybackUrl("track")
                StreamResolver.extraction = { id, _ ->
                    check(id == "track")
                    stream("new")
                }
                assertEquals(stream("new"), StreamResolver.resolve("track"))
                assertEquals(other, StreamResolver.resolve("other"))
            } finally {
                release.complete(Unit)
            }
            oldFinished.await()
            assertEquals(stream("old"), old.await()) // Only the original listener receives its old result.
            StreamResolver.extraction = { _, _ -> error("Fresh value should already be cached") }
            assertEquals(stream("new"), StreamResolver.resolve("track"))
        }
    }

    @Test fun cancellingOneListenerDoesNotCancelAnother() = runTest {
        fixture {
            val entered = CompletableDeferred<Unit>(); val release = CompletableDeferred<Unit>()
            StreamResolver.extraction = { id, _ -> entered.complete(Unit); release.await(); stream(id) }
            val first = async { StreamResolver.resolve("shared") }; entered.await()
            val second = async { StreamResolver.resolve("shared") }; yield()
            first.cancelAndJoin(); release.complete(Unit)
            assertNotNull(second.await())
        }
    }
    @Test fun abandonedSelectionCancelsItsExtraction() = runTest {
        fixture {
            val entered = CompletableDeferred<Unit>(); val cancelled = CompletableDeferred<Unit>()
            StreamResolver.extraction = { _, _ ->
                try { entered.complete(Unit); awaitCancellation() }
                finally { cancelled.complete(Unit) }
            }
            val selection = async { StreamResolver.resolve("abandoned") }; entered.await()
            selection.cancelAndJoin(); withContext(Dispatchers.Default) { withTimeout(3000) { cancelled.await() } }
        }
    }
    @Test fun accountSwitchRejectsObsoleteResponseAndDoesNotRetainIt() = runTest {
        fixture {
            StreamResolver.extraction = { id, _ ->
                Innertube.cookie = "SAPISID=synthetic-new-account"; stream(id)
            }
            assertFailsWith<CancellationException> { StreamResolver.resolve("switch") }
            StreamResolver.extraction = { id, _ -> stream("new-$id") }
            assertTrue(StreamResolver.resolve("switch")!!.url.endsWith("new-switch"))
        }
    }
    @Test fun tailRefusalInvalidatesOnlyIssuedTrackUrl() = runTest {
        fixture {
            var reads = 0
            StreamResolver.extraction = { id, _ -> stream("$id-${++reads}") }
            val original = StreamResolver.resolve("track")!!
            val other = StreamResolver.resolve("other")!!
            StreamResolver.onPlaybackRefused(original.url, 403)
            assertEquals(other, StreamResolver.resolve("other"))
            assertNotEquals(original.url, StreamResolver.resolve("track")!!.url)
            assertEquals(3, reads)
        }
    }
    @Test fun bitrateRequestsAreNotCoalescedAcrossDifferentCeilings() = runTest {
        fixture {
            val ceilings = mutableListOf<Int>()
            StreamResolver.extraction = { id, ceiling -> ceilings += ceiling; stream("$id-$ceiling") }
            assertNotEquals(StreamResolver.resolve("quality", 64), StreamResolver.resolve("quality", Int.MAX_VALUE))
            assertEquals(listOf(64, Int.MAX_VALUE), ceilings)
        }
    }
}
