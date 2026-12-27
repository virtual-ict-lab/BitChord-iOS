package com.music.bitchord.data.sources

import com.music.bitchord.data.DebugLog
import com.music.bitchord.data.crypto.Sha256
import com.music.bitchord.data.settings.AppSettings
import com.music.bitchord.data.settings.PlatformSettings
import com.music.bitchord.data.sources.addon.AddonClient
import com.music.bitchord.data.sources.addon.AddonRefresh
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.sync.Mutex
import kotlinx.serialization.Serializable
import kotlinx.serialization.Transient
import kotlinx.serialization.builtins.ListSerializer
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlin.concurrent.Volatile
import kotlin.random.Random

/**
 * Port of upstream `data/sources/SourceRegistry.kt` — the user's sources, always
 * tried in the fixed order [SourceKind] declares: their own addons first, then
 * JioSaavn, then YouTube Music.
 *
 * [SourceKind.YOUTUBE] is seeded on first run and cannot be deleted, only
 * disabled — it needs no configuration, so a "remove" would delete something the
 * user could not then re-create by typing anything in. Addons are entirely
 * optional: with none configured, YouTube is the only active source on a fresh
 * install. JioSaavn is present but off until the user accepts its
 * catalogue-matching risk.
 *
 * ## Where the list is stored
 *
 * Upstream keeps it in `EncryptedSharedPreferences`, and that is not incidental:
 * an addon's `baseUrl` on this protocol can carry the user's token in its path,
 * which makes it a credential rather than a preference. So the *list* lives in
 * ordinary settings and each `baseUrl` is split out into [PlatformSettings]'s
 * secret tier, which is the Keychain on Apple. The list itself names which
 * account holds each secret rather than containing the value.
 */
object SourceRegistry {

    private const val TAG = "BitChord"
    private val json = Json { ignoreUnknownKeys = true; encodeDefaults = true }
    private val secretStorage = SourceRefreshStorage(PlatformSettings::readSecret, PlatformSettings::writeSecret)
    private val edits = Mutex()
    private val listStorage = SourceListStorage(
        readPrimary = { PlatformSettings.getString(KEY_SOURCES, "") },
        writePrimary = { PlatformSettings.putString(KEY_SOURCES, it) },
        readBackup = { PlatformSettings.readSecret("sources-document-backup-v1") },
        writeBackup = { PlatformSettings.writeSecret("sources-document-backup-v1", it) },
        isValid = ::isReadableDocument,
    )

    /** Every configured source, enabled or not. */
    private val _configs = MutableStateFlow<List<SourceConfig>>(emptyList())
    private val configFlow: StateFlow<List<SourceConfig>> = _configs.asStateFlow()
    val configs: StateFlow<List<SourceConfig>>
        get() {
            init()
            restoreUnavailableUrls()
            return configFlow
        }

    /**
     * Built instances, keyed by config id, rebuilt whenever [_configs] changes.
     *
     * Held rather than constructed per call so that a source with any warmed
     * state — an addon whose manifest has already been fetched — keeps it across
     * tracks instead of re-probing on every resolve.
     */
    @Volatile
    private var instances: Map<String, MusicSource> = emptyMap()

    // Lazy waits for restoration to finish before another thread can read it.
    private val restored: Unit by lazy { restore() }

    fun init() { restored }

    private fun restore() {
        var fromBackup = false
        val document = readStored { fromBackup = true }
        val stored = document.map { secretStorage.restore(it, fromBackup = fromBackup) }
        val hasInlineSecrets = document.any { it.baseUrl.isNotEmpty() || it.refreshUrl.isNotEmpty() }
        val legacyModuleIndexUrl = AppSettings.moduleIndexUrl.value
        val jioOptInDone = PlatformSettings.getBoolean(KEY_JIOSAAVN_OPT_IN_V1, false)
        val after = sourcesForInit(
            stored,
            forceJioSaavnOff = !jioOptInDone,
            legacyModuleIndexUrl = legacyModuleIndexUrl,
        )
        // Publish and record the migration marker together. A process that died
        // after recording the marker but before the disabled source would
        // otherwise believe the forced opt-out had happened and silently restore
        // the old on state.
        if (after != stored || !jioOptInDone || hasInlineSecrets) {
            writeStored(after, migratingFrom = stored)
            PlatformSettings.putBoolean(KEY_JIOSAAVN_OPT_IN_V1, true)
        }
        publish(after, persist = false)
    }

