package com.music.bitchord.data.scrobbling

import com.music.bitchord.data.settings.AppSettings
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch
import kotlin.time.Clock
import kotlin.time.ExperimentalTime

@OptIn(ExperimentalTime::class)
object ScrobbleBridge {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)

    fun interface AuthCallback {
        fun onResult(ok: Boolean, message: String?)
    }

    fun lastFmAuthUrl(callback: AuthCallback) {
        val attempt = if (AppSettings.lastFmEnabled.value) LastFM.authorization.begin() else null
        if (attempt == null) {
            callback.onResult(false, "Last.fm authorization was cancelled.")
            return
        }
        scope.launch {
            val token = LastFM.getToken()
            if (token == null) {
                LastFM.authorization.cancel(attempt)
                callback.onResult(false, "Need a Last.fm API key and secret in Settings.")
            } else if (LastFM.authorization.issued(attempt, token)) {
                // Swift holds only the browser URL and a local attempt id.
                callback.onResult(true, LastFM.authUrl(token) + "\n$attempt")
            } else {
                callback.onResult(false, "Last.fm authorization was cancelled.")
            }
        }
    }

    fun lastFmAuthorizationPending(requestId: String): Boolean =
        AppSettings.lastFmEnabled.value && LastFM.authorization.providerToken(requestId) != null

    fun cancelLastFmAuthorization(requestId: String) = LastFM.authorization.cancel(requestId)

    fun lastFmSignedIn(): Boolean = AppSettings.lastFmSession.value.isNotEmpty()

    fun lastFmComplete(requestId: String, callback: AuthCallback) {
        scope.launch {
            val token = LastFM.authorization.providerToken(requestId)
            if (token == null || !AppSettings.lastFmEnabled.value) {
                callback.onResult(false, "Last.fm authorization was cancelled.")
                return@launch
            }
            val session = LastFM.getSession(token)
            if (session == null || session.first.isBlank() || session.second.isBlank()) {
                LastFM.authorization.cancel(requestId)
                callback.onResult(false, "Last.fm didn't return a session. Authorise the token first.")
            } else if (!lastFmAuthorizationPending(requestId)) {
                callback.onResult(false, "Last.fm authorization was cancelled.")
            } else if (!AppSettings.finishLastFmAuthorization(requestId, session.first, session.second)) {
                LastFM.authorization.cancel(requestId)
                callback.onResult(false, "Could not save the Last.fm session in Keychain. Please try again.")
            } else {
                callback.onResult(true, session.first)
            }
        }
    }

    fun nowPlaying(artist: String, title: String, album: String?, durationSec: Int, positionMs: Long) {
        scope.launch {
            if (AppSettings.lastFmEnabled.value && AppSettings.lastFmNowPlaying.value) {
                runCatching { LastFM.updateNowPlaying(artist, title, album, durationSec) }
            }
            if (AppSettings.listenBrainzEnabled.value) {
                runCatching { ListenBrainz.playingNow(artist, title, album, durationSec * 1000L, positionMs) }
            }
        }
    }

    fun scrobble(artist: String, title: String, album: String?, durationSec: Int) {
        scope.launch {
            val ts = Clock.System.now().toEpochMilliseconds() / 1000
            if (AppSettings.lastFmEnabled.value && AppSettings.lastFmScrobble.value) {
                runCatching { LastFM.scrobble(artist, title, album, ts, durationSec) }
            }
            if (AppSettings.listenBrainzEnabled.value) {
                runCatching { ListenBrainz.scrobble(artist, title, album, durationSec * 1000L, ts) }
            }
        }
    }
}
