package com.music.bitchord.data.settings

import kotlinx.serialization.json.*
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharingStarted
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.stateIn
import kotlinx.coroutines.sync.Mutex
import com.music.bitchord.data.library.LocalMusicSort
import com.music.bitchord.data.library.LocalViewType
import com.music.bitchord.data.lyrics.LyricsSource
import com.music.bitchord.data.lyrics.normalizePaxSenixApiKey
import com.music.bitchord.data.remote.WebDavConfig
import com.music.bitchord.data.scrobbling.LastFM
import com.music.bitchord.data.webdav.WebDavCredentialScope
import io.ktor.http.Url

/** Providers enabled for a fresh install; explicit saved choices are handled separately. */
internal fun defaultEnabledLyricsSources(): Set<LyricsSource> =
    LyricsSource.entries.filter { it != LyricsSource.SIMP_MUSIC }.toSet()

/**
 * The stream ceiling for a connection, and — via [permits] — which sources that
 * ceiling is willing to pay for.
 *
 * [LOSSLESS] is a rung rather than a boolean because it is a *stream* ceiling,
 * distinct from [DownloadQuality]'s: a file saved to the device is paid for once
 * and kept forever, whereas a stream is bytes spent again on every replay. The
 * two therefore have independent settings, and conflating them is what made the
 * port unable to express "lossless when I'm on Wi-Fi" at all.
 */
enum class SoundMode { TRANSPARENT, ENHANCED }
enum class ClarityPreset { REFERENCE, SPEAKER, HEADPHONE, DAC }
enum class LoudnessMode { OFF, TRACK, ALBUM }
data class ClarityTuning(val preset: ClarityPreset = ClarityPreset.REFERENCE, val wet: Float = 1f, val trimsDb: List<Float> = List(8) { 0f })

enum class AudioQuality(val maxKbps: Int, val label: String) {
    LOW(64, "Low"),
    MEDIUM(Int.MAX_VALUE, "Medium"),
    HIGH(Int.MAX_VALUE, "High"),
    LOSSLESS(Int.MAX_VALUE, "Lossless"),
    ;

    /**
     * Whether a source of this kind is worth asking at this ceiling.
     *
     * The mechanism that decides which sources may answer before YouTube on a
     * given connection, and it is a property of the *ceiling* rather than of the
     * source: at [LOW] and [MEDIUM] there is no point asking an addon to search
     * its catalogue for a FLAC, because the answer would be transcoded down to
     * something JioSaavn already has, and the search is the expensive part. At
     * [HIGH] the addon is worth a look; at [LOSSLESS] it is the only thing that
     * can answer at all.
     */
    fun permits(kind: com.music.bitchord.data.sources.SourceKind): Boolean = when (this) {
        LOW, MEDIUM -> kind == com.music.bitchord.data.sources.SourceKind.YOUTUBE
        HIGH -> !kind.canServeLossless
        LOSSLESS -> true
    }

    companion object {
        fun fromName(raw: String): AudioQuality =
            entries.firstOrNull { it.name.equals(raw, ignoreCase = true) } ?: LOSSLESS
    }
}

enum class DownloadQuality(val maxKbps: Int, val keepsLossless: Boolean, val label: String) {
    STANDARD(128, false, "Standard"),
    HIGH(Int.MAX_VALUE, false, "High"),
    LOSSLESS(Int.MAX_VALUE, true, "Lossless"),
    ;

    companion object {
        fun fromName(raw: String): DownloadQuality =
            entries.firstOrNull { it.name.equals(raw, ignoreCase = true) } ?: LOSSLESS
    }
}

internal class WebDavConnection(val url: String, val username: String, credential: SecretRead) {
    val credentialAvailable = credential.available
    val password = if (credentialAvailable) credential.value.orEmpty() else ""
    // Cache entries retain only this per-connection identity, never the credentials.
    val artworkScope = Any()
}

/** Keep a failed read distinct from a confirmed anonymous account. The same
 * lock covers late reads and account changes, so a retry cannot publish a
 * replacement password against the previous server. */
internal class WebDavSettings(
    initialUrl: String,
    initialUsername: String,
    private val readCredential: () -> SecretRead,
    private val persistUrl: (String) -> Unit,
    private val persistUsername: (String) -> Unit,
) {
    private val edits = Mutex()
    private val active = MutableStateFlow(WebDavConnection(initialUrl, initialUsername, readCredential()))
    private val currentUrl = MutableStateFlow(initialUrl)
    private val currentUsername = MutableStateFlow(initialUsername)
    private val currentPassword = MutableStateFlow(active.value.password)
    val url = currentUrl.asStateFlow()
    val username = currentUsername.asStateFlow()
    val password = currentPassword.asStateFlow()

    val connection: WebDavConnection get() {
        if (active.value.credentialAvailable || !edits.tryLock()) return active.value
        return try { readIfNeeded() } finally { edits.unlock() }
    }

    private fun readIfNeeded(): WebDavConnection {
        val previous = active.value
        if (previous.credentialAvailable) return previous
        val credential = readCredential()
        if (!credential.available) return previous
        val restored = WebDavConnection(previous.url, previous.username, credential)
        active.value = restored
        currentPassword.value = restored.password
        return restored
    }

    fun save(url: String, username: String, password: String?, writeCredential: (String?) -> Boolean): Boolean {
        if (url.isNotEmpty() && !WebDavConfig.isConfigured(url)) return false
        val normalizedUrl = WebDavConfig.normalizeUrl(url)
        val trimmedUsername = username.trim()
        if (trimmedUsername.any { it.isISOControl() } || !edits.tryLock()) return false
        try {
            val previous = if (password == null) readIfNeeded() else active.value
            // A blank form must not commit an unknown credential as empty, even
            // when the Keychain becomes writable between reading and saving.
            if (password == null && !previous.credentialAvailable) return false
            val sameAccount = WebDavCredentialScope.mayReuse(previous.url, previous.username, normalizedUrl, trimmedUsername)
            val replacement = password ?: if (sameAccount) null else ""
            if (replacement != null) {
                val detach = !sameAccount && replacement.isNotEmpty() && previous.url.isNotEmpty()
                if (detach) persistUrl("")
                if (!writeCredential(replacement.ifEmpty { null })) {
                    if (detach) persistUrl(previous.url)
                    return false
                }
            }
            persistUsername(trimmedUsername)
            persistUrl(normalizedUrl)
            val next = WebDavConnection(normalizedUrl, trimmedUsername, SecretRead(replacement ?: previous.password, true))
            active.value = next
            currentPassword.value = next.password
            currentUsername.value = next.username
            currentUrl.value = next.url
            return true
        } finally {
            edits.unlock()
        }
    }
}

/** A custom source's path can contain an access token. Prefer the Keychain, and
 * erase the legacy preference only when there is a durable replacement. */
internal fun migrateCustomSourceUrl(
    legacy: String,
    saved: SecretRead,
    write: (String) -> Boolean,
    removeLegacy: () -> Unit,
): SecretRead {
    if (!saved.available) return SecretRead(null, false)
    val current = saved.value ?: legacy.trim()
    if (legacy.isNotEmpty()) {
        if (saved.value == null && current.isNotEmpty() && !write(current)) return SecretRead(null, false)
        removeLegacy()
    }
    return SecretRead(current.ifEmpty { null }, true)
}

/** Retry a deferred migration when a source is next needed after device unlock.
 * An explicit edit, including deletion, supersedes any pending migration. */
internal class CustomSourceSetting(
    private val key: String,
    readLegacy: (String) -> String,
    private val removeLegacy: (String) -> Unit,
    readSecret: (String) -> SecretRead = PlatformSettings::readSecret,
    writeSecret: (String, String?) -> Boolean = PlatformSettings::writeSecret,
) {
    private val credential = IntegrationCredential(
        key,
        read = { name ->
            migrateCustomSourceUrl(
                readLegacy(name), readSecret(name),
                write = { writeSecret(name, it) },
                removeLegacy = { removeLegacy(name) },
            )
        },
        write = writeSecret,
    )

    init { credential.state } // Try to remove the legacy preference at launch.
    val url: StateFlow<String> get() = credential.state
    fun save(value: String): Boolean = credential.save(value) { removeLegacy(key) }
}

/**
 * Keep the previous usable value until Keychain commits an edit. A locked
 * first read is retried on access after the device is unlocked.
 */
internal class IntegrationCredential(
    private val key: String,
    private val read: (String) -> SecretRead = PlatformSettings::readSecret,
    private val write: (String, String?) -> Boolean = PlatformSettings::writeSecret,
) {
    private val edits = Mutex()
    private val current = MutableStateFlow("")
    private val view = current.asStateFlow()
    private var loaded = false

    val state: StateFlow<String> get() {
        if (!edits.tryLock()) return view
        try {
            if (!loaded) {
                val result = read(key)
                if (result.available) {
                    current.value = result.value.orEmpty()
                    loaded = true
                }
            }
            return view
        } finally {
            edits.unlock()
        }
    }

    fun save(value: String, afterCommit: (changed: Boolean) -> Unit = {}): Boolean {
        if (!edits.tryLock()) return false
        try {
            val trimmed = value.trim()
            if (!write(key, trimmed.ifEmpty { null })) return false
            val changed = !loaded || current.value != trimmed
            current.value = trimmed
            loaded = true
            afterCommit(changed)
            return true
        } finally {
            edits.unlock()
        }
    }
}

/**
 * The signed-in account, as far as the settings tier needs to describe it.
 *
 * Only what one feature asked for, which is the point: a party needs a name to call
 * somebody and a face to put beside it, and holding the rest of an account in a
 * process-wide cache to serve that would be more account in memory than the app
 * needs to be holding.
 */
data class PartyAccount(
    val name: String,
    val email: String,
    val avatarUrl: String?,
)

/**
 * Port of upstream `data/settings/AppSettings.kt`. Keys match Android so a
 * settings dump is readable across ports. Backed by [PlatformSettings].
 */
object AppSettings {

    private val settings = PlatformSettings

    private const val KEY_LISTEN_SERVER = "listen_together_server"
    private const val KEY_LISTEN_NICKNAME = "listen_together_nickname"
    private const val KEY_CUSTOM_SOURCE = "custom_source_url"
    private const val KEY_ARTIST_ENDPOINT = "artist_signatures_wikimedia_url"

    // The same key names upstream uses, so a settings dump reads the same across ports.
    private const val KEY_WEBDAV_URL = "webdav_url"
    private const val KEY_WEBDAV_USERNAME = "webdav_username"
    private const val KEY_WEBDAV_PASSWORD = "webdav_password"
    private const val KEY_UPGRADE_LENGTH_SLACK_SECONDS = "upgrade_length_slack_seconds"

