package com.music.bitchord.data.auth

import com.music.bitchord.data.DebugLog
import com.music.bitchord.data.innertube.Innertube
import com.music.bitchord.data.settings.PlatformSettings
import kotlinx.serialization.builtins.ListSerializer
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json

/**
 * The signed-in accounts, and which YouTube identity is active, as Swift sees
 * it. Upstream `AuthStore` + `AccountSessions`, ported whole.
 *
 * ## Why accounts are stored as one JSON blob
 *
 * The alternative is a key per account, and a key per account means a key whose
 * *name* is an account id — which then has to be escaped, enumerated to find,
 * and removed when the last account goes. One JSON value under one key has
 * none of that: the accounts are a list, the list is the value, and clearing the
 * store is clearing the store.
 *
 * ## Why the whole blob is one secret
 *
 * A cookie is a credential: it grants full access to the account, so it belongs
 * in the Keychain rather than in `NSUserDefaults`. Upstream reaches the same
 * place with `EncryptedPrefs`, which is Android's Keystore-backed store, and
 * degrades to plain prefs when the Keystore is unavailable — a degradation this
 * port does not need, because the Keychain is always there.
 *
 * One key rather than one per account, deliberately. A key per account would
 * need the key's *name* to be an account id, which then has to be escaped,
 * enumerated to find, and removed when the last account goes. One value under
 * one key has none of that. It also means the existing `SECRET_KEYS` backup and
 * export path covers the accounts with no new entry, which a dynamic set of keys
 * could not do without that list becoming dynamic too.
 *
 * ## Why the id chains live in [AccountSessions] and not here
 *
 * They decide which account a selection refers to after a relaunch, and getting
 * one wrong does not produce an error — it produces a selection that silently
 * applies to the wrong account. That is testable arithmetic, so it is tested
 * there rather than buried in a store.
 */
object AccountStore {

    private val json = Json { ignoreUnknownKeys = true }

    private const val KEY = "account_sessions"

    /** The active account belongs with the accounts it selects. Older installs
     * stored only the list; [load] accepts that shape and upgrades on next save. */
    @Serializable
    private data class StoredState(
        val accounts: List<GoogleAccountSession>,
        val activeAccountId: String? = null,
    ) {
        val active: GoogleAccountSession?
            get() = accounts.firstOrNull { it.accountId == activeAccountId } ?: accounts.firstOrNull()

        fun selection(): ActiveSelection? {
            val account = active ?: return null
            val profile = account.profiles.firstOrNull { it.profileId == account.activeProfileId }
                ?: account.profiles.firstOrNull() ?: return null
            return ActiveSelection(account, profile)
        }
    }

    /** Every stored account, in the order it was added. */
    fun accounts(): List<GoogleAccountSession> = load()?.accounts.orEmpty()

    /** The account the selection names, or the first one when it names none. */
    fun activeAccount(): GoogleAccountSession? = load()?.active

    /**
     * The YouTube identity to listen as, and the account it belongs to.
     *
     * A record rather than a `Pair<GoogleAccountSession, YouTubeProfile>`, and
     * that is not a style choice. Kotlin/Native's Objective-C export cannot
     * express a non-null generic type parameter, so a `Pair` arrives in Swift
     * as `KotlinPair<A?, B?>` — both sides optional no matter what Kotlin says —
     * and the caller is left force-unwrapping values that are never nil. A named
     * record says what it is and keeps its nullability honest: one optional
     * answer, rather than two optional fields inside a non-optional box.
     *
     * Null when nothing is selected *or* when the account has no profiles: a
     * Google account always has at least one identity in the real world, so an
     * account with an empty list is a half-written record, and answering null
     * sends the request as the shell's own identity rather than as a channel
     * that does not exist.
     */
    fun activeSelection(): ActiveSelection? = load()?.selection()

    /** Reapply the saved cookie and channel at launch or after a rejected
     * candidate. No write is made, so a locked Keychain is left untouched. */
    fun restore(): Boolean {
        val state = load() ?: return false
        return apply(state)
    }

    /**
     * Records a signed-in account, replacing any with the same id, and selects
     * it.
     *
     * The account is stored with whatever profiles Google reported. A re-login
     * replaces the record rather than merging into it: a channel the listener
     * has since lost access to must not keep being offered, and a merge would
     * have no way to tell that apart from one they kept.
     */
    fun record(
        accountId: String,
        cookie: String,
        name: String = "",
        email: String = "",
        profiles: List<YouTubeProfile> = emptyList(),
    ): Boolean {
        if (!usable(cookie) || !profiles.all(::safeScope)) return false
        val all = load()?.accounts?.toMutableList() ?: return false
        val id = accountId.ifBlank { sessionIdOf(cookie, null) }
        val session = GoogleAccountSession(
            accountId = id,
            cookie = cookie,
            name = name,
            email = email,
            profiles = profiles,
            activeProfileId = profiles.firstOrNull()?.profileId,
        )
        val at = all.indexOfFirst { it.accountId == id }
        if (at >= 0) all[at] = session else all.add(session)
        return saveAndApply(StoredState(all, id))
    }