    /**
     * Built-in seeding and the one-time source migrations, kept pure for tests.
     *
     * [forceJioSaavnOff] is true exactly once for every install that first runs
     * this version, including upgrades whose stored config currently says on.
     * Once the marker is written, a user who deliberately enables JioSaavn is
     * left enabled on subsequent launches.
     */
    internal fun sourcesForInit(
        stored: List<SourceConfig>,
        forceJioSaavnOff: Boolean,
        legacyModuleIndexUrl: String = "",
    ): List<SourceConfig> {
        // Seeded rather than persisted-on-first-write, so a build adding a new
        // built-in kind picks it up for existing installs too. SourceConfig's
        // default is the policy: JioSaavn off, YouTube on.
        val seeded = stored + BUILT_IN_KINDS
            .filter { kind -> stored.none { it.kind == kind } }
            .map { SourceConfig(kind = it) }

        // A module index configured before sources became a list. The old
        // settings screen kept it in one key, so an install that had one working
        // would otherwise open the new screen to find it silently gone — which
        // reads as the app losing a setting rather than as a migration.
        //
        // One shot: once a `CUSTOM_MODULE` config exists the key is no longer
        // consulted, so a source added afterwards is never joined by a stale
        // duplicate of whatever used to be in the key.
        val withLegacy = if (
            legacyModuleIndexUrl.isNotBlank() && seeded.none { it.kind == SourceKind.CUSTOM_MODULE }
        ) {
            seeded + SourceConfig(
                id = "migrated-module-index".takeUnless { id -> seeded.any { it.id == id } } ?: newSourceId(),
                kind = SourceKind.CUSTOM_MODULE,
                label = "",
                // A directory URL and a file URL have different relative script paths.
                // Only the duplicate check may normalize their trailing slash.
                baseUrl = legacyModuleIndexUrl.trim(),
                enabled = false,
            )
        } else {
            seeded
        }

        // The retired built-in module is removed; a custom module the user entered
        // is preserved, because the two are different kinds for exactly this
        // reason.
        return withLegacy
            .filterNot { it.kind == SourceKind.MODULE }
            .map { config ->
                when {
                    config.kind == SourceKind.YOUTUBE && !config.enabled -> config.copy(enabled = true)
                    config.kind == SourceKind.JIOSAAVN && forceJioSaavnOff -> config.copy(enabled = false)
                    config.isModule && !config.baseUrlUnavailable && !config.canExecuteModule -> config.withoutApproval()
                    else -> config
                }
            }
    }

    /**
     * Decodes a stored source list one entry at a time rather than as a single
     * list, so one entry naming a kind this build no longer has — left over from
     * before a kind was retired — does not take every other entry down with it. A
     * strict `List<SourceConfig>` decode fails whole: one bad enum value and the
     * user's real, working config is silently gone along with it.
     */
    private fun readStored(onBackup: () -> Unit): List<SourceConfig> {
        val raw = listStorage.read(onBackup)
        if (raw.isBlank()) return emptyList()
        val elements = json.parseToJsonElement(raw).jsonArray
        return elements.mapNotNull { element ->
            runCatching { json.decodeFromJsonElement(SourceConfig.serializer(), element) }
                .onFailure { DebugLog.w("Skipping an unreadable stored source entry") }
                .getOrNull()
        }
    }