    /**
     * The longest nickname stored.
     *
     * Bounded on the way in rather than on the way out, because the name is sent to
     * every other device in the party and rendered in a list row on each of them.
     */
    private const val MAX_NICKNAME_LENGTH = 48

    // ---- Playback ----------------------------------------------------------
    private val _crossfadeSeconds = MutableStateFlow(settings.getInt("crossfade_seconds", 0))
    val crossfadeSeconds: StateFlow<Int> = _crossfadeSeconds.asStateFlow()
    fun setCrossfadeSeconds(value: Int) {
        _crossfadeSeconds.value = value.coerceIn(0, 12)
        settings.putInt("crossfade_seconds", _crossfadeSeconds.value)
    }

    private val _smartFadeEnabled = MutableStateFlow(settings.getBoolean("smart_fade_enabled", true))
    val smartFadeEnabled: StateFlow<Boolean> = _smartFadeEnabled.asStateFlow()
    fun setSmartFadeEnabled(value: Boolean) {
        _smartFadeEnabled.value = value
        settings.putBoolean("smart_fade_enabled", value)
    }

    private val _spatialAudio = MutableStateFlow(settings.getBoolean("spatial_audio", false))
    val spatialAudio: StateFlow<Boolean> = _spatialAudio.asStateFlow()
    fun setSpatialAudio(value: Boolean) {
        _spatialAudio.value = value
        settings.putBoolean("spatial_audio", value)
    }

    private val _autoplay = MutableStateFlow(settings.getBoolean("autoplay", true))
    val autoplay: StateFlow<Boolean> = _autoplay.asStateFlow()
    fun setAutoplay(value: Boolean) {
        _autoplay.value = value
        settings.putBoolean("autoplay", value)
    }

    private val _skipSilence = MutableStateFlow(settings.getBoolean("skip_silence", false))
    val skipSilence: StateFlow<Boolean> = _skipSilence.asStateFlow()
    fun setSkipSilence(value: Boolean) {
        _skipSilence.value = value
        settings.putBoolean("skip_silence", value)
    }

    private fun Float.playbackRate() = takeIf { it.isFinite() }?.coerceIn(0.5f, 2.0f) ?: 1.0f
    private val _playbackSpeed = MutableStateFlow(settings.getFloat("playback_speed", 1.0f).playbackRate())
    val playbackSpeed: StateFlow<Float> = _playbackSpeed.asStateFlow()
    fun setPlaybackSpeed(value: Float) {
        _playbackSpeed.value = value.playbackRate()
        settings.putFloat("playback_speed", _playbackSpeed.value)
    }

    private val _audioQualityWifi = MutableStateFlow(
        AudioQuality.fromName(settings.getString("audio_quality_wifi", "LOSSLESS")),
    )
    val audioQualityWifi: StateFlow<AudioQuality> = _audioQualityWifi.asStateFlow()
    fun setAudioQualityWifi(value: String) {
        val q = AudioQuality.fromName(value)
        _audioQualityWifi.value = q
        settings.putString("audio_quality_wifi", q.name)
    }

    private val _audioQualityCellular = MutableStateFlow(
        AudioQuality.fromName(settings.getString("audio_quality_cellular", AudioQuality.MEDIUM.name)),
    )
    val audioQualityCellular: StateFlow<AudioQuality> = _audioQualityCellular.asStateFlow()
    fun setAudioQualityCellular(value: String) {
        val q = AudioQuality.fromName(value)
        _audioQualityCellular.value = q
        settings.putString("audio_quality_cellular", q.name)
    }

    private val _downloadQuality = MutableStateFlow(
        DownloadQuality.fromName(settings.getString("download_quality", "LOSSLESS")),
    )
    val downloadQuality: StateFlow<DownloadQuality> = _downloadQuality.asStateFlow()
    fun setDownloadQuality(value: String) {
        val q = DownloadQuality.fromName(value)
        _downloadQuality.value = q
        settings.putString("download_quality", q.name)
    }

    private val _wifiOnlyDownloads = MutableStateFlow(settings.getBoolean("wifi_only_downloads", true))
    val wifiOnlyDownloads: StateFlow<Boolean> = _wifiOnlyDownloads.asStateFlow()
    fun setWifiOnlyDownloads(value: Boolean) {
        _wifiOnlyDownloads.value = value
        settings.putBoolean("wifi_only_downloads", value)
    }

    private val _showNerdStats = MutableStateFlow(settings.getBoolean("show_nerd_stats", false))
    val showNerdStats: StateFlow<Boolean> = _showNerdStats.asStateFlow()
    fun setShowNerdStats(value: Boolean) {
        _showNerdStats.value = value
        settings.putBoolean("show_nerd_stats", value)
    }

    private val _animatedCanvas = MutableStateFlow(settings.getBoolean("animated_canvas", true))
    val animatedCanvas: StateFlow<Boolean> = _animatedCanvas.asStateFlow()
    fun setAnimatedCanvas(value: Boolean) {
        _animatedCanvas.value = value
        settings.putBoolean("animated_canvas", value)
    }

    private val _canvasOverCellular = MutableStateFlow(settings.getBoolean("canvas_over_cellular", false))
    val canvasOverCellular: StateFlow<Boolean> = _canvasOverCellular.asStateFlow()
    fun setCanvasOverCellular(value: Boolean) {
        _canvasOverCellular.value = value
        settings.putBoolean("canvas_over_cellular", value)
    }

    private val _prioritizeSpotifyCanvas = MutableStateFlow(
        settings.getBoolean("prioritize_spotify_canvas", false),
    )
    val prioritizeSpotifyCanvas: StateFlow<Boolean> = _prioritizeSpotifyCanvas.asStateFlow()
    fun setPrioritizeSpotifyCanvas(value: Boolean) {
        _prioritizeSpotifyCanvas.value = value
        settings.putBoolean("prioritize_spotify_canvas", value)
    }

    // ---- Appearance --------------------------------------------------------
    private val _themeMode = MutableStateFlow(settings.getString("theme_mode", "dark"))
    val themeMode: StateFlow<String> = _themeMode.asStateFlow()
    fun setThemeMode(value: String) {
        _themeMode.value = value
        settings.putString("theme_mode", value)
    }

    private val _reduceDynamicBlur = MutableStateFlow(settings.getBoolean("reduce_dynamic_blur", false))
    val reduceDynamicBlur: StateFlow<Boolean> = _reduceDynamicBlur.asStateFlow()
    fun setReduceDynamicBlur(value: Boolean) {
        _reduceDynamicBlur.value = value
        settings.putBoolean("reduce_dynamic_blur", value)
    }

    private val _reduceAnimation = MutableStateFlow(settings.getBoolean("reduce_animation", false))
    val reduceAnimation: StateFlow<Boolean> = _reduceAnimation.asStateFlow()
    fun setReduceAnimation(value: Boolean) {
        _reduceAnimation.value = value
        settings.putBoolean("reduce_animation", value)
    }

    private val _fullBleedArtwork = MutableStateFlow(settings.getBoolean("full_bleed_artwork", true))
    val fullBleedArtwork: StateFlow<Boolean> = _fullBleedArtwork.asStateFlow()
    fun setFullBleedArtwork(value: Boolean) {
        _fullBleedArtwork.value = value
        settings.putBoolean("full_bleed_artwork", value)
    }

    private val _dolbyAtmos = MutableStateFlow(settings.getBoolean("dolby_atmos", true))
    val dolbyAtmos: StateFlow<Boolean> = _dolbyAtmos.asStateFlow()
    fun setDolbyAtmos(value: Boolean) { _dolbyAtmos.value = value; settings.putBoolean("dolby_atmos", value) }

    private val _lyricsBlur = MutableStateFlow(settings.getBoolean("lyrics_blur", true))
    val lyricsBlur: StateFlow<Boolean> = _lyricsBlur.asStateFlow()
    fun setLyricsBlur(value: Boolean) { _lyricsBlur.value = value; settings.putBoolean("lyrics_blur", value) }
    private val _translationLanguage = MutableStateFlow(settings.getString("translation_language", ""))
    val translationLanguage: StateFlow<String> = _translationLanguage.asStateFlow()
    fun setTranslationLanguage(value: String) { _translationLanguage.value = value; settings.putString("translation_language", value) }

    private val _syncedLyrics = MutableStateFlow(settings.getBoolean("synced_lyrics", true))
    val syncedLyrics: StateFlow<Boolean> = _syncedLyrics.asStateFlow()
    fun setSyncedLyrics(value: Boolean) {
        _syncedLyrics.value = value
        settings.putBoolean("synced_lyrics", value)
    }

    private val _convertVideoToAudio = MutableStateFlow(settings.getBoolean("convert_video_to_audio", true))
    val convertVideoToAudio: StateFlow<Boolean> = _convertVideoToAudio.asStateFlow()
    fun setConvertVideoToAudio(value: Boolean) {
        _convertVideoToAudio.value = value
        settings.putBoolean("convert_video_to_audio", value)
    }

    private val _swipeToPlayNext = MutableStateFlow(settings.getBoolean("swipe_to_play_next", false))
    val swipeToPlayNext: StateFlow<Boolean> = _swipeToPlayNext.asStateFlow()
    fun setSwipeToPlayNext(value: Boolean) {
        _swipeToPlayNext.value = value
        settings.putBoolean("swipe_to_play_next", value)
    }

    private val _dontRepeatSuggestions = MutableStateFlow(settings.getBoolean("dont_repeat_suggestions", false))
    val dontRepeatSuggestions: StateFlow<Boolean> = _dontRepeatSuggestions.asStateFlow()
    fun setDontRepeatSuggestions(value: Boolean) {
        _dontRepeatSuggestions.value = value
        settings.putBoolean("dont_repeat_suggestions", value)
    }

    private val _hideVolumeBar = MutableStateFlow(settings.getBoolean("hide_volume_bar", false))
    val hideVolumeBar: StateFlow<Boolean> = _hideVolumeBar.asStateFlow()
    fun setHideVolumeBar(value: Boolean) {
        _hideVolumeBar.value = value
        settings.putBoolean("hide_volume_bar", value)
    }

    private val _lyricsSources = MutableStateFlow(readLyricsSourcesPref())
    val lyricsSources: StateFlow<String> = _lyricsSources.asStateFlow()
    fun setLyricsSources(value: String) {
        val stored = persistLyricsSources(value)
        _lyricsSources.value = stored
        settings.putString("lyrics_sources", stored)
    }