    /** Update only the verified profile's display metadata, preserving the selected session. */
    fun updateProfileAvatar(accountId: String, profileId: String, avatar: String): Boolean {
        val state = load() ?: return false
        val (account, selected) = state.selection() ?: return false
        if (account.accountId != accountId || selected.profileId != profileId) return false
        if (selected.avatar == avatar) return true
        val profiles = account.profiles.map { if (it.profileId == profileId) it.copy(avatar = avatar) else it }
        return save(state.copy(accounts = state.accounts.map {
            if (it.accountId == accountId) it.copy(profiles = profiles) else it
        }))
    }

    /** Forgets an account. The selection moves to whatever is left, or to none. */
    fun forget(accountId: String): Boolean {
        val state = load() ?: return false
        // A legacy cookie-only installation has no account to remove.
        if (state.accounts.isEmpty()) return accountId.isEmpty() && apply(state)
        val all = state.accounts.filterNot { it.accountId == accountId }
        if (all.size == state.accounts.size) return false
        val active = state.active?.accountId?.takeUnless { it == accountId }
            ?: all.firstOrNull { applicable(StoredState(listOf(it))) }?.accountId
        val remaining = StoredState(all, active)
        // Keep unusable rows for an explicit repair, but they cannot prevent
        // the listener from signing out of their last usable account.
        if (active == null) return save(remaining) && apply(StoredState(emptyList()))
        return saveAndApply(remaining)
    }

    /**
     * Selects an identity, and tells Innertube about it.
     *
     * The two are done together on purpose. A selection the requests do not
     * know about is the worst state this can be in: the menu says one channel
     * and the library is the other's, and nothing on screen contradicts
     * anything.
     */
    fun select(accountId: String?, profileId: String?): Boolean =
        selectFrom(accounts(), accountId, profileId, requireProfile = false)

    // UI actions refer to a specific row. A row that was removed while the
    // menu was open must not select a different channel by default.
    fun selectExisting(accountId: String, profileId: String): Boolean =
        selectFrom(accounts(), accountId, profileId, requireProfile = true)

    private fun selectFrom(
        all: List<GoogleAccountSession>, accountId: String?, profileId: String?, requireProfile: Boolean,
    ): Boolean {
        val account = all.firstOrNull { it.accountId == accountId }
            ?: return false
        // Set only after the account is known to exist, so a selection naming a
        // forgotten account cannot leave the headers pointing at a cookie that
        // is no longer stored.
        val profile = account.profiles.firstOrNull { it.profileId == profileId }
        if (requireProfile && profile == null) return false
        val updated = all.map {
            if (it.accountId == account.accountId) {
                it.copy(activeProfileId = profile?.profileId)
            } else {
                it
            }
        }
        return saveAndApply(StoredState(updated, account.accountId))
    }

    /**
     * Moves the selection one step through every stored identity.
     *
     * Returns false at either end rather than wrapping — see [adjacentProfile].
     */
    fun step(forward: Boolean): Boolean {
        val state = load() ?: return false
        val (account, profile) = state.selection() ?: return false
        val next = adjacentProfile(state.accounts, account.accountId, profile.profileId, forward) ?: return false
        return selectFrom(state.accounts, next.first, next.second, requireProfile = true)
    }

    /**
     * Puts the selection into effect: the chosen cookie on [Innertube], and the
     * chosen channel as an override.
     *
     * Both halves, always together. Applying the cookie without the channel
     * would browse as the account's *default* identity while the menu claimed a
     * different one — the specific half-applied state that is worse than
     * either.
     */
    private fun apply(state: StoredState): Boolean {
        if (!applicable(state)) return false
        Innertube.cookie = state.active?.cookie
        val profile = state.selection()?.profile
        Innertube.adoptPageScope(profile?.pageId, profile?.dataSyncId, profile?.authUser)
        return true
    }

    private fun usable(cookie: String) = cookie.none { it.isISOControl() } && Innertube.hasApiSid(cookie)

    private fun safeScope(profile: YouTubeProfile): Boolean =
        listOfNotNull(profile.pageId, profile.dataSyncId, profile.authUser).all { value ->
            value.none { it.isISOControl() || it == '\u2028' || it == '\u2029' }
        }

    private fun applicable(state: StoredState): Boolean =
        state.active?.cookie?.let(::usable) != false && state.selection()?.profile?.let(::safeScope) != false

    // Only a successful read that found no item means an empty account list.
    // A locked Keychain or undecodable value must never authorize overwriting it.
    private fun load(): StoredState? {
        val read = PlatformSettings.readSecret(KEY)
        if (!read.available) return null
        val raw = read.value ?: return StoredState(emptyList())
        // Dropping an unusable active row here would silently switch to a
        // different account or resurrect the legacy single-cookie mirror.
        return runCatching { json.decodeFromString(StoredState.serializer(), raw) }.getOrNull()
            ?: StoredState(
                accounts = runCatching {
                    json.decodeFromString(ListSerializer(GoogleAccountSession.serializer()), raw)
                }.getOrNull() ?: return null,
            )
    }

    private fun saveAndApply(state: StoredState): Boolean {
        if (!applicable(state)) return false
        return save(state) && apply(state)
    }

    private fun save(state: StoredState): Boolean {
        val encoded = if (state.accounts.isEmpty()) null
            else json.encodeToString(StoredState.serializer(), state)
        val saved = PlatformSettings.writeSecret(KEY, encoded)
        if (!saved) DebugLog.w("could not persist account sessions")
        return saved
    }
}