    internal fun isReadableDocument(raw: String): Boolean = runCatching {
        val elements = json.parseToJsonElement(raw).jsonArray
        val configs = mutableListOf<SourceConfig>()
        for (element in elements) {
            val fields = element.jsonObject
            val kind = fields["kind"]?.jsonPrimitive?.content ?: return@runCatching false
            // Future/retired kinds may be skipped; a damaged known source may
            // not disappear just because another entry can still be decoded.
            if (SourceKind.entries.none { it.name == kind }) continue
            if (fields["id"]?.jsonPrimitive?.content.isNullOrBlank()) return@runCatching false
            configs += json.decodeFromJsonElement(SourceConfig.serializer(), element)
        }
        (elements.isEmpty() || configs.isNotEmpty()) &&
            configs.all { it.id.isNotBlank() } && configs.map { it.id }.distinct().size == configs.size
    }.getOrDefault(false)

    private fun writeStored(configs: List<SourceConfig>, migratingFrom: List<SourceConfig>? = null) {
        // On first publication _configs is empty. Include the restored list
        // so dropped legacy sources also retire their stored credentials.
        secretStorage.commit(configs, migratingFrom ?: _configs.value, migrating = migratingFrom != null) {
            listStorage.write(
                json.encodeToString(ListSerializer(SourceConfig.serializer()), configs.map { it.copy(baseUrl = "", refreshUrl = "") }),
            )
        }
    }

    private fun restoreUnavailableUrls() {
        if (_configs.value.none { it.baseUrlUnavailable || it.refreshUrlUnavailable } || !edits.tryLock()) return
        try {
            val before = _configs.value
            val after = before.map { secretStorage.restore(it, retry = true) }
            if (before != after) publish(after, persist = false)
        } finally {
            edits.unlock()
        }
    }

    // Synchronous Swift actions and background saves can arrive concurrently.
    // A second writer must never publish an older list over a completed edit.
    private inline fun edit(action: () -> Unit) {
        init()
        check(edits.tryLock()) { "A source update is already in progress" }
        try { action() } finally { edits.unlock() }
    }

    /**
     * The enabled sources, in the order [SourceKind.rank] declares, however they
     * are stored.
     *
     * The user's standing choice and nothing else. Both playback and downloads
     * start here, so disabling JioSaavn or an addon excludes it from both. A
     * stream is budgeted further by [activeForPlayback]; downloads deliberately
     * apply no connection-quality ceiling — see `SourceResolver.forDownload`.
     *
     * A stable sort on `rank`, so two sources of the same kind keep the stored
     * list order — which is the order the user dragged them into.
     */
    fun active(): List<MusicSource> {
        init()
        restoreUnavailableUrls()
        return enabledConfigs(_configs.value)
            .sortedBy { it.kind.rank }
            .mapNotNull { config -> instances[config.id]?.takeIf { it.configuredBy(config) } }
    }

    /** The common eligibility gate used by the playback and download source walks. */
    internal fun enabledConfigs(configs: List<SourceConfig>): List<SourceConfig> =
        configs.filter { it.effectivelyEnabled && it.isComplete }

    // Identity also rejects a stale operation after the same address is re-approved.
    internal fun isCurrentModule(source: ModuleSource): Boolean =
        instances[source.configId] === source && source.config.canExecuteModule

    internal fun isCurrentJioSaavn(source: JioSaavnSource): Boolean =
        instances[source.configId] === source && source.config.enabled

    /**
     * [active], minus the sources the ceiling on the connection in hand does not
     * pay for — see `AudioQuality.permits`.
     *
     * Every path that starts or plans a *stream* asks this rather than [active],
     * so the Wi-Fi and mobile-data rungs stay two independent answers to "what
     * does this minute cost" and switching networks switches between them.
     * Downloads deliberately keep asking [active]: what a saved file is worth is
     * the download-quality setting's question, and when it may be fetched is the
     * Wi-Fi-only setting's.
     */
    fun activeForPlayback(): List<MusicSource> {
        init()
        val ceiling = AppSettings.effectiveAudioQualityFlow.value
        return active().filter { ceiling.permits(it.kind) }
    }

    fun instance(configId: String): MusicSource? {
        init()
        restoreUnavailableUrls()
        return instances[configId]
    }

    fun config(configId: String): SourceConfig? {
        init()
        restoreUnavailableUrls()
        return _configs.value.firstOrNull { it.id == configId }
    }

    // ── Editing ─────────────────────────────────────────────────────────