    private val _lyricsSourceOrder = MutableStateFlow(readLyricsSourceOrderPref())
    val lyricsSourceOrder: StateFlow<String> = _lyricsSourceOrder.asStateFlow()
    fun setLyricsSourceOrder(value: String) {
        val stored = persistLyricsSourceOrder(value)
        _lyricsSourceOrder.value = stored
        settings.putString("lyrics_source_order", stored)
    }

    fun lyricsSourcesSet(): Set<LyricsSource> = parseLyricsSources(_lyricsSources.value)

    fun lyricsSourceOrderList(): List<LyricsSource> = parseLyricsSourceOrder(_lyricsSourceOrder.value)

    /** JSON array of sources in current order, for the Swift settings UI. */
    fun lyricsSourceCatalogJson(): String {
        val enabled = lyricsSourcesSet()
        return lyricsSourceOrderList().joinToString(",", prefix = "[", postfix = "]") { src ->
            """{"name":"${src.name}","label":${jsonString(src.label)},"detail":${jsonString(src.detail)},"wordSynced":${src.wordSynced},"enabled":${src in enabled}}"""
        }
    }

    fun resetLyricsSourceSettings() {
        setLyricsSources(defaultLyricsSourcesJoined())
        setLyricsSourceOrder(defaultLyricsSourcesJoined())
        setPrioritizeSyllableSync(false)
    }

    /** The "Unlimited" cache setting: a ceiling no disk will ever reach. */
    const val UNLIMITED_CACHE_LIMIT_BYTES = Long.MAX_VALUE

    private val _audioCacheLimitBytes = MutableStateFlow(
        settings.getLong("audio_cache_limit_bytes", DEFAULT_CACHE_LIMIT_BYTES)
            .coerceCacheLimit(),
    )
    val audioCacheLimitBytes: StateFlow<Long> = _audioCacheLimitBytes.asStateFlow()
    fun setAudioCacheLimitBytes(value: Long) {
        _audioCacheLimitBytes.value = value.coerceCacheLimit()
        settings.putLong("audio_cache_limit_bytes", _audioCacheLimitBytes.value)
    }

    /**
     * A cache limit inside the allowed range — or the unlimited sentinel.
     *
     * Unlimited has to survive the clamp, which is why it is checked first:
     * coercing `Long.MAX_VALUE` back to the 10 GB ceiling would silently turn
     * "Unlimited" into "10 GB".
     */
    private fun Long.coerceCacheLimit(): Long =
        if (this >= UNLIMITED_CACHE_LIMIT_BYTES) UNLIMITED_CACHE_LIMIT_BYTES
        else coerceIn(DEFAULT_CACHE_LIMIT_BYTES, MAX_CACHE_LIMIT_BYTES)

    // ---- Local library -----------------------------------------------------
    private val _localLibraryPath = MutableStateFlow(settings.getString("local_library_path", ""))
    val localLibraryPath: StateFlow<String> = _localLibraryPath.asStateFlow()
    fun setLocalLibraryPath(value: String) {
        _localLibraryPath.value = value
        settings.putString("local_library_path", value)
    }

    /**
     * How a scanned local library is ordered.
     *
     * Defaults to [LocalMusicSort.TITLE_ASC] because a scan arrives in whatever
     * order the file system enumerated it, and that order is not something anyone
     * chose. Persisted app-wide rather than per screen: one choice, kept until
     * another is made.
     */
    private val _localLibrarySort = MutableStateFlow(
        parseLocalSort(settings.getString("local_library_sort", "")),
    )
    val localLibrarySort: StateFlow<LocalMusicSort> = _localLibrarySort.asStateFlow()

    fun setLocalLibrarySort(value: LocalMusicSort) {
        _localLibrarySort.value = value
        settings.putString("local_library_sort", value.name)
    }

    /** List or grid. Defaults to [LocalViewType.LIST]. */
    private val _localLibraryViewType = MutableStateFlow(
        parseLocalViewType(settings.getString("local_library_view_type", "")),
    )
    val localLibraryViewType: StateFlow<LocalViewType> = _localLibraryViewType.asStateFlow()

    fun setLocalLibraryViewType(value: LocalViewType) {
        _localLibraryViewType.value = value
        settings.putString("local_library_view_type", value.name)
    }

    // An unreadable stored value falls back rather than throwing: these are
    // preferences, and a preference that cannot be parsed is a preference that
    // was never worth failing a launch over.
    private fun parseLocalSort(name: String): LocalMusicSort =
        LocalMusicSort.entries.firstOrNull { it.name == name } ?: LocalMusicSort.TITLE_ASC

    private fun parseLocalViewType(name: String): LocalViewType =
        LocalViewType.entries.firstOrNull { it.name == name } ?: LocalViewType.LIST

    // ---- PaxSenix ----------------------------------------------------------

    /**
     * The proxy key for the authenticated PaxSeniX routes.
     *
     * A bearer credential, so it goes to the secret tier — the same treatment as
     * the scrobbling tokens. Readable from the settings *list* as well, so a value
     * written before the split still works.
     */
    private val _paxSenixApiKey = IntegrationCredential("paxsenix_api_key")
    val paxSenixApiKey: StateFlow<String> get() = _paxSenixApiKey.state
    fun setPaxSenixApiKey(value: String): Boolean = _paxSenixApiKey.save(normalizePaxSenixApiKey(value))

    // ---- Sources -----------------------------------------------------------
    private val _moduleIndexUrl = MutableStateFlow(settings.getString("module_index_url", ""))
    val moduleIndexUrl: StateFlow<String> = _moduleIndexUrl.asStateFlow()
    fun setModuleIndexUrl(value: String) {
        _moduleIndexUrl.value = value.trim()
        settings.putString("module_index_url", _moduleIndexUrl.value)
    }

    private val customSource = CustomSourceSetting(
        key = KEY_CUSTOM_SOURCE,
        readLegacy = { settings.getString(it, "") },
        removeLegacy = { settings.putString(it, "") },
    )
    val customSourceUrl: StateFlow<String> get() = customSource.url
    fun setCustomSourceUrl(value: String): Boolean = customSource.save(value)

    private val _eqGains = MutableStateFlow(settings.getString("eq_gains", "0,0,0,0,0,0,0,0,0,0"))
    val eqGains: StateFlow<String> = _eqGains.asStateFlow()
    fun setEqGains(value: String) {
        _eqGains.value = value
        settings.putString("eq_gains", value)
    }

    // ---- Scrobbling --------------------------------------------------------
    private val _lastFmApiKey = IntegrationCredential("lastfm_api_key")
    val lastFmApiKey: StateFlow<String> get() = _lastFmApiKey.state
    fun setLastFmApiKey(value: String): Boolean =
        LastFM.authorization.edit { _lastFmApiKey.save(value) }

    private val _lastFmSecret = IntegrationCredential("lastfm_secret")
    val lastFmSecret: StateFlow<String> get() = _lastFmSecret.state
    fun setLastFmSecret(value: String): Boolean =
        LastFM.authorization.edit { _lastFmSecret.save(value) }

    private val _lastFmSession = IntegrationCredential("lastfm_session")
    val lastFmSession: StateFlow<String> get() = _lastFmSession.state
    fun setLastFmSession(value: String): Boolean =
        LastFM.authorization.edit {
            _lastFmSession.save(value) { if (value.isBlank()) setLastFmUsername("") }
        }

    internal fun finishLastFmAuthorization(requestId: String, username: String, session: String): Boolean =
        LastFM.authorization.finish(requestId) {
            _lastFmEnabled.value && _lastFmSession.save(session) { setLastFmUsername(username) }
        }

    private val _lastFmUsername = MutableStateFlow(settings.getString("lastfm_username", ""))
    val lastFmUsername: StateFlow<String> = _lastFmUsername.asStateFlow()
    fun setLastFmUsername(value: String) {
        _lastFmUsername.value = value.trim()
        settings.putString("lastfm_username", _lastFmUsername.value)
    }

    private val _lastFmEnabled = MutableStateFlow(settings.getBoolean("lastfm_enabled", false))
    val lastFmEnabled: StateFlow<Boolean> = _lastFmEnabled.asStateFlow()
    fun setLastFmEnabled(value: Boolean) {
        _lastFmEnabled.value = value
        if (!value) LastFM.authorization.cancel()
        settings.putBoolean("lastfm_enabled", value)
    }

    private val _lastFmScrobble = MutableStateFlow(settings.getBoolean("lastfm_scrobble", true))
    val lastFmScrobble: StateFlow<Boolean> = _lastFmScrobble.asStateFlow()
    fun setLastFmScrobble(value: Boolean) {
        _lastFmScrobble.value = value
        settings.putBoolean("lastfm_scrobble", value)
    }

    private val _lastFmNowPlaying = MutableStateFlow(settings.getBoolean("lastfm_nowplaying", true))
    val lastFmNowPlaying: StateFlow<Boolean> = _lastFmNowPlaying.asStateFlow()
    fun setLastFmNowPlaying(value: Boolean) {
        _lastFmNowPlaying.value = value
        settings.putBoolean("lastfm_nowplaying", value)
    }

    private val _listenBrainzToken = IntegrationCredential("listenbrainz_token")
    val listenBrainzToken: StateFlow<String> get() = _listenBrainzToken.state
    fun setListenBrainzToken(value: String): Boolean = _listenBrainzToken.save(value)

    private val _listenBrainzEnabled = MutableStateFlow(settings.getBoolean("listenbrainz_enabled", false))
    val listenBrainzEnabled: StateFlow<Boolean> = _listenBrainzEnabled.asStateFlow()
    fun setListenBrainzEnabled(value: Boolean) {
        _listenBrainzEnabled.value = value
        settings.putBoolean("listenbrainz_enabled", value)
    }

    // Display-only fields for legacy card formatting. No Discord credentials,
    // identity or connection setting are loaded or accepted from backups.
    private val _discordStatus = MutableStateFlow(settings.getString("discord_status", "online"))
    val discordStatus: StateFlow<String> = _discordStatus.asStateFlow()
    fun setDiscordStatus(value: String) {
        _discordStatus.value = value
        settings.putString("discord_status", value)
    }

    private val _discordActivityType = MutableStateFlow(settings.getString("discord_activity_type", "listening"))
    val discordActivityType: StateFlow<String> = _discordActivityType.asStateFlow()
    fun setDiscordActivityType(value: String) {
        _discordActivityType.value = value
        settings.putString("discord_activity_type", value)
    }

    private val _discordActivityName = MutableStateFlow(settings.getString("discord_activity_name", ""))
    val discordActivityName: StateFlow<String> = _discordActivityName.asStateFlow()
    fun setDiscordActivityName(value: String) {
        _discordActivityName.value = value
        settings.putString("discord_activity_name", value)
    }

