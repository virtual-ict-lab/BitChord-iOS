package com.music.bitchord.data.sources

import com.music.bitchord.data.settings.SecretRead
import com.music.bitchord.data.sources.addon.AddonClient
import com.music.bitchord.data.sources.addon.AddonRefresh

/** The base address and renewal link are both credentials. Commit them with the source list. */
internal class SourceRefreshStorage(
    private val read: (String) -> SecretRead,
    private val write: (String, String?) -> Boolean,
    val sessions: AddonRefresh = AddonRefresh(read, write),
) {
    fun restore(config: SourceConfig, retry: Boolean = false, fromBackup: Boolean = false): SourceConfig {
        if (!config.kind.needsServer) return config
        // Never replace an already loaded value when retrying a different, locked secret.
        val address = if (!retry || config.baseUrlUnavailable) read(SourceRegistry.secretAccount(config.id)) else null
        val renewal = if (config.kind == SourceKind.ADDON && (!retry || config.refreshUrlUnavailable))
            read(SourceRegistry.refreshSecretAccount(config.id)) else null
        // A legacy inline URL must survive a locked Keychain. Fail the migration and
        // let lazy initialization retry after unlock, before writing a redacted list.
        check(address?.available != false || config.baseUrl.isBlank())
        check(renewal?.available != false || config.refreshUrl.isBlank())
        val restored = config.copy(
            baseUrl = address?.value ?: config.baseUrl,
            baseUrlUnavailable = address?.available == false,
            refreshUrl = renewal?.value ?: config.refreshUrl,
            refreshUrlUnavailable = renewal?.available == false,
        )
        if (!restored.isModule) return restored
        // Neither a recovered list nor an old inline address conveys script consent.
        if (fromBackup || !restored.enabled || (!retry && config.baseUrl.isNotBlank())) return restored.withoutApproval()
        if (address == null || !address.available) return restored
        val approval = read(SourceRegistry.moduleApprovalAccount(config.id))
        if (!approval.available) {
            // Retry both reads together after unlock. Do not turn a temporarily
            // unreadable approval into a permanent opt-out.
            return restored.copy(baseUrl = "", baseUrlUnavailable = true, moduleApproval = null)
        }
        val candidate = restored.copy(moduleApproval = approval.value)
        return if (candidate.canExecuteModule) candidate else restored.withoutApproval()
    }

    fun commit(
        next: List<SourceConfig>,
        previous: List<SourceConfig>,
        migrating: Boolean = false,
        preferences: () -> Unit,
    ) {
        data class Change(val key: String, val before: String?, val after: String?)
        val changes = mutableListOf<Change>()
        val old = previous.associateBy { it.id }
        val snapshot = mutableMapOf<String, SecretRead>()
        fun original(key: String): String? {
            val before = snapshot.getOrPut(key) { read(key) }
            check(before.available) { "Unlock your device or Keychain before changing source credentials" }
            return before.value
        }
        fun stage(key: String, after: String?) {
            val before = original(key)
            if (before != after) changes += Change(key, before, after)
        }
        for (config in next) {
            val prior = old[config.id]
            // During migration equal values can still be inline-only, so
            // verify they exist in the Keychain before redacting the list.
            val changedAddress = if (prior == null || migrating) config.baseUrl.isNotBlank()
                else prior.baseUrlUnavailable || config.baseUrl != prior.baseUrl
            if (config.kind.needsServer && !config.baseUrlUnavailable && changedAddress) {
                stage(SourceRegistry.secretAccount(config.id), config.baseUrl.ifBlank { null })
            }
            if (config.isModule && !config.baseUrlUnavailable &&
                (prior == null || prior.moduleApproval != config.moduleApproval || prior.enabled != config.enabled ||
                    prior.baseUrl != config.baseUrl)
            ) {
                stage(SourceRegistry.moduleApprovalAccount(config.id), config.moduleApproval.takeIf { config.canExecuteModule })
            }
            val changedLink = if (prior == null || migrating) config.refreshUrl.isNotBlank()
                else prior.refreshUrlUnavailable || config.refreshUrl != prior.refreshUrl
            if (!config.refreshUrlUnavailable && changedLink) {
                stage(SourceRegistry.refreshSecretAccount(config.id), config.refreshUrl.ifBlank { null })
            }
        }
        val remaining = next.mapTo(mutableSetOf()) { it.id }
        for (removed in previous.filterNot { it.id in remaining }) {
            if (!removed.kind.needsServer) continue
            stage(SourceRegistry.secretAccount(removed.id), null)
            if (removed.isModule) stage(SourceRegistry.moduleApprovalAccount(removed.id), null)
            if (removed.refreshUrl.isBlank() && !removed.refreshEnabled && !removed.refreshUrlUnavailable) continue
            stage(SourceRegistry.refreshSecretAccount(removed.id), null)
        }
        val retired = retiredSessions(old, next, ::original)
        sessions.removingSessions(retired) {
            retired.forEach { stage(it, null) }
            val applied = mutableListOf<Change>()
            try {
                for (change in changes) {
                    check(write(change.key, change.after)) { "Could not securely save source credentials" }
                    applied += change
                }
                preferences()
            } catch (_: Exception) {
                // Restore earlier writes if a later write failed; the store may itself be unavailable.
                for (change in applied.asReversed()) runCatching { write(change.key, change.before) }
                throw IllegalStateException("Could not save source settings; unlock your device or Keychain and try again")
            }
        }
    }

    // null is a locked field, "" is a known absence. Toggling a source or
    // switching renewal off without clearing the link preserves its ownership.
    private data class Owner(val base: String?, val link: String?) {
        val incomplete get() = base == "" || link == ""
        fun mayOwn(other: Owner): Boolean =
            (base == null || base == other.base) && (link == null || link == other.link)
    }

    private fun SourceConfig.owner(fallback: SourceConfig? = null): Owner {
        val address = baseUrl.takeUnless { baseUrlUnavailable }
            ?: fallback?.baseUrl?.takeUnless { fallback.baseUrlUnavailable }
        val renewal = refreshUrl.takeUnless { refreshUrlUnavailable }
            ?: fallback?.refreshUrl?.takeUnless { fallback.refreshUrlUnavailable }
        return Owner(address?.let { AddonClient.normalizeBase(it) }, renewal?.trim())
    }

    private fun retiredSessions(
        old: Map<String, SourceConfig>,
        next: List<SourceConfig>,
        original: (String) -> String?,
    ): Set<String> {
        fun Owner.resolve(id: String) = Owner(
            base ?: AddonClient.normalizeBase(original(SourceRegistry.secretAccount(id)).orEmpty()),
            link ?: original(SourceRegistry.refreshSecretAccount(id)).orEmpty().trim(),
        )
        val owners = next.filter { it.kind == SourceKind.ADDON }.associate { it.id to it.owner(old[it.id]) }
        val retired = mutableSetOf<Owner>()
        for ((id, config) in old) {
            if (config.kind != SourceKind.ADDON) continue
            val before = config.owner()
            if (before.incomplete || before == owners[id]) continue
            val pair = before.resolve(id)
            if (!pair.incomplete) retired += pair
        }
        // Compare all pairs across IDs, including transfers and simultaneous
        // edits. A locked potential co-owner must be resolved before any write.
        retired.removeAll(owners.values.toSet())
        for ((id, owner) in owners) {
            if (owner.base != null && owner.link != null) continue
            if (retired.any(owner::mayOwn)) retired.remove(owner.resolve(id))
        }
        return retired.mapTo(mutableSetOf()) { AddonRefresh.sessionKey(checkNotNull(it.base), checkNotNull(it.link)) }
    }
}