    fun add(config: SourceConfig) = edit {
        require(_configs.value.none { it.id == config.id })
        publish(_configs.value + if (config.isModule) config.withoutApproval() else config.tidied())
    }

    fun update(config: SourceConfig, expectedBaseUrl: String? = null) = edit {
        val previous = _configs.value.firstOrNull { it.id == config.id }
        val tidied = edited(requireNotNull(previous), config, expectedBaseUrl)
        publish(_configs.value.map { if (it.id == tidied.id) tidied else it })
    }

    internal fun edited(previous: SourceConfig, replacement: SourceConfig, expectedBaseUrl: String? = null): SourceConfig {
        require(previous.id == replacement.id && previous.kind == replacement.kind)
        // A second window may have replaced this provider while the editor was open.
        require(expectedBaseUrl == null || expectedBaseUrl == previous.baseUrl)
        val next = replacement.tidied()
        if (next.isModule) {
            // A settings save cannot grant consent, even when an old editor still says ON.
            return if (previous.canExecuteModule && next.enabled && previous.baseUrl == next.baseUrl) {
                next.copy(moduleApproval = previous.moduleApproval)
            } else next.withoutApproval()
        }
        if (next.kind != SourceKind.ADDON) return next
        if (!sameAddonAddress(previous.baseUrl, next.baseUrl)) {
            // A renewal link can completely replace the server used on the next request.
            // Never inherit the previous account's link, including when it is locked.
            if (next.refreshUrl.isEmpty() || next.refreshUrlUnavailable || next.refreshUrl == previous.refreshUrl.trim()) {
                return next.copy(refreshEnabled = false, refreshUrl = "", refreshUrlUnavailable = false)
            }
            return next
        }
        return if (previous.refreshUrlUnavailable && next.refreshUrl.isBlank()) next.copy(refreshUrlUnavailable = true) else next
    }

    internal fun sameAddonAddress(first: String, second: String): Boolean =
        canonicalUrl(normalizeAddonBase(first)) == canonicalUrl(normalizeAddonBase(second))

    /**
     * The config as it should be stored, rather than as it was typed.
     *
     * Only addons have anything to tidy, and only their URL: the two forms people
     * paste — the addon's root and its `manifest.json` — address the same server,
     * and storing them as typed makes two configs that behave identically look
     * different on screen and compare unequal, which would rebuild a warm source
     * over a cosmetic edit. Normalising here rather than in the editor keeps it
     * true for every caller and not just the one with a text field.
     */
    private fun SourceConfig.tidied(): SourceConfig =
        if (kind == SourceKind.ADDON) copy(baseUrl = normalizeAddonBase(baseUrl), refreshUrl = refreshUrl.trim()) else this

    fun remove(configId: String) = edit {
        val target = _configs.value.firstOrNull { it.id == configId } ?: return@edit
        // A built-in cannot be removed, only switched off. A "remove" on a source
        // that needs no configuration would delete something the user could not
        // then re-create by typing anything in.
        if (target.kind in BUILT_IN_KINDS) return@edit
        publish(_configs.value.filterNot { it.id == configId })
    }

    /**
     * Turns one source on or off.
     *
     * YouTube is not switchable and silently ignores a request to disable it. It
     * is the only source that can supply a home feed, radio or related tracks,
     * and nothing else holds the full catalogue — switching it off does not even
     * stop it being played, because a YouTube-queued track whose substitutes all
     * miss still falls back to it. A switch that cannot honour its own off
     * position is worse than no switch, so it is not offered one.
     */
    fun setEnabled(configId: String, enabled: Boolean) = edit {
        if (!enabled && _configs.value.any { it.id == configId && it.kind == SourceKind.YOUTUBE }) return@edit
        publish(_configs.value.map { if (it.id == configId) it.toggled(enabled) else it })
    }

    internal fun approveModule(configId: String, expectedUrl: String) = edit {
        val current = requireNotNull(_configs.value.singleOrNull { it.id == configId })
        val approved = current.approvedFor(expectedUrl)
        publish(_configs.value.map { if (it.id == configId) approved else it })
    }