    private val _discordSwapTitle = MutableStateFlow(settings.getBoolean("discord_swap_title", false))
    val discordSwapTitle: StateFlow<Boolean> = _discordSwapTitle.asStateFlow()
    fun setDiscordSwapTitle(value: Boolean) {
        _discordSwapTitle.value = value
        settings.putBoolean("discord_swap_title", value)
    }

    private val _discordUseDetails = MutableStateFlow(settings.getBoolean("discord_use_details", false))
    val discordUseDetails: StateFlow<Boolean> = _discordUseDetails.asStateFlow()
    fun setDiscordUseDetails(value: Boolean) {
        _discordUseDetails.value = value
        settings.putBoolean("discord_use_details", value)
    }

    private val _discordAdvancedMode = MutableStateFlow(settings.getBoolean("discord_advanced_mode", false))
    val discordAdvancedMode: StateFlow<Boolean> = _discordAdvancedMode.asStateFlow()
    fun setDiscordAdvancedMode(value: Boolean) {
        _discordAdvancedMode.value = value
        settings.putBoolean("discord_advanced_mode", value)
    }

    private val _discordButton1Text = MutableStateFlow(settings.getString("discord_button_1_text", ""))
    val discordButton1Text: StateFlow<String> = _discordButton1Text.asStateFlow()
    fun setDiscordButton1Text(value: String) {
        _discordButton1Text.value = value
        settings.putString("discord_button_1_text", value)
    }

    private val _discordButton1Visible = MutableStateFlow(settings.getBoolean("discord_button_1_visible", true))
    val discordButton1Visible: StateFlow<Boolean> = _discordButton1Visible.asStateFlow()
    fun setDiscordButton1Visible(value: Boolean) {
        _discordButton1Visible.value = value
        settings.putBoolean("discord_button_1_visible", value)
    }

    private val _discordButton2Text = MutableStateFlow(settings.getString("discord_button_2_text", ""))
    val discordButton2Text: StateFlow<String> = _discordButton2Text.asStateFlow()
    fun setDiscordButton2Text(value: String) {
        _discordButton2Text.value = value
        settings.putString("discord_button_2_text", value)
    }

    private val _discordButton2Visible = MutableStateFlow(settings.getBoolean("discord_button_2_visible", true))
    val discordButton2Visible: StateFlow<Boolean> = _discordButton2Visible.asStateFlow()
    fun setDiscordButton2Visible(value: Boolean) {
        _discordButton2Visible.value = value
        settings.putBoolean("discord_button_2_visible", value)
    }

    private val _scrobbleMinDuration = MutableStateFlow(settings.getInt("scrobble_min_duration", 30))
    val scrobbleMinDuration: StateFlow<Int> = _scrobbleMinDuration.asStateFlow()
    fun setScrobbleMinDuration(value: Int) {
        _scrobbleMinDuration.value = value.coerceIn(10, 120)
        settings.putInt("scrobble_min_duration", _scrobbleMinDuration.value)
    }

    private fun Float.scrobbleFraction() = takeIf { it.isFinite() }?.coerceIn(0.25f, 0.9f) ?: 0.5f
    private val _scrobbleDelayPercent = MutableStateFlow(settings.getFloat("scrobble_delay_percent", 0.5f).scrobbleFraction())
    val scrobbleDelayPercent: StateFlow<Float> = _scrobbleDelayPercent.asStateFlow()
    fun setScrobbleDelayPercent(value: Float) {
        _scrobbleDelayPercent.value = value.scrobbleFraction()
        settings.putFloat("scrobble_delay_percent", _scrobbleDelayPercent.value)
    }

    private val _scrobbleDelaySeconds = MutableStateFlow(settings.getInt("scrobble_delay_seconds", 180))
    val scrobbleDelaySeconds: StateFlow<Int> = _scrobbleDelaySeconds.asStateFlow()
    fun setScrobbleDelaySeconds(value: Int) {
        _scrobbleDelaySeconds.value = value.coerceIn(30, 480)
        settings.putInt("scrobble_delay_seconds", _scrobbleDelaySeconds.value)
    }

    private fun normalizedPins(value: String): String = value.splitToSequence(',')
        .map { it.trim() }.filter { it.isNotEmpty() }.distinct()
        .take(MAX_PINNED_PLAYLISTS).joinToString(",")

    private val _pinnedPlaylists = MutableStateFlow(settings.getString("pinned_playlists", "").let { raw ->
        normalizedPins(raw).also { if (it != raw) settings.putString("pinned_playlists", it) }
    })
    val pinnedPlaylists: StateFlow<String> = _pinnedPlaylists.asStateFlow()
    fun setPinnedPlaylists(value: String) {
        _pinnedPlaylists.value = normalizedPins(value)
        settings.putString("pinned_playlists", _pinnedPlaylists.value)
    }

    /**
     * Pins or unpins [browseId], returning whether it is pinned afterwards.
     * Pinning past [MAX_PINNED_PLAYLISTS] is refused rather than evicting.
     */
    fun togglePinnedPlaylist(browseId: String): Boolean {
        if (browseId.isBlank() || ',' in browseId || browseId != browseId.trim()) return false
        val ids = _pinnedPlaylists.value.split(',').map { it.trim() }.filter { it.isNotEmpty() }
        val updated = when {
            browseId in ids -> ids - browseId
            ids.size >= MAX_PINNED_PLAYLISTS -> return false
            else -> ids + browseId
        }
        setPinnedPlaylists(updated.joinToString(","))
        return browseId in updated
    }

    private val _spotifySpdc = IntegrationCredential("spotify_spdc_token")
    val spotifySpdc: StateFlow<String> get() = _spotifySpdc.state
    fun setSpotifySpdc(value: String): Boolean = _spotifySpdc.save(value) { changed ->
        if (changed) com.music.bitchord.data.canvas.SpotifyToken.clearSession()
    }

    private val _jiosaavnEnabled = MutableStateFlow(settings.getBoolean("jiosaavn_enabled", true))
    val jiosaavnEnabled: StateFlow<Boolean> = _jiosaavnEnabled.asStateFlow()
    fun setJiosaavnEnabled(value: Boolean) {
        _jiosaavnEnabled.value = value
        settings.putBoolean("jiosaavn_enabled", value)
    }

    private val _stopWhenBackgrounded = MutableStateFlow(settings.getBoolean("stop_when_backgrounded", false))
    val stopWhenBackgrounded: StateFlow<Boolean> = _stopWhenBackgrounded.asStateFlow()
    fun setStopWhenBackgrounded(value: Boolean) {
        _stopWhenBackgrounded.value = value
        settings.putBoolean("stop_when_backgrounded", value)
    }

    private val _prioritizeSyllableSync = MutableStateFlow(settings.getBoolean("prioritize_syllable_sync", true))
    val prioritizeSyllableSync: StateFlow<Boolean> = _prioritizeSyllableSync.asStateFlow()
    fun setPrioritizeSyllableSync(value: Boolean) {
        _prioritizeSyllableSync.value = value
        settings.putBoolean("prioritize_syllable_sync", value)
    }

    private val _replayGenres = MutableStateFlow(settings.getBoolean("replay_genres", true))
    val replayGenres: StateFlow<Boolean> = _replayGenres.asStateFlow()
    fun setReplayGenres(value: Boolean) {
        _replayGenres.value = value
        settings.putBoolean("replay_genres", value)
    }

    // ---- Audio output & performance (upstream parity) -----------------------
    //
    // The hardware-facing half of these (PCM word length, USB route, loudness
    // stage) is owned by the platform engine, not here: this tier holds the
    // choice, the engine applies what it can, and the Audio Pipeline readout
    // names what is actually in effect. Persisting the key with upstream's name
    // is what keeps a settings dump readable across ports.

    /**
     * Requested PCM word length at the output boundary: PCM_16 or FLOAT_32,
     * upstream's two rungs (Media3's sink has no packed-24 path, and neither
     * does this port's engine). A stored PCM_24 predates the rung's removal
     * and migrates to the lossless path; anything else unknown falls back to
     * PCM_16.
     */
    private val _outputPcmMode = MutableStateFlow(
        when (settings.getString("output_pcm_mode", "PCM_16")) {
            "FLOAT_32", "PCM_24" -> "FLOAT_32"
            else -> "PCM_16"
        },
    )
    val outputPcmMode: StateFlow<String> = _outputPcmMode.asStateFlow()
    fun setOutputPcmMode(value: String) {
        val mode = if (value == "FLOAT_32" || value == "PCM_24") "FLOAT_32" else "PCM_16"
        _outputPcmMode.value = mode
        settings.putString("output_pcm_mode", mode)
    }

    /** Prefer an attached USB audio output over the system's normal route. */
    private val _preferUsbDac = MutableStateFlow(settings.getBoolean("prefer_usb_dac", false))
    val preferUsbDac: StateFlow<Boolean> = _preferUsbDac.asStateFlow()
    fun setPreferUsbDac(value: Boolean) {
        _preferUsbDac.value = value
        settings.putBoolean("prefer_usb_dac", value)
    }

    /**
     * Attenuate tracks whose source reports a loudness above target. The Apple
     * mixer avoids positive gain because stream metadata does not include a
     * true-peak ceiling; boosting a full-scale master can clip.
     */
    private val _soundMode = MutableStateFlow(SoundMode.entries.firstOrNull { it.name == settings.getString("sound_mode", "TRANSPARENT") } ?: SoundMode.TRANSPARENT)
    val soundMode: StateFlow<SoundMode> = _soundMode.asStateFlow()
    fun setSoundMode(value: SoundMode) { _soundMode.value=value;settings.putString("sound_mode",value.name) }
    private val _clarityTuning = MutableStateFlow(ClarityTuning(
        preset=ClarityPreset.entries.firstOrNull { it.name == settings.getString("clarity_preset", "REFERENCE") } ?: ClarityPreset.REFERENCE,
        wet=settings.getFloat("clarity_wet",1f).takeIf { it.isFinite() }?.coerceIn(0f,1f) ?: 1f,
        trimsDb=settings.getString("clarity_trims", "").split(",").mapNotNull { it.toFloatOrNull()?.takeIf { v -> v.isFinite() }?.coerceIn(-12f,12f) }.takeIf { it.size==8 } ?: List(8) { 0f }
    ))
    val clarityTuning: StateFlow<ClarityTuning> = _clarityTuning.asStateFlow()
    fun setClarityTuning(value: ClarityTuning) {
        val clean=value.copy(wet=value.wet.takeIf { it.isFinite() }?.coerceIn(0f,1f) ?: 1f,trimsDb=List(8) { i -> value.trimsDb.getOrNull(i)?.takeIf { it.isFinite() }?.coerceIn(-12f,12f) ?: 0f })
        _clarityTuning.value=clean;settings.putString("clarity_preset",clean.preset.name);settings.putFloat("clarity_wet",clean.wet);settings.putString("clarity_trims",clean.trimsDb.joinToString(","))
    }
    // Preserve explicit Off; otherwise retain the upstream and legacy Track default.
    private val _loudnessMode = MutableStateFlow(LoudnessMode.entries.firstOrNull { it.name == settings.getString("loudness_mode", if(settings.getBoolean("loudness_normalization",true)) "TRACK" else "OFF") } ?: LoudnessMode.OFF)
    val loudnessMode: StateFlow<LoudnessMode> = _loudnessMode.asStateFlow()
    fun setLoudnessMode(value: LoudnessMode) { _loudnessMode.value=value;settings.putString("loudness_mode",value.name);setLoudnessNormalization(value!=LoudnessMode.OFF) }

    private val _loudnessNormalization = MutableStateFlow(_loudnessMode.value != LoudnessMode.OFF)
    val loudnessNormalization: StateFlow<Boolean> = _loudnessNormalization.asStateFlow()
    fun setLoudnessNormalization(value: Boolean) {
        _loudnessNormalization.value = value
        _loudnessMode.value=if(!value) LoudnessMode.OFF else if(_loudnessMode.value==LoudnessMode.OFF) LoudnessMode.TRACK else _loudnessMode.value
        settings.putString("loudness_mode",_loudnessMode.value.name)
        settings.putBoolean("loudness_normalization", value)
    }

    /** Allow normalization to be skipped on a phone's built-in speaker. */
    private val _loudnessOffOnSpeaker = MutableStateFlow(settings.getBoolean("loudness_off_on_speaker", true))
    val loudnessOffOnSpeaker: StateFlow<Boolean> = _loudnessOffOnSpeaker.asStateFlow()
    fun setLoudnessOffOnSpeaker(value: Boolean) {
        _loudnessOffOnSpeaker.value = value
        settings.putBoolean("loudness_off_on_speaker", value)
    }

    /** Duration tolerance for preferring a same-recording source match. */
    private val _upgradeLengthSlackSeconds = MutableStateFlow(
        settings.getInt(KEY_UPGRADE_LENGTH_SLACK_SECONDS, DEFAULT_UPGRADE_LENGTH_SLACK_SECONDS)
            .coerceIn(MIN_UPGRADE_LENGTH_SLACK_SECONDS, MAX_UPGRADE_LENGTH_SLACK_SECONDS),
    )
    val upgradeLengthSlackSeconds: StateFlow<Int> = _upgradeLengthSlackSeconds.asStateFlow()
    fun setUpgradeLengthSlackSeconds(value: Int) {
        val bounded = value.coerceIn(MIN_UPGRADE_LENGTH_SLACK_SECONDS, MAX_UPGRADE_LENGTH_SLACK_SECONDS)
        _upgradeLengthSlackSeconds.value = bounded
        settings.putInt(KEY_UPGRADE_LENGTH_SLACK_SECONDS, bounded)
    }

    /** Whether the expanded player's system status bar is hidden. */
    private val _hideStatusBarInPlayer = MutableStateFlow(settings.getBoolean("hide_status_bar_in_player", false))
    val hideStatusBarInPlayer: StateFlow<Boolean> = _hideStatusBarInPlayer.asStateFlow()
    fun setHideStatusBarInPlayer(value: Boolean) {
        _hideStatusBarInPlayer.value = value
        settings.putBoolean("hide_status_bar_in_player", value)
    }

    /** Include tracks before the current cursor in the player queue. */
    private val _showQueueHistory = MutableStateFlow(settings.getBoolean("show_queue_history", false))
    val showQueueHistory: StateFlow<Boolean> = _showQueueHistory.asStateFlow()
    fun setShowQueueHistory(value: Boolean) {
        _showQueueHistory.value = value
        settings.putBoolean("show_queue_history", value)
    }

    /** Pause playback when the Mac's main window is closed. */
    private val _stopMusicOnClose = MutableStateFlow(settings.getBoolean("stop_music_on_close", false))
    val stopMusicOnClose: StateFlow<Boolean> = _stopMusicOnClose.asStateFlow()
    fun setStopMusicOnClose(value: Boolean) {
        _stopMusicOnClose.value = value
        settings.putBoolean("stop_music_on_close", value)
    }

    /** Show artist signatures sourced from Wikimedia on artist pages. */
    private val _artistSignaturesEnabled = MutableStateFlow(settings.getBoolean("artist_signatures_enabled", true))
    val artistSignaturesEnabled: StateFlow<Boolean> = _artistSignaturesEnabled.asStateFlow()
    fun setArtistSignaturesEnabled(value: Boolean) {
        _artistSignaturesEnabled.value = value
        settings.putBoolean("artist_signatures_enabled", value)
    }

    /** Public Wikimedia-compatible endpoints can carry API options, but never
     * credentials. This preference is also copied into plain JSON backups. */
    fun validArtistSignatureEndpoint(value: String): Boolean {
        val url = value.trim()
        if (url.isEmpty()) return true
        if (!WebDavConfig.isResourceUrl(url)) return false
        return runCatching {
            Url(url).parameters.names().none { name ->
                val key = name.lowercase().filter { it.isLetterOrDigit() }
                key in setOf("key", "auth", "authorization", "password", "passwd", "session", "sessionid", "sig") ||
                    key.endsWith("token") || key.endsWith("apikey") || key.endsWith("secret") ||
                    key.endsWith("signature") || key.endsWith("credential")
            }
        }.getOrDefault(false)
    }

    private fun readArtistEndpoint(): String {
        val stored = settings.getString(KEY_ARTIST_ENDPOINT, "").trim()
        if (validArtistSignatureEndpoint(stored)) return stored
        // Clearing the override would otherwise redirect lookups to Commons.
        setArtistSignaturesEnabled(false)
        settings.putString(KEY_ARTIST_ENDPOINT, "")
        return ""
    }
    private val _artistSignaturesWikimediaUrl = MutableStateFlow(readArtistEndpoint())
    val artistSignaturesWikimediaUrl: StateFlow<String> = _artistSignaturesWikimediaUrl.asStateFlow()
    fun setArtistSignaturesWikimediaUrl(value: String) {
        val clean = value.trim()
        if (!validArtistSignatureEndpoint(clean)) return
        _artistSignaturesWikimediaUrl.value = clean
        settings.putString(KEY_ARTIST_ENDPOINT, clean)
    }

    const val DEFAULT_UPGRADE_LENGTH_SLACK_SECONDS = 3
    const val MIN_UPGRADE_LENGTH_SLACK_SECONDS = 0
    const val MAX_UPGRADE_LENGTH_SLACK_SECONDS = 10

    /** CPU budget for Automix's background analysis, not its audible mix. */
    private val _automixPerformanceMode = MutableStateFlow(
        settings.getString("automix_performance", "BALANCED").takeIf {
            it == "EFFICIENT" || it == "BALANCED" || it == "PERFORMANCE"
        } ?: "BALANCED",
    )
    val automixPerformanceMode: StateFlow<String> = _automixPerformanceMode.asStateFlow()
    fun setAutomixPerformanceMode(value: String) {
        val mode = if (value == "EFFICIENT" || value == "PERFORMANCE") value else "BALANCED"
        _automixPerformanceMode.value = mode
        settings.putString("automix_performance", mode)
    }

    /** Inference threads for [automixPerformanceMode]: 1, 2 or 4. */
    fun automixInferenceThreads(): Int = when (_automixPerformanceMode.value) {
        "EFFICIENT" -> 1
        "PERFORMANCE" -> 4
        else -> 2
    }

    /** Requests a sustained high-refresh UI. Off keeps the system's own policy. */
    private val _highPerformanceMode = MutableStateFlow(settings.getBoolean("high_performance_mode", false))
    val highPerformanceMode: StateFlow<Boolean> = _highPerformanceMode.asStateFlow()
    fun setHighPerformanceMode(value: Boolean) {
        _highPerformanceMode.value = value
        settings.putBoolean("high_performance_mode", value)
    }

    /** Preferred UI refresh rate in Hz while [highPerformanceMode] is on. */
    private val _performanceRefreshRate = MutableStateFlow(
        settings.getInt("performance_refresh_rate", 60).coerceIn(30, 240),
    )
    val performanceRefreshRate: StateFlow<Int> = _performanceRefreshRate.asStateFlow()
    fun setPerformanceRefreshRate(value: Int) {
        _performanceRefreshRate.value = value.coerceIn(30, 240)
        settings.putInt("performance_refresh_rate", _performanceRefreshRate.value)
    }

    /**
     * Keep downloads in Music/BitChord where other music apps can see them.
     * Off keeps downloads in this app's private storage.
     */
    private val _exportDownloads = MutableStateFlow(settings.getBoolean("export_downloads", false))
    val exportDownloads: StateFlow<Boolean> = _exportDownloads.asStateFlow()
    fun setExportDownloads(value: Boolean) {
        _exportDownloads.value = value
        settings.putBoolean("export_downloads", value)
    }

    /** Hides the "Playing from" / "Played by" caption on the main player. */
    private val _hideSongStatus = MutableStateFlow(settings.getBoolean("hide_song_status", false))
    val hideSongStatus: StateFlow<Boolean> = _hideSongStatus.asStateFlow()
    fun setHideSongStatus(value: Boolean) {
        _hideSongStatus.value = value
        settings.putBoolean("hide_song_status", value)
    }

    /**
     * Prefer the catalogue audio release when the selected result is a music
     * video. The video itself still plays first so its metadata appears
     * immediately while the catalogue match is resolved.
     */
    private val _preferMusicOnly = MutableStateFlow(settings.getBoolean("prefer_music_only", false))
    val preferMusicOnly: StateFlow<Boolean> = _preferMusicOnly.asStateFlow()
    fun setPreferMusicOnly(value: Boolean) {
        _preferMusicOnly.value = value
        settings.putBoolean("prefer_music_only", value)
    }

    /** Aligns the matching playback moment when switching between versions. */
    private val _smartVersionAlignment = MutableStateFlow(settings.getBoolean("smart_version_alignment", true))
    val smartVersionAlignment: StateFlow<Boolean> = _smartVersionAlignment.asStateFlow()
    fun setSmartVersionAlignment(value: Boolean) {
        _smartVersionAlignment.value = value
        settings.putBoolean("smart_version_alignment", value)
    }

    /** Hides short clips, recorder output and non-music formats from Local Music. */
    private val _filterNonMusicAudio = MutableStateFlow(settings.getBoolean("filter_non_music_audio", true))
    val filterNonMusicAudio: StateFlow<Boolean> = _filterNonMusicAudio.asStateFlow()
    fun setFilterNonMusicAudio(value: Boolean) {
        _filterNonMusicAudio.value = value
        settings.putBoolean("filter_non_music_audio", value)
    }