    /**
     * Puts the addons in [orderedIds], which is the order they will be asked in.
     *
     * The stored list *is* the priority order and needs no rank field to carry
     * it: [active] sorts by [SourceKind.rank] stably, so two sources of the same
     * kind keep the order they are held in here. Writing a rank alongside would
     * be a second source of truth for a fact the list already states, and the two
     * would drift the first time one was written without the other.
     *
     * Ids naming nothing are dropped and addons the caller forgot to mention are
     * appended, so a list that moved on since the drag started reorders what it
     * can rather than deleting the rest. Everything that is not an addon keeps
     * its place, since its rank is decided by its kind and is not the user's to
     * set.
     */
    fun reorderAddons(orderedIds: List<String>) = edit {
        val addons = _configs.value.filter { it.kind.isUserAdded }
        if (addons.size < 2) return@edit
        val byId = addons.associateBy { it.id }
        val moved = orderedIds.distinct().mapNotNull(byId::get)
        val missed = addons.filterNot { config -> moved.any { it.id == config.id } }
        val reordered = moved + missed
        if (reordered.map { it.id } == addons.map { it.id }) return@edit
        publish(reordered + _configs.value.filterNot { it.kind.isUserAdded })
    }

    private fun publish(next: List<SourceConfig>, persist: Boolean = true) {
        if (persist) writeStored(next)
        val clearLegacy = AppSettings.moduleIndexUrl.value.isNotBlank() && canClearLegacyModule(_configs.value, next)
        // Rebuilt against the previous map so an untouched source keeps the
        // instance it already had, rather than being replaced by an
        // identical-but-cold one every time an unrelated row is toggled.
        val previous = instances
        val updated = next.associate { config ->
            val existing = previous[config.id]?.takeIf { it.configuredBy(config) }
            config.id to (existing ?: build(config))
        }
        instances = updated
        _configs.value = next
        for ((id, source) in previous) {
            if (updated[id] === source) continue
            when (source) {
                is AddonSource -> source.release()
                is ModuleSource -> source.release()
                else -> Unit
            }
        }
        if (clearLegacy) AppSettings.setModuleIndexUrl("")
    }

    // A locked launch can leave the old key pending until a later unlock.
    // After explicit removal it must never seed the deleted module again.
    internal fun canClearLegacyModule(previous: List<SourceConfig>, next: List<SourceConfig>): Boolean {
        val modules = next.filter { it.kind == SourceKind.CUSTOM_MODULE }
        return modules.any { !it.baseUrlUnavailable && it.baseUrl.isNotBlank() } ||
            (modules.isEmpty() && previous.any { it.kind == SourceKind.CUSTOM_MODULE })
    }

    /**
     * Health-checks a config that has not been saved — what the editor's Test
     * button asks.
     *
     * Built fresh and thrown away rather than routed through [instances], which
     * hold the *stored* config: testing one of those would report on the old
     * address, which is precisely the state the user is in the middle of
     * correcting.
     */
    suspend fun probeCandidate(config: SourceConfig): SourceHealth {
        // A probe may be cancelled or never saved. Its lease must neither
        // replace a configured lease nor outlive this candidate.
        val candidate = if (config.kind == SourceKind.ADDON) AddonSource(config.tidied()) else build(config)
        return candidate.health()
    }

    private fun build(config: SourceConfig): MusicSource = when (config.kind) {
        SourceKind.ADDON -> AddonSource(config, secretStorage.sessions)
        // Same protocol, same implementation — the kinds differ only in rank.
        SourceKind.CUSTOM_MODULE -> ModuleSource(config)
        SourceKind.MODULE -> ModuleSource(config)
        SourceKind.JIOSAAVN -> JioSaavnSource(config)
        SourceKind.YOUTUBE -> YouTubeSource(config)
    }

    /**
     * Whether an already-built instance still matches its stored config — false
     * after an edit that changes where it points, which is exactly when the warm
     * instance must be thrown away.
     */
    private fun MusicSource.configuredBy(config: SourceConfig): Boolean =
        this is ConfigBacked && this.config == config