    /** Puts the legacy single-wash backdrop back on the player. */
    private val _legacyMeshGradient = MutableStateFlow(settings.getBoolean("legacy_mesh_gradient", false))
    val legacyMeshGradient: StateFlow<Boolean> = _legacyMeshGradient.asStateFlow()
    fun setLegacyMeshGradient(value: Boolean) {
        _legacyMeshGradient.value = value
        settings.putBoolean("legacy_mesh_gradient", value)
    }

    /**
     * Which artist a scrobble credits: the full track credit ("track") or the
     * lead name alone ("album"). Mirrors upstream's per-service
     * `primaryArtistOnly` flags as one choice, since both services receive the
     * same payload from the same call site.
     */
    private val _scrobblePrimaryArtist = MutableStateFlow(
        settings.getString("scrobble_primary_artist", "track").takeIf {
            it == "album"
        } ?: "track",
    )
    val scrobblePrimaryArtist: StateFlow<String> = _scrobblePrimaryArtist.asStateFlow()
    fun setScrobblePrimaryArtist(value: String) {
        val mode = if (value == "album") "album" else "track"
        _scrobblePrimaryArtist.value = mode
        settings.putString("scrobble_primary_artist", mode)
    }

    /** The lead name of a multi-artist credit — upstream `PrimaryArtist`. */
    fun primaryArtist(credit: String): String =
        credit.split(Regex("""\s*,\s*|\s+&\s+|\s+＆\s+"""), limit = 2).first().trim().ifBlank { credit }

    /**
     * The account this device is signed in as, as far as Listen Together cares.
     *
     * Cached here rather than read from the network on demand because the signed-in
     * name is wanted the moment somebody taps Join, and a party is a LAN-scale thing
     * where a round trip to work out what to call somebody is a visible stall. It is
     * also the only account detail the feature has any use for.
     *
     * A cache rather than a source of truth: null means "not known", which includes
     * signed out. The identity it feeds falls back to a local name when it is null, so
     * nothing here is load-bearing.
     */
    private val _partyAccount = MutableStateFlow<PartyAccount?>(null)
    val partyAccount: StateFlow<PartyAccount?> = _partyAccount.asStateFlow()
    fun setPartyAccount(value: PartyAccount?) {
        _partyAccount.value = value
    }

    /**
     * The party server this device talks to, empty when the listener has not named
     * one.
     *
     * Empty is the shipped default and the build's own default is empty too, on
     * purpose: a party server is a deployment somebody has to run, so the app asks
     * the listener for theirs rather than coupling every install to one address's
     * uptime.
     */
    private val _listenTogetherServer = MutableStateFlow(settings.getString(KEY_LISTEN_SERVER, ""))
    val listenTogetherServer: StateFlow<String> = _listenTogetherServer.asStateFlow()
    fun setListenTogetherServer(value: String) {
        val trimmed = value.trim()
        _listenTogetherServer.value = trimmed
        settings.putString(KEY_LISTEN_SERVER, trimmed)
    }

    /**
     * The name this device joins a party under, empty when the listener has not
     * chosen one.
     *
     * Empty is meaningful and not the same as a default: the name actually shown is
     * the signed-in account's, and this is an override of it.
     */
    private val _listenTogetherNickname = MutableStateFlow(settings.getString(KEY_LISTEN_NICKNAME, ""))
    val listenTogetherNickname: StateFlow<String> = _listenTogetherNickname.asStateFlow()
    fun setListenTogetherNickname(value: String) {
        val trimmed = value.trim().take(MAX_NICKNAME_LENGTH)
        _listenTogetherNickname.value = trimmed
        settings.putString(KEY_LISTEN_NICKNAME, trimmed)
    }

    /**
     * The remote library this device reads over WebDAV.
     *
     * The address and the username are configuration and live in plain preferences,
     * as upstream has them; the **password** is a credential and goes through
     * [PlatformSettings.getSecret], which is the Keychain on Apple. That split is
     * upstream's and it is the reason: upstream keeps the password in its encrypted
     * `AuthStore` and mirrors it out into the flow, so it never appears in the
     * preference file at all — and the file is what `exportPrefsJson` reads.
     *
     * [webDavUrl] is stored normalized ([WebDavConfig.normalizeUrl]) rather than as
     * typed, so the address a listing dials is the address the settings screen shows.
     * A trailing slash trimmed at use and not at save is how a share ends up with
     * `//` between two of its own path segments, which some servers treat as a
     * different folder.
     */
    private fun readWebDavUrl(): String {
        val raw = settings.getString(KEY_WEBDAV_URL, "")
        if (raw.isEmpty()) return ""
        if (WebDavConfig.isConfigured(raw)) return WebDavConfig.normalizeUrl(raw)
        // Older builds could store credentials in the URL. Disable that share
        // rather than silently reinterpreting the URL as a different endpoint.
        settings.putString(KEY_WEBDAV_URL, "")
        return ""
    }
    private val webDav = WebDavSettings(
        initialUrl = readWebDavUrl(),
        initialUsername = settings.getString(KEY_WEBDAV_USERNAME, ""),
        readCredential = { settings.readSecret(KEY_WEBDAV_PASSWORD) },
        persistUrl = { settings.putString(KEY_WEBDAV_URL, it) },
        persistUsername = { settings.putString(KEY_WEBDAV_USERNAME, it) },
    )
    val webDavUrl: StateFlow<String> = webDav.url
    val webDavUsername: StateFlow<String> = webDav.username
    val webDavPassword: StateFlow<String> get() {
        webDav.connection // Retry a previously unavailable read.
        return webDav.password
    }
    internal val webDavConnection: WebDavConnection get() = webDav.connection

    fun setWebDavUrl(value: String) {
        saveWebDav(value, webDavConnection.username, null)
    }

    fun setWebDavUsername(value: String) {
        saveWebDav(webDavConnection.url, value, null)
    }

    /** Commit the new destination only once its credential is ready. */
    internal fun saveWebDav(
        url: String,
        username: String,
        password: String?,
        writeCredential: (String?) -> Boolean = { settings.writeSecret(KEY_WEBDAV_PASSWORD, it) },
    ): Boolean = webDav.save(url, username, password, writeCredential)

    /**
     * Whether there is anything to dial.
     *
     * The library reads as empty when this is false rather than refusing to open, so
     * the check belongs here and not in every caller.
     */
    fun isWebDavConfigured(): Boolean = WebDavConfig.isConfigured(webDavUrl.value)

    /** Forgets the share and its credential together, so neither is left half-set. */
    fun clearWebDav(): Boolean = saveWebDav("", "", "")

    /**
     * Keys that must never leave the device in a backup.
     *
     * `listen_together_server` and `listen_together_nickname` are absent, and that is
     * a decision rather than an oversight: the first is a LAN address that means
     * nothing on another machine, and the second is personal. Neither is in the
     * exported key list below for either reason — nor is the per-install id, which
     * would make two machines claim one identity.
     *
     * `webdav_password` is here for the reason every other entry is: it is a
     * credential, and an import must not be able to write one. Upstream does not need
     * the entry for its own password — the password never enters its preference file,
     * so there is nothing to filter — but the entry is the portable statement of the
     * same rule, and it is what stops an import from putting one there.
     */
    private val SECRET_KEYS = setOf(
        "discord_token", "lastfm_session", "lastfm_secret", "lastfm_api_key",
        "listenbrainz_token", "spotify_spdc_token", "paxsenix_api_key",
        KEY_WEBDAV_PASSWORD, KEY_CUSTOM_SOURCE,
    )

    private val backupKeys = setOf(
            "crossfade_seconds", "smart_fade_enabled", "spatial_audio", "autoplay",
            "skip_silence", "trim_edge_silence", "skip_non_music", "playback_speed", "audio_quality_wifi", "audio_quality_cellular",
            "download_quality", "wifi_only_downloads", "show_nerd_stats", "animated_canvas",
            "canvas_over_cellular", "prioritize_spotify_canvas", "theme_mode", "reduce_dynamic_blur", "reduce_animation",
            "full_bleed_artwork", "synced_lyrics", "dolby_atmos", "lyrics_blur", "translation_language", "convert_video_to_audio", "swipe_to_play_next",
            "dont_repeat_suggestions", "hide_volume_bar", "lyrics_sources", "lyrics_source_order",
            KEY_UPGRADE_LENGTH_SLACK_SECONDS, "loudness_off_on_speaker", "hide_status_bar_in_player",
            "show_queue_history", "stop_music_on_close", "artist_signatures_enabled", KEY_ARTIST_ENDPOINT,
            "audio_cache_limit_bytes",
            "eq_gains", "pinned_playlists", "jiosaavn_enabled", "stop_when_backgrounded",
            "prioritize_syllable_sync", "replay_genres", "scrobble_min_duration", "scrobble_delay_percent",
            "sound_mode", "clarity_preset", "clarity_wet", "clarity_trims", "loudness_mode",
            "scrobble_delay_seconds", "output_pcm_mode", "prefer_usb_dac", "loudness_normalization",
            "automix_performance", "high_performance_mode", "performance_refresh_rate",
            "export_downloads", "hide_song_status", "prefer_music_only", "smart_version_alignment",
            "filter_non_music_audio", "legacy_mesh_gradient", "scrobble_primary_artist",
            "discord_status",
            "discord_activity_type", "discord_activity_name", "discord_swap_title",
            "discord_use_details", "discord_advanced_mode", "discord_button_1_text",
            "discord_button_1_visible", "discord_button_2_text", "discord_button_2_visible",
            // The share's address and account, and not its password: moving a
            // configuration to a new machine should not mean re-typing where the
            // library is, and should certainly not mean handing over a credential.
            KEY_WEBDAV_URL, KEY_WEBDAV_USERNAME,
    )