    // ── Track identity ──────────────────────────────────────────────────

    /**
     * A source-backed track's id, as it travels through the queue.
     *
     * Packed into the existing `Song.videoId` rather than added beside it: that
     * field is the app's media id everywhere — the queue, the notification, the
     * history, the like state — and a second identity field would have to be
     * threaded through every one of them, with each place that forgot silently
     * falling back to treating the track as YouTube's.
     */
    fun trackKey(configId: String, trackId: String): String = "$PREFIX$configId$SEPARATOR$trackId"

    /** The `(configId, trackId)` inside a [trackKey], or null for an ordinary YouTube id. */
    fun parseTrackKey(key: String): Pair<String, String>? {
        if (!key.startsWith(PREFIX)) return null
        val body = key.removePrefix(PREFIX)
        val cut = body.indexOf(SEPARATOR)
        if (cut <= 0) return null
        return body.substring(0, cut) to body.substring(cut + SEPARATOR.length)
    }

    // ── Secrets ─────────────────────────────────────────────────────────

    internal fun secretAccount(configId: String): String = "source.$configId"
    internal fun refreshSecretAccount(configId: String): String = "source-refresh.$configId"
    internal fun moduleApprovalAccount(configId: String): String = "source-module-approval.$configId"

    /** Restored on load. Probes and in-flight edits must use their own address. */
    internal fun baseUrlOf(config: SourceConfig): String = config.baseUrl

    /**
     * The already-configured source pointing at [url], if there is one.
     *
     * Compared after normalisation rather than on the raw text, which is what
     * makes this catch the cases worth catching: an addon's root and its
     * `manifest.json` are the same server typed two ways, and a trailing slash, a
     * `MANIFEST.JSON` and a differently-cased host are all the same source too.
     *
     * [exceptId] is the source being edited, which is not its own duplicate —
     * without it, saving an existing addon without touching its URL would refuse
     * itself.
     */
    fun duplicateOf(url: String, exceptId: String? = null): SourceConfig? {
        init()
        restoreUnavailableUrls()
        val wanted = canonicalUrl(url)
        if (wanted.isEmpty()) return null
        val addon = canonicalUrl(normalizeAddonBase(url))
        return _configs.value.firstOrNull {
            it.id != exceptId && if (it.kind == SourceKind.ADDON) {
                canonicalUrl(normalizeAddonBase(it.baseUrl)) == addon
            } else {
                canonicalUrl(it.baseUrl) == wanted
            }
        }
    }

    /**
     * A URL reduced to the form two spellings of the same address share.
     *
     * Scheme and host are lowercased because they are case-insensitive; the path
     * deliberately is not, because on this protocol the path can carry a user's
     * token and two tokens differing only in case are two different credentials.
     * Falls back to the trimmed text when the URL will not parse, so a malformed
     * entry still compares equal to itself.
     */
    internal fun canonicalUrl(raw: String): String {
        val trimmed = raw.trim().trimEnd('/')
        if (trimmed.isEmpty()) return ""
        val url = sourceUrl(trimmed) ?: return trimmed
        val scheme = url.protocol.name
        val afterScheme = trimmed.substringAfter("://")
        val authority = afterScheme.substringBefore('/').substringBefore('?').substringBefore('#')
        val suffix = afterScheme.removePrefix(authority)
        val port = if (url.port == url.protocol.defaultPort) "" else ":${url.port}"
        return "$scheme://${url.host.lowercase()}$port$suffix"
    }

    /**
     * An addon's base, with either spelling of the same address reduced to one.
     *
     * Strips *any* `.json` suffix and a trailing slash: `https://host`,
     * `https://host/`, `https://host/manifest.json` and `https://host/MANIFEST.JSON`
     * all address one server, and the app appends the paths itself.
     */
    internal fun normalizeAddonBase(raw: String): String = AddonClient.normalizeBase(raw)

    private val BUILT_IN_KINDS = listOf(SourceKind.JIOSAAVN, SourceKind.YOUTUBE)