    fun exportPrefsJson(): String {
        val share = webDavConnection
        val parts = backupKeys.map { key ->
            val value = when (key) {
                KEY_WEBDAV_URL -> share.url
                KEY_WEBDAV_USERNAME -> share.username.takeIf { share.url.isNotEmpty() }.orEmpty()
                KEY_ARTIST_ENDPOINT -> artistSignaturesWikimediaUrl.value
                "lyrics_blur", "dolby_atmos" -> settings.getBoolean(key, true).toString()
                "crossfade_seconds" -> settings.getInt(key, crossfadeSeconds.value).toString()
                "scrobble_min_duration" -> settings.getInt(key, scrobbleMinDuration.value).toString()
                "scrobble_delay_seconds" -> settings.getInt(key, scrobbleDelaySeconds.value).toString()
                "performance_refresh_rate" -> settings.getInt(key, performanceRefreshRate.value).toString()
                KEY_UPGRADE_LENGTH_SLACK_SECONDS ->
                    settings.getInt(key, DEFAULT_UPGRADE_LENGTH_SLACK_SECONDS).toString()
                "audio_cache_limit_bytes" -> settings.getLong(key, DEFAULT_CACHE_LIMIT_BYTES).toString()
                "clarity_wet" -> settings.getFloat(key, clarityTuning.value.wet).let { wet ->
                    (wet.takeIf { it.isFinite() }?.coerceIn(0f, 1f) ?: 1f).toString()
                }
                "scrobble_delay_percent" -> scrobbleDelayPercent.value.toString()
                "playback_speed" -> playbackSpeed.value.toString()
                "smart_fade_enabled", "spatial_audio", "autoplay", "skip_silence", "trim_edge_silence", "skip_non_music",
                "wifi_only_downloads", "show_nerd_stats", "animated_canvas", "canvas_over_cellular",
                "prioritize_spotify_canvas",
                "reduce_dynamic_blur", "reduce_animation", "full_bleed_artwork", "synced_lyrics",
                "convert_video_to_audio", "swipe_to_play_next", "dont_repeat_suggestions",
                "hide_volume_bar", "jiosaavn_enabled", "stop_when_backgrounded",
                "prioritize_syllable_sync", "replay_genres", "discord_swap_title",
                "prefer_usb_dac", "loudness_normalization", "high_performance_mode",
                "loudness_off_on_speaker", "hide_status_bar_in_player", "show_queue_history", "stop_music_on_close", "artist_signatures_enabled",
                "export_downloads", "hide_song_status", "prefer_music_only", "smart_version_alignment",
                "filter_non_music_audio", "legacy_mesh_gradient",
                "discord_use_details", "discord_advanced_mode",
                "discord_button_1_visible", "discord_button_2_visible",
                -> when (key) {
                    "smart_fade_enabled", "autoplay", "wifi_only_downloads", "animated_canvas",
                    "full_bleed_artwork", "synced_lyrics", "convert_video_to_audio", "jiosaavn_enabled",
                    "prioritize_syllable_sync", "replay_genres", "smart_version_alignment",
                    "filter_non_music_audio", "discord_button_1_visible", "discord_button_2_visible" ->
                        settings.getBoolean(key, true).toString()
                    "loudness_normalization" -> settings.getBoolean(key, loudnessNormalization.value).toString()
                    "loudness_off_on_speaker" -> settings.getBoolean(key, true).toString()
                    "artist_signatures_enabled" -> settings.getBoolean(key, true).toString()
                    else -> settings.getBoolean(key, false).toString()
                }
                "audio_quality_wifi" -> audioQualityWifi.value.name
                "audio_quality_cellular" -> audioQualityCellular.value.name
                "download_quality" -> downloadQuality.value.name
                "lyrics_sources" -> settings.getString(key, lyricsSources.value)
                "lyrics_source_order" -> settings.getString(key, lyricsSourceOrder.value)
                "theme_mode" -> settings.getString(key, themeMode.value)
                "eq_gains" -> settings.getString(key, eqGains.value)
                "output_pcm_mode" -> settings.getString(key, outputPcmMode.value)
                "sound_mode" -> settings.getString(key, soundMode.value.name)
                "clarity_preset" -> settings.getString(key, clarityTuning.value.preset.name)
                "clarity_trims" -> clarityTuning.value.trimsDb.joinToString(",")
                "loudness_mode" -> settings.getString(key, loudnessMode.value.name)
                "automix_performance" -> settings.getString(key, automixPerformanceMode.value)
                "scrobble_primary_artist" -> settings.getString(key, scrobblePrimaryArtist.value)
                "discord_status" -> settings.getString(key, discordStatus.value)
                "discord_activity_type" -> settings.getString(key, discordActivityType.value)
                else -> settings.getString(key, "")
            }
            "\"$key\":${jsonString(value)}"
        }
        return "{${parts.joinToString(",")}}"
    }

    fun importPrefsJson(raw: String): Boolean =
        restorePrefsJson(raw) { settings.writeSecret(KEY_WEBDAV_PASSWORD, null) }

    // Validate the whole document before the first mutation, including detaching
    // the previous WebDAV password. Older releases exported scalars as strings.
    private fun validBackupValue(key: String, element: JsonPrimitive): Boolean {
        val value = element.content
        return when (key) {
            KEY_WEBDAV_URL -> element.isString && (value.isEmpty() || WebDavConfig.isConfigured(value))
            KEY_WEBDAV_USERNAME -> element.isString && value.none { it.isISOControl() }
            KEY_ARTIST_ENDPOINT -> element.isString && validArtistSignatureEndpoint(value)
            "crossfade_seconds", "scrobble_min_duration", "scrobble_delay_seconds",
            "performance_refresh_rate", KEY_UPGRADE_LENGTH_SLACK_SECONDS -> value.toIntOrNull() != null
            "audio_cache_limit_bytes" -> value.toLongOrNull() != null
            "playback_speed", "scrobble_delay_percent", "clarity_wet" -> value.toFloatOrNull()?.isFinite() == true
            "clarity_trims" -> element.isString && value.split(',', limit = 9).let { trims ->
                trims.size == 8 && trims.all { it.toFloatOrNull()?.isFinite() == true }
            }
            "audio_quality_wifi", "audio_quality_cellular" -> element.isString &&
                (value.isBlank() || AudioQuality.entries.any { it.name.equals(value, ignoreCase = true) })
            "download_quality" -> element.isString &&
                (value.isBlank() || DownloadQuality.entries.any { it.name.equals(value, ignoreCase = true) })
            "theme_mode", "translation_language", "lyrics_sources", "lyrics_source_order",
            "eq_gains", "pinned_playlists", "sound_mode",
            "clarity_preset", "loudness_mode", "output_pcm_mode", "automix_performance",
            "scrobble_primary_artist", "discord_status", "discord_activity_type", "discord_activity_name",
            "discord_button_1_text", "discord_button_2_text" -> element.isString
            else -> value.toBooleanStrictOrNull() != null
        }
    }

    internal fun restorePrefsJson(raw: String, forgetWebDavPassword: () -> Boolean): Boolean {
        // Preferences are a flat record. The much larger listening history
        // belongs to the surrounding document and is decoded separately.
        if (raw.length > 1_048_576) return false
        val obj = try {
            Json.parseToJsonElement(raw) as? JsonObject
        } catch (_: IllegalArgumentException) {
            null
        } ?: return false
        val fields = obj.filter { (key, value) -> key in backupKeys && key !in SECRET_KEYS && value !is JsonNull }
        if (fields.isEmpty() || fields.any { (key, value) ->
                value !is JsonPrimitive || !validBackupValue(key, value)
            }) return false
        // A restore can target a different share even when the backup contains only
        // a username. Detach the old secret before changing any preferences.
        val previous = webDavConnection
        val url = WebDavConfig.normalizeUrl((obj[KEY_WEBDAV_URL] as? JsonPrimitive)?.contentOrNull ?: previous.url)
        val username = ((obj[KEY_WEBDAV_USERNAME] as? JsonPrimitive)?.contentOrNull ?: previous.username).trim()
        if (url != previous.url || username != previous.username) {
            if (!saveWebDav(url, username, null) { forgetWebDavPassword() }) return false
        }
        fields.forEach { (key, element) ->
            val value = (element as? JsonPrimitive)?.content ?: return@forEach
            when (key) {
                "crossfade_seconds" -> setCrossfadeSeconds(value.toIntOrNull() ?: 0)
                "smart_fade_enabled" -> setSmartFadeEnabled(value.toBoolean())
                "spatial_audio" -> setSpatialAudio(value.toBoolean())
                "autoplay" -> setAutoplay(value.toBoolean())
                "skip_silence" -> setSkipSilence(value.toBoolean())
                "trim_edge_silence", "skip_non_music" ->
                    value.toBooleanStrictOrNull()?.let { settings.putBoolean(key, it) }
                "playback_speed" -> setPlaybackSpeed(value.toFloatOrNull() ?: 1f)
                "audio_quality_wifi" -> setAudioQualityWifi(value)
                // Older backups used an empty string for an unset quality.
                "audio_quality_cellular" -> if (value.isNotBlank()) setAudioQualityCellular(value)
                "download_quality" -> setDownloadQuality(value)
                "wifi_only_downloads" -> setWifiOnlyDownloads(value.toBoolean())
                "show_nerd_stats" -> setShowNerdStats(value.toBoolean())
                "animated_canvas" -> setAnimatedCanvas(value.toBoolean())
                "canvas_over_cellular" -> setCanvasOverCellular(value.toBoolean())
                "prioritize_spotify_canvas" -> setPrioritizeSpotifyCanvas(value.toBoolean())
                "theme_mode" -> setThemeMode(value)
                "reduce_dynamic_blur" -> setReduceDynamicBlur(value.toBoolean())
                "reduce_animation" -> setReduceAnimation(value.toBoolean())
                "full_bleed_artwork" -> setFullBleedArtwork(value.toBoolean())
                "synced_lyrics" -> setSyncedLyrics(value.toBoolean())
                "dolby_atmos" -> setDolbyAtmos(value.toBoolean())
                "lyrics_blur" -> setLyricsBlur(value.toBoolean())
                "translation_language" -> setTranslationLanguage(value)
                "convert_video_to_audio" -> setConvertVideoToAudio(value.toBoolean())
                "swipe_to_play_next" -> setSwipeToPlayNext(value.toBoolean())
                "dont_repeat_suggestions" -> setDontRepeatSuggestions(value.toBoolean())
                "hide_volume_bar" -> setHideVolumeBar(value.toBoolean())
                "lyrics_sources" -> setLyricsSources(value)
                "lyrics_source_order" -> setLyricsSourceOrder(value)
                "audio_cache_limit_bytes" -> setAudioCacheLimitBytes(value.toLongOrNull() ?: DEFAULT_CACHE_LIMIT_BYTES)
                "eq_gains" -> setEqGains(value)
                "pinned_playlists" -> setPinnedPlaylists(value)
                "jiosaavn_enabled" -> setJiosaavnEnabled(value.toBoolean())
                "stop_when_backgrounded" -> setStopWhenBackgrounded(value.toBoolean())
                "prioritize_syllable_sync" -> setPrioritizeSyllableSync(value.toBoolean())
                "replay_genres" -> setReplayGenres(value.toBoolean())
                "scrobble_min_duration" -> setScrobbleMinDuration(value.toIntOrNull() ?: 30)
                "scrobble_delay_percent" -> setScrobbleDelayPercent(value.toFloatOrNull() ?: 0.5f)
                "scrobble_delay_seconds" -> setScrobbleDelaySeconds(value.toIntOrNull() ?: 180)
                "output_pcm_mode" -> setOutputPcmMode(value)
                "prefer_usb_dac" -> setPreferUsbDac(value.toBoolean())
                "sound_mode" -> setSoundMode(SoundMode.entries.firstOrNull { it.name==value } ?: SoundMode.TRANSPARENT)
                "loudness_mode" -> setLoudnessMode(LoudnessMode.entries.firstOrNull { it.name==value } ?: LoudnessMode.OFF)
                "clarity_preset" -> setClarityTuning(_clarityTuning.value.copy(preset=ClarityPreset.entries.firstOrNull { it.name==value } ?: ClarityPreset.REFERENCE))
                "clarity_wet" -> setClarityTuning(_clarityTuning.value.copy(wet=value.toFloatOrNull() ?: 1f))
                "clarity_trims" -> setClarityTuning(_clarityTuning.value.copy(trimsDb=value.split(",").map { it.toFloatOrNull() ?: 0f }))
                // The explicit mode supersedes the legacy Boolean, regardless of JSON key order.
                "loudness_normalization" -> if ("loudness_mode" !in fields) setLoudnessNormalization(value.toBoolean())
                "loudness_off_on_speaker" -> setLoudnessOffOnSpeaker(value.toBoolean())
                KEY_UPGRADE_LENGTH_SLACK_SECONDS -> setUpgradeLengthSlackSeconds(value.toIntOrNull() ?: DEFAULT_UPGRADE_LENGTH_SLACK_SECONDS)
                "hide_status_bar_in_player" -> setHideStatusBarInPlayer(value.toBoolean())
                "show_queue_history" -> setShowQueueHistory(value.toBoolean())
                "stop_music_on_close" -> setStopMusicOnClose(value.toBoolean())
                "artist_signatures_enabled" -> setArtistSignaturesEnabled(value.toBoolean())
                KEY_ARTIST_ENDPOINT -> setArtistSignaturesWikimediaUrl(value)
                "automix_performance" -> setAutomixPerformanceMode(value)
                "high_performance_mode" -> setHighPerformanceMode(value.toBoolean())
                "performance_refresh_rate" -> setPerformanceRefreshRate(value.toIntOrNull() ?: 60)
                "export_downloads" -> setExportDownloads(value.toBoolean())
                "hide_song_status" -> setHideSongStatus(value.toBoolean())
                "prefer_music_only" -> setPreferMusicOnly(value.toBoolean())
                "smart_version_alignment" -> setSmartVersionAlignment(value.toBoolean())
                "filter_non_music_audio" -> setFilterNonMusicAudio(value.toBoolean())
                "legacy_mesh_gradient" -> setLegacyMeshGradient(value.toBoolean())
                "scrobble_primary_artist" -> setScrobblePrimaryArtist(value)
                "discord_status" -> setDiscordStatus(value)
                "discord_activity_type" -> setDiscordActivityType(value)
                "discord_activity_name" -> setDiscordActivityName(value)
                "discord_swap_title" -> setDiscordSwapTitle(value.toBoolean())
                "discord_use_details" -> setDiscordUseDetails(value.toBoolean())
                "discord_advanced_mode" -> setDiscordAdvancedMode(value.toBoolean())
                "discord_button_1_text" -> setDiscordButton1Text(value)
                "discord_button_1_visible" -> setDiscordButton1Visible(value.toBoolean())
                "discord_button_2_text" -> setDiscordButton2Text(value)
                "discord_button_2_visible" -> setDiscordButton2Visible(value.toBoolean())
                // `KEY_WEBDAV_PASSWORD` is absent on purpose: [SECRET_KEYS] has already
                // refused the chunk, and a `when` that listed it would be a lie about
                // that. The password on a restored machine has to be typed again.
            }
        }
        return true
    }