    private const val KEY_SOURCES = "sources"
    /** One-shot migration: existing users must explicitly opt in again. */
    private const val KEY_JIOSAAVN_OPT_IN_V1 = "jiosaavn_opt_in_v1"
    private const val PREFIX = "src:"
    private const val SEPARATOR = "::"
}

/**
 * One configured source: which protocol, which server.
 *
 * [baseUrl] is stored in the secret tier rather than here — see
 * [SourceRegistry.baseUrlOf] — because on this protocol it can carry the user's
 * token in its path, which makes it a credential and not a preference. The field
 * remains, and remains readable, so a config decoded from an older build — or
 * one that has no secret yet — still works.
 */
@Serializable
data class SourceConfig(
    val id: String = newSourceId(),
    val kind: SourceKind,
    /** What the user called it. Blank falls back to the server's host, or the kind's own label. */
    val label: String = "",
    val baseUrl: String = "",
    /** JioSaavn and executable modules require explicit opt-in. */
    val enabled: Boolean = kind != SourceKind.JIOSAAVN && kind != SourceKind.CUSTOM_MODULE && kind != SourceKind.MODULE,
    val refreshEnabled: Boolean = false,
    val refreshUrl: String = "",
    @Transient val refreshUrlUnavailable: Boolean = false,
    @Transient val baseUrlUnavailable: Boolean = false,
    @Transient internal val moduleApproval: String? = null,
) {
    internal val isModule: Boolean get() = kind == SourceKind.MODULE || kind == SourceKind.CUSTOM_MODULE

    /** Omit paths and query strings, which may contain private index credentials. */
    internal val moduleOrigin: String?
        get() {
            if (!isModule || baseUrlUnavailable) return null
            val url = sourceUrl(baseUrl, httpsOnly = true) ?: return null
            if (url.host.any { it.category == CharCategory.FORMAT }) return null
            return "https://${url.host}" + if (url.port == 443) "" else ":${url.port}"
        }

    // The approval lives only in the protected store. A label, an enabled flag, and
    // even a restored module URL are insufficient authority to run downloaded code.
    private val approvalBinding: String
        get() = Sha256.digest("${kind.name}:${id.length}:$id$baseUrl".encodeToByteArray())
            .joinToString("") { (it.toInt() and 255).toString(16).padStart(2, '0') }
    internal val canExecuteModule: Boolean
        get() = isModule && enabled && moduleApproval != null && moduleApproval == approvalBinding && moduleOrigin != null && isComplete
    internal val effectivelyEnabled: Boolean get() = if (isModule) canExecuteModule else enabled

    internal fun approvedFor(expectedUrl: String): SourceConfig {
        require(baseUrl == expectedUrl && moduleOrigin != null && isComplete)
        return copy(enabled = true, moduleApproval = approvalBinding)
    }

    internal fun withoutApproval(): SourceConfig = copy(enabled = false, moduleApproval = null)

    internal fun toggled(on: Boolean): SourceConfig {
        if (!isModule) return copy(enabled = on)
        require(!on) { "Confirm the module publisher before enabling scripts" }
        return withoutApproval()
    }

    /** What the sources screen and the player show. Never blank. */
    val displayName: String
        get() = label.ifBlank {
            SourceRegistry.baseUrlOf(this).takeIf { it.isNotBlank() }
                ?.let { hostOf(it) }
                ?: kind.label
        }

    /**
     * Whether this has enough filled in to be worth contacting at all.
     *
     * A server-backed source whose secret has gone missing answers false, so a
     * restore that did not carry the Keychain leaves the source listed but out of
     * every walk, rather than the app trying a request to a URL it no longer has.
     */
    val isComplete: Boolean
        get() = !kind.needsServer || (validSourceAddress(kind, baseUrl) &&
            (!refreshEnabled || (kind == SourceKind.ADDON && AddonRefresh.validAddress(refreshUrl.trim()))))
}

private fun hostOf(url: String): String? = sourceUrl(url)?.host

private fun newSourceId(): String {
    val alphabet = "0123456789abcdef"
    return buildString(32) { repeat(32) { append(alphabet[Random.nextInt(alphabet.length)]) } }
}