    private fun jsonString(s: String): String = JsonPrimitive(s).toString()

    fun effectiveAudioQuality(metered: Boolean): AudioQuality =
        if (metered) audioQualityCellular.value else audioQualityWifi.value

    /**
     * Whether the connection in hand is metered, or null when that is not known.
     *
     * A `StateFlow` rather than a parameter because it changes under the app's
     * feet — someone walks out of Wi-Fi range mid-album — and every source walk
     * has to answer against the connection as it is *now*, not as it was when the
     * queue was built.
     *
     * Null is meaningfully different from `false`: "not known yet" must not be
     * read as unmetered, or a phone that has not finished its first path
     * evaluation would start streaming lossless over cellular. Until it is known,
     * callers fall back to the Wi-Fi setting, which is the conservative reading
     * for the common case of an app that starts on Wi-Fi.
     */
    private val _meteredConnection = MutableStateFlow<Boolean?>(null)
    val meteredConnection: StateFlow<Boolean?> = _meteredConnection.asStateFlow()

    fun setMeteredConnection(value: Boolean?) {
        _meteredConnection.value = value
    }

    /**
     * [effectiveAudioQuality] against the live connection, as an observable.
     *
     * Derived from [meteredConnection] and the two per-network settings, so a
     * settings change or a network change both re-evaluate it without anything
     * having to remember to ask again. "Not known yet" reads as the Wi-Fi
     * setting, which is the conservative reading for an app that starts on
     * Wi-Fi.
     */
    val effectiveAudioQualityFlow: StateFlow<AudioQuality> =
        combine(_meteredConnection, _audioQualityWifi, _audioQualityCellular) { metered, wifi, cellular ->
            if (metered == true) cellular else wifi
        }.stateIn(
            CoroutineScope(SupervisorJob() + Dispatchers.Default),
            SharingStarted.Eagerly,
            effectiveAudioQuality(_meteredConnection.value == true),
        )

    const val DEFAULT_CACHE_LIMIT_BYTES = 512L * 1024 * 1024
    const val MAX_CACHE_LIMIT_BYTES = 10L * 1024 * 1024 * 1024
    const val MAX_PINNED_PLAYLISTS = 5

    private const val OLD_LYRICS_DEFAULT = "BETTER,PLUS,SIMP,LRCLIB"
    private const val UNCONFIGURED_LYRICS_SOURCES = "\u0000unconfigured"

    /** Every source name this build has offered; see [adoptNewLyricsSources]. */
    private const val KEY_LYRICS_KNOWN_SOURCES = "lyrics_known_sources"

    private fun defaultLyricsSourcesJoined(): String =
        LyricsSource.entries.filter { it in defaultEnabledLyricsSources() }.joinToString(",") { it.name }

    private fun readLyricsSourcesPref(): String {
        val stored = settings.getString("lyrics_sources", UNCONFIGURED_LYRICS_SOURCES)
        if (stored == UNCONFIGURED_LYRICS_SOURCES) {
            val defaults = defaultLyricsSourcesJoined()
            settings.putString("lyrics_sources", defaults)
            markLyricsSourcesKnown()
            return defaults
        }
        if (stored == OLD_LYRICS_DEFAULT) {
            // This exact value was the old built-in default, not an explicit
            // choice. New defaults omit the provider-wide third-party block.
            val defaults = defaultLyricsSourcesJoined()
            settings.putString("lyrics_sources", defaults)
            markLyricsSourcesKnown()
            return defaults
        }
        val migrated = persistLyricsSources(stored)
        if (migrated != stored && stored.isNotEmpty()) settings.putString("lyrics_sources", migrated)
        return adoptNewLyricsSources(migrated.ifEmpty { stored })
    }

    /**
     * Switch on sources an upgrade added, and leave switched-off ones off.
     *
     * The stored list is a record of what somebody decided about the sources that
     * existed when they decided it. A source added by a later build was not one
     * they ever had the chance to switch off, so reading the list literally left
     * every new provider dark on every existing install — and with it the ISRC
     * pass, which is run by [LyricsSource.BINI_LYRICS] and improves the match for
     * the sources that *were* enabled. The feature would have shipped and done
     * nothing for anyone who had ever opened these settings.
     *
     * The two cases are told apart by [KEY_LYRICS_KNOWN_SOURCES], the list of
     * names this build has ever offered: a source absent from it is new, and one
     * present in it that the user removed stays removed.
     */
    private fun adoptNewLyricsSources(current: String): String {
        val known = settings.getString(KEY_LYRICS_KNOWN_SOURCES, "")
            .split(",").mapNotNull { LyricsSource.fromName(it) }.toSet()
        val everything = LyricsSource.entries.toSet()
        if (known.containsAll(everything)) return current
        val fresh = (everything - known) - LyricsSource.SIMP_MUSIC
        val enabled = parseLyricsSources(current) + fresh
        val joined = enabled.joinToString(",") { it.name }
        settings.putString("lyrics_sources", joined)
        markLyricsSourcesKnown()
        return joined
    }

    private fun markLyricsSourcesKnown() {
        settings.putString(
            KEY_LYRICS_KNOWN_SOURCES,
            LyricsSource.entries.joinToString(",") { it.name },
        )
    }

    private fun readLyricsSourceOrderPref(): String {
        val stored = settings.getString("lyrics_source_order", defaultLyricsSourcesJoined())
        val migrated = persistLyricsSourceOrder(stored)
        if (migrated != stored) settings.putString("lyrics_source_order", migrated)
        return migrated
    }

    private fun persistLyricsSources(raw: String): String =
        parseLyricsSources(raw).joinToString(",") { it.name }

    private fun persistLyricsSourceOrder(raw: String): String =
        parseLyricsSourceOrder(raw).joinToString(",") { it.name }

    private fun parseLyricsSources(raw: String): Set<LyricsSource> {
        if (raw.isBlank()) return emptySet()
        if (raw == OLD_LYRICS_DEFAULT) return defaultEnabledLyricsSources()
        return raw.splitToSequence(',').mapNotNull { LyricsSource.fromName(it) }.toSet()
    }

    /**
     * Saved order, with anything new appended.
     *
     * No migration needed, and deliberately so: the order is a preference about
     * sources that already exist, so a source added later simply lands at the
     * end. The *enabled set* is the one that needs [adoptNewLyricsSources],
     * because there a missing name means "off" and a new source would never be
     * switched on at all.
     */
    private fun parseLyricsSourceOrder(raw: String): List<LyricsSource> {
        if (raw.isBlank() || raw == OLD_LYRICS_DEFAULT) return LyricsSource.entries
        val saved = raw.splitToSequence(',').mapNotNull { LyricsSource.fromName(it) }.distinct().toList()
        return saved + LyricsSource.entries.filter { it !in saved }
    }
}
