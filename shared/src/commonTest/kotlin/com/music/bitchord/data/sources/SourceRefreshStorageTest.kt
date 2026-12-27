package com.music.bitchord.data.sources

import com.music.bitchord.data.settings.SecretRead
import com.music.bitchord.data.sources.addon.AddonRefresh
import com.music.bitchord.data.sources.addon.AddonUnavailable
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.async
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.Json
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertFailsWith
import kotlin.test.assertTrue

class SourceRefreshStorageTest {
    private class Fixture {
        val secrets = mutableMapOf<String, String>()
        val writes = mutableListOf<Pair<String, String?>>()
        var available = true
        val unavailable = mutableSetOf<String>()
        var failKey: String? = null
        var preferencesSaved = false
        var renew: suspend (String) -> String = { """{"baseUrl":"https://issued.invalid"}""" }
        private fun read(key: String): SecretRead {
            val ready = available && key !in unavailable
            return SecretRead(if (ready) secrets[key] else null, ready)
        }
        private fun write(key: String, value: String?): Boolean {
            writes += key to value
            if (!available || key == failKey) return false
            if (value == null) secrets.remove(key) else secrets[key] = value
            return true
        }
        val store = SourceRefreshStorage(
            read = ::read, write = ::write,
            sessions = AddonRefresh(::read, ::write, get = { renew(it) }, post = { _, _ -> error("Unexpected request") }),
        )
        fun config(id: String = "a", link: String = "https://renew.example/private") =
            SourceConfig(id = id, kind = SourceKind.ADDON, baseUrl = "https://addon.example", refreshEnabled = true, refreshUrl = link)
        fun key(config: SourceConfig) = SourceRegistry.refreshSecretAccount(config.id)
        fun addressKey(config: SourceConfig) = SourceRegistry.secretAccount(config.id)
        fun leaseKey(config: SourceConfig) = AddonRefresh.sessionKey(config.baseUrl, config.refreshUrl)
        fun session(config: SourceConfig) = store.sessions.attach(config.baseUrl, config.refreshUrl)
        fun commit(next: List<SourceConfig>, before: List<SourceConfig>) =
            store.commit(next, before) { preferencesSaved = true }
    }

    @Test fun moduleApprovalIsProtectedAndNotTransferredByRestoreOrAddressReplacement() {
        val f = Fixture()
        val url = "https://index.invalid/private/list?revision=1"
        val pending = SourceConfig(id = "module", kind = SourceKind.CUSTOM_MODULE, baseUrl = url)
        val approved = pending.approvedFor(url)
        val key = SourceRegistry.moduleApprovalAccount(pending.id)
        val serialized = Json.encodeToString(SourceConfig.serializer(), approved.copy(baseUrl = ""))
        assertFalse(serialized.contains("moduleApproval"))
        assertFalse(serialized.contains(url))
        val record = Json.decodeFromString(SourceConfig.serializer(), serialized)
        assertFalse(record.canExecuteModule)
        f.commit(listOf(pending), emptyList())
        assertFalse(f.store.restore(record).effectivelyEnabled)
        f.commit(listOf(approved), listOf(pending))
        assertFalse(f.secrets.getValue(key).contains(url))
        assertEquals(approved, f.store.restore(record))
        assertEquals(pending, f.store.restore(record, fromBackup = true))
        assertEquals(pending, f.store.restore(approved))
        f.unavailable += key
        val locked = f.store.restore(record)
        assertFalse(locked.effectivelyEnabled)
        assertTrue(locked.baseUrlUnavailable)
        f.unavailable.clear()
        assertEquals(approved, f.store.restore(locked, retry = true))
        f.secrets[f.addressKey(approved)] = "https://other.invalid/new"
        assertFalse(f.store.restore(record).effectivelyEnabled)
        f.secrets[f.addressKey(approved)] = url
        val edited = SourceRegistry.edited(approved, approved.copy(baseUrl = url + "2"))
        f.commit(listOf(edited), listOf(approved))
        assertFalse(f.secrets.containsKey(key))
        assertFalse(f.store.restore(record).effectivelyEnabled)
    }

    @Test fun approvalAndRevocationRollBackTogetherWithTheListAndRemovalDeletesConsent() {
        val f = Fixture()
        val pending = SourceConfig(id = "module", kind = SourceKind.CUSTOM_MODULE, baseUrl = "https://index.invalid/list")
        val approved = pending.approvedFor(pending.baseUrl)
        val key = SourceRegistry.moduleApprovalAccount(pending.id)
        f.commit(listOf(pending), emptyList())
        assertFailsWith<IllegalStateException> {
            f.store.commit(listOf(approved), listOf(pending)) { error("list failed") }
        }
        assertFalse(f.secrets.containsKey(key))
        f.commit(listOf(approved), listOf(pending))
        val before = f.secrets.toMap()
        f.failKey = key
        assertFailsWith<IllegalStateException> { f.commit(emptyList(), listOf(approved)) }
        assertEquals(before, f.secrets)
        f.failKey = null
        f.commit(listOf(approved.toggled(false)), listOf(approved))
        assertFalse(f.secrets.containsKey(key))
        f.commit(listOf(approved), listOf(pending))
        f.commit(emptyList(), listOf(approved))
        assertFalse(f.secrets.containsKey(key))
        assertFalse(f.secrets.containsKey(f.addressKey(approved)))
    }

    @Test fun replacingAnAddonDoesNotInheritTheOldRenewalLinkOrLease() {
        val f = Fixture()
        val old = f.config()
        val same = old.copy(baseUrl = "https://ADDON.example:443/manifest.json")
        assertTrue(SourceRegistry.sameAddonAddress(old.baseUrl, same.baseUrl))
        assertTrue(SourceRegistry.edited(old, same).refreshEnabled)
        for (next in listOf("https://other.invalid", "https://addon.example/another-account", "https://addon.example:8443")) {
            val replacement = old.copy(baseUrl = next)
            val edited = SourceRegistry.edited(old, replacement)
            assertFalse(edited.refreshEnabled)
            assertEquals("", edited.refreshUrl)
            assertFailsWith<IllegalArgumentException> { SourceRegistry.edited(edited, old, expectedBaseUrl = old.baseUrl) }
            val explicit = replacement.copy(refreshUrl = "https://other.invalid/renew")
            assertEquals(explicit, SourceRegistry.edited(old, explicit))
        }
        f.commit(listOf(old), emptyList())
        f.secrets[f.leaseKey(old)] = "old lease"
        val locked = old.copy(refreshUrl = "", refreshUrlUnavailable = true)
        val edited = SourceRegistry.edited(locked, locked.copy(baseUrl = "https://other.invalid"))
        assertFalse(edited.refreshUrlUnavailable)
        assertFalse(edited.refreshEnabled)
        f.unavailable += f.key(old)
        assertFailsWith<IllegalStateException> { f.commit(listOf(edited), listOf(locked)) }
        assertEquals(old.baseUrl, f.secrets[f.addressKey(old)])
        f.unavailable.clear()
        f.commit(listOf(edited), listOf(locked))
        assertFalse(f.secrets.containsKey(f.key(old)))
        assertFalse(f.secrets.containsKey(f.leaseKey(old)))
        assertEquals(edited, f.store.restore(edited.copy(baseUrl = "")))
    }

    @Test fun unavailableIsDifferentFromMissingAndCanRecoverAfterUnlock() {
        val f = Fixture(); val stored = f.config(link = "").copy(baseUrl = "")
        f.secrets[f.key(stored)] = "https://renew.example/secret"
        f.available = false
        val unavailable = f.store.restore(stored)
        assertTrue(unavailable.refreshUrlUnavailable)
        assertEquals("", unavailable.refreshUrl)
        f.available = true
        val recovered = f.store.restore(unavailable)
        assertFalse(recovered.refreshUrlUnavailable)
        assertEquals(f.secrets[f.key(stored)], recovered.refreshUrl)
        f.secrets.clear()
        val missing = f.store.restore(stored)
        assertFalse(missing.refreshUrlUnavailable)
        assertEquals("", missing.refreshUrl)
    }

    @Test fun togglingReorderingAndSavingAnotherSourceNeverDeleteAnUnreadableLink() {
        val f = Fixture(); val a = f.config(); val b = f.config("b", "")
        f.secrets[f.key(a)] = a.refreshUrl
        f.available = false
        val unavailable = f.store.restore(a.copy(baseUrl = "", refreshUrl = ""))
        f.available = true // The dangerous case: storage becomes writable before an unrelated save.
        f.commit(listOf(b, unavailable.copy(enabled = false)), listOf(unavailable, b))
        assertTrue(f.preferencesSaved)
        assertTrue(f.writes.isEmpty())
        assertEquals(a.refreshUrl, f.secrets[f.key(a)])
    }

    @Test fun explicitClearDeletesOnlyTheEditedSecretAndPreferencesContainNoLink() {
        val f = Fixture(); val a = f.config(); val b = f.config("b", "https://other.example/private")
        f.secrets[f.key(a)] = a.refreshUrl; f.secrets[f.key(b)] = b.refreshUrl
        val cleared = a.copy(refreshEnabled = false, refreshUrl = "")
        f.commit(listOf(cleared, b), listOf(a, b))
        assertEquals(listOf<Pair<String, String?>>(f.key(a) to null), f.writes)
        assertEquals(b.refreshUrl, f.secrets[f.key(b)])
        val preferences = Json.encodeToString(listOf(cleared, b).map { it.copy(refreshUrl = "") })
        assertFalse(preferences.contains("private"))
        assertFalse(preferences.contains("refreshUrlUnavailable"))
    }

    @Test fun failedSaveOrRemovalDoesNotPublishPreferencesOrDestroyExistingSecrets() {
        for (remove in listOf(false, true)) {
            val f = Fixture(); val a = f.config()
            f.secrets[f.key(a)] = a.refreshUrl; f.failKey = f.key(a)
            assertFailsWith<IllegalStateException> {
                f.commit(if (remove) emptyList() else listOf(a.copy(refreshUrl = "https://new.example/private")), listOf(a))
            }
            assertFalse(f.preferencesSaved)
            assertEquals(a.refreshUrl, f.secrets[f.key(a)])
        }
    }

    @Test fun aLaterFailedWriteRollsBackEarlierSecretChanges() {
        val f = Fixture(); val a = f.config(); val b = f.config("b", "https://b.example/private")
        f.secrets[f.key(a)] = a.refreshUrl; f.secrets[f.key(b)] = b.refreshUrl
        f.failKey = f.key(b)
        assertFailsWith<IllegalStateException> {
            f.commit(listOf(a.copy(refreshUrl = "https://new-a.example"), b.copy(refreshUrl = "https://new-b.example")), listOf(a, b))
        }
        assertFalse(f.preferencesSaved)
        assertEquals(a.refreshUrl, f.secrets[f.key(a)])
        assertEquals(b.refreshUrl, f.secrets[f.key(b)])
    }

    @Test fun unavailableStorageRefusesAnExplicitEditWithoutTouchingPreferences() {
        val f = Fixture(); val a = f.config(); f.available = false
        assertFailsWith<IllegalStateException> { f.commit(listOf(a.copy(refreshUrl = "https://new.example")), listOf(a)) }
        assertTrue(f.writes.isEmpty())
        assertFalse(f.preferencesSaved)
    }

    @Test fun anEditorOpenedWhileLockedPreservesItsLinkEvenIfStorageUnlocksBeforeSaving() {
        val f = Fixture(); val a = f.config()
        f.secrets[f.key(a)] = a.refreshUrl
        f.available = false
        val editor = f.store.restore(a.copy(baseUrl = "", refreshUrl = ""))
        f.available = true
        val recovered = f.store.restore(editor)
        f.commit(listOf(editor.copy(label = "Renamed", refreshEnabled = false)), listOf(recovered))
        assertTrue(f.preferencesSaved)
        assertTrue(f.writes.isEmpty())
        assertEquals(a.refreshUrl, f.secrets[f.key(a)])
    }

    @Test fun anOrdinaryAddonCanBeRemovedWithoutAccessingRenewalStorage() {
        val f = Fixture(); val ordinary = f.config(link = "").copy(refreshEnabled = false)
        f.unavailable += f.key(ordinary)
        f.secrets[f.addressKey(ordinary)] = ordinary.baseUrl
        f.commit(emptyList(), listOf(ordinary))
        assertTrue(f.preferencesSaved)
        assertEquals(listOf<Pair<String, String?>>(f.addressKey(ordinary) to null), f.writes)
    }

    @Test fun legacyAddressesMoveToSecretStorageOnlyWhenAvailable() {
        val f = Fixture(); val a = f.config().copy(baseUrl = "https://example.invalid/u/config")
        f.available = false
        assertFailsWith<IllegalStateException> { f.store.restore(a) }
        assertFalse(f.preferencesSaved)
        f.available = true
        f.commit(listOf(f.store.restore(a)), emptyList())
        assertEquals(a.baseUrl, f.secrets[f.addressKey(a)])
        assertEquals(a.refreshUrl, f.secrets[f.key(a)])
        val redacted = a.copy(baseUrl = "", refreshUrl = "")
        assertEquals(a, f.store.restore(redacted))
        f.unavailable += f.addressKey(a)
        val locked = f.store.restore(redacted)
        assertTrue(locked.baseUrlUnavailable)
        assertFalse(locked.isComplete)
        assertEquals(a.refreshUrl, locked.refreshUrl)
        f.unavailable.clear()
        f.unavailable += f.key(a)
        assertEquals(a, f.store.restore(locked, retry = true))
    }

    @Test fun startupMigrationStoresInlineFieldsAndRetiresOnlyTheRemovedServer() {
        val f = Fixture()
        val addon = f.config()
        val legacy = SourceConfig(id = "builtin", kind = SourceKind.MODULE, baseUrl = "https://legacy.invalid")
        val before = listOf(addon, legacy)
        f.secrets[f.leaseKey(addon)] = "issued"
        f.secrets[f.addressKey(legacy)] = legacy.baseUrl
        val initial = f.secrets.toMap()
        val after = SourceRegistry.sourcesForInit(before, forceJioSaavnOff = false)
        assertFailsWith<IllegalStateException> {
            f.store.commit(after, before, migrating = true) { error("document unavailable") }
        }
        assertEquals(initial, f.secrets)
        f.store.commit(after, before, migrating = true) { }
        assertEquals(addon.baseUrl, f.secrets[f.addressKey(addon)])
        assertEquals(addon.refreshUrl, f.secrets[f.key(addon)])
        assertEquals("issued", f.secrets[f.leaseKey(addon)])
        assertFalse(f.secrets.containsKey(f.addressKey(legacy)))
    }

    @Test fun renewalRequiresAnExplicitHttpsOriginEvenWhenTheAddonIsLocal() {
        val config = Fixture().config().copy(baseUrl = "http://localhost:8080")
        assertTrue(config.copy(refreshUrl = "https://renew.invalid:8443/link?opt=1").isComplete)
        for (value in listOf("https:///missing", "https://renew.invalid:0/", "http://localhost", "https://renew.invalid/#part")) {
            assertFalse(config.copy(refreshUrl = value).isComplete)
        }
    }

    @Test fun editingAndRemovingAnAddressRollBackWithRenewalOrDocumentFailure() {
        for (remove in listOf(false, true)) {
            val f = Fixture(); val a = f.config()
            val edited = a.copy(baseUrl = "https://new.invalid", refreshUrl = "https://new.invalid/renew")
            f.commit(listOf(a), emptyList())
            val before = f.secrets.toMap()
            val next = if (remove) emptyList() else listOf(edited)
            f.failKey = f.key(a)
            assertFailsWith<IllegalStateException> { f.commit(next, listOf(a)) }
            assertEquals(before, f.secrets)
            f.failKey = null
            assertFailsWith<IllegalStateException> {
                f.store.commit(next, listOf(a)) { error("document unavailable") }
            }
            assertEquals(before, f.secrets)
            f.commit(next, listOf(a))
            assertEquals(next.singleOrNull()?.baseUrl, f.secrets[f.addressKey(a)])
            assertEquals(next.singleOrNull()?.refreshUrl, f.secrets[f.key(a)])
        }
    }

    @Test fun removingTheLastOwnerDeletesItsLeaseAndRollsBackOnFailure() {
        val f = Fixture()
        val a = f.config()
        val b = a.copy(id = "b")
        val lease = AddonRefresh.sessionKey(a.baseUrl, a.refreshUrl)
        f.commit(listOf(a, b), emptyList())
        f.secrets[lease] = "issued"
        f.commit(listOf(b), listOf(a, b))
        assertEquals("issued", f.secrets[lease])
        val before = f.secrets.toMap()
        f.failKey = lease
        assertFailsWith<IllegalStateException> { f.commit(emptyList(), listOf(b)) }
        assertEquals(before, f.secrets)
        f.failKey = null
        assertFailsWith<IllegalStateException> {
            f.store.commit(emptyList(), listOf(b)) { error("failed preferences update") }
        }
        assertEquals(before, f.secrets)
        f.commit(emptyList(), listOf(b))
        assertTrue(f.secrets.isEmpty())
    }

    @Test fun changingEitherAddressOrClearingTheLinkRetiresTheOldPair() {
        val original = Fixture().config()
        for (edited in listOf(
            original.copy(baseUrl = "https://other.invalid"),
            original.copy(refreshUrl = "https://other.invalid/renew"),
            original.copy(refreshUrl = "", refreshEnabled = false),
            original.copy(baseUrl = "https://other.invalid", refreshUrl = "https://other.invalid/renew"),
        )) {
            val f = Fixture()
            f.commit(listOf(original), emptyList())
            f.secrets[f.leaseKey(original)] = "old"
            f.commit(listOf(edited), listOf(original))
            assertFalse(f.secrets.containsKey(f.leaseKey(original)))
            assertEquals(edited.baseUrl, f.secrets[f.addressKey(edited)])
            assertEquals(edited.refreshUrl.ifBlank { null }, f.secrets[f.key(edited)])
        }
    }

    @Test fun disabledOwnersAndTransfersKeepNormalizedPairsUntilTheLastEdit() {
        val f = Fixture()
        val first = f.config()
        val second = first.copy(id = "b", enabled = false, refreshEnabled = false,
            baseUrl = first.baseUrl + "/manifest.json", refreshUrl = "  " + first.refreshUrl + "  ")
        val replacement = first.copy(baseUrl = "https://other.invalid")
        val initial = listOf(first, second)
        f.commit(initial, emptyList())
        f.secrets[f.leaseKey(first)] = "original"
        val edited = listOf(replacement, second)
        f.commit(edited, initial)
        assertEquals("original", f.secrets[f.leaseKey(first)])
        f.secrets[f.leaseKey(replacement)] = "replacement"
        val moved = listOf(first.copy(id = "c"), replacement.copy(id = "b"))
        f.commit(moved, edited)
        assertEquals("original", f.secrets[f.leaseKey(first)])
        assertEquals("replacement", f.secrets[f.leaseKey(replacement)])
        f.commit(moved.map { it.copy(refreshEnabled = false, refreshUrl = "") }, moved)
        assertFalse(f.secrets.containsKey(f.leaseKey(first)))
        assertFalse(f.secrets.containsKey(f.leaseKey(replacement)))
    }

    @Test fun unreadablePossibleCoOwnerStopsTheEditUntilOwnershipCanBeResolved() {
        for (shared in listOf(true, false)) {
            val f = Fixture()
            val a = f.config()
            val b = a.copy(id = "b", refreshUrl = if (shared) a.refreshUrl else "https://other.invalid/renew")
            f.commit(listOf(a, b), emptyList())
            f.secrets[f.leaseKey(a)] = "issued"
            val locked = b.copy(refreshUrl = "", refreshUrlUnavailable = true)
            val before = listOf(a, locked)
            val after = listOf(a.copy(baseUrl = "https://other.invalid"), locked)
            f.unavailable += f.key(b)
            f.writes.clear()
            f.preferencesSaved = false
            assertFailsWith<IllegalStateException> { f.commit(after, before) }
            assertTrue(f.writes.isEmpty())
            assertFalse(f.preferencesSaved)
            f.unavailable.clear()
            f.commit(after, before)
            assertEquals(shared, f.secrets.containsKey(f.leaseKey(a)))
            assertEquals(b.refreshUrl, f.secrets[f.key(b)])
        }
    }

    @Test fun anUnrelatedLockedLinkCannotBlockRetirementAndRecoveredFieldsUseTheOldPair() {
        val f = Fixture()
        val a = f.config()
        val b = a.copy(id = "b", baseUrl = "https://separate.invalid")
        f.commit(listOf(a, b), emptyList())
        f.secrets[f.leaseKey(a)] = "issued"
        f.unavailable += f.key(b)
        val locked = b.copy(refreshUrl = "", refreshUrlUnavailable = true)
        val prior = a.copy(baseUrl = "", baseUrlUnavailable = true, refreshUrl = "", refreshUrlUnavailable = true)
        f.commit(listOf(a.copy(refreshUrl = "https://changed.invalid/renew"), locked), listOf(prior, locked))
        assertFalse(f.secrets.containsKey(f.leaseKey(a)))
        assertEquals(b.refreshUrl, f.secrets[f.key(b)])
    }

    @Test fun failedLeaseOrDocumentWriteRestoresCredentialsAndKeepsTheSameSession() = runTest {
        val f = Fixture()
        val a = f.config()
        val after = listOf(a.copy(baseUrl = "https://other.invalid"))
        f.commit(listOf(a), emptyList())
        val session = f.session(a)
        val identity = session.cacheIdentity(a.baseUrl)
        val before = f.secrets.toMap()
        f.failKey = f.leaseKey(a)
        assertFailsWith<IllegalStateException> { f.commit(after, listOf(a)) }
        assertEquals(before, f.secrets)
        assertTrue(session === f.session(a))
        f.failKey = null
        assertFailsWith<IllegalStateException> {
            f.store.commit(after, listOf(a)) { error("document unavailable") }
        }
        assertEquals(before, f.secrets)
        assertEquals(identity, f.session(a).cacheIdentity(a.baseUrl))
        f.commit(after, listOf(a))
        assertFailsWith<AddonUnavailable> { session.cacheIdentity(a.baseUrl) }
        assertFalse(f.secrets.containsKey(f.leaseKey(a)))
    }

    @Test fun aLateRenewalCannotRestoreARetiredLeaseEvenIfThePairIsAddedAgain() = runTest {
        val f = Fixture()
        val a = f.config()
        f.commit(listOf(a), emptyList())
        val old = f.session(a)
        val started = CompletableDeferred<Unit>()
        val finish = CompletableDeferred<Unit>()
        f.renew = {
            started.complete(Unit)
            finish.await()
            """{"baseUrl":"https://late.invalid"}"""
        }
        val request = async { assertFailsWith<AddonUnavailable> { old.cacheIdentity(a.baseUrl) } }
        started.await()
        try {
            f.commit(emptyList(), listOf(a))
            f.commit(listOf(a), emptyList())
            assertFalse(old === f.session(a))
        } finally {
            finish.complete(Unit)
        }
        request.await()
        assertFalse(f.secrets.containsKey(f.leaseKey(a)))
    }

    @Test fun aReadDuringRollbackWaitsForTheOriginalLease() = runTest {
        val f = Fixture()
        val a = f.config()
        f.commit(listOf(a), emptyList())
        f.secrets[f.leaseKey(a)] = """{"baseUrl":"https://saved.invalid","cacheId":"saved"}"""
        val session = f.session(a)
        lateinit var pending: Deferred<String>
        assertFailsWith<IllegalStateException> {
            f.store.commit(emptyList(), listOf(a)) {
                pending = async(start = CoroutineStart.UNDISPATCHED) { session.cacheIdentity(a.baseUrl) }
                error("document unavailable")
            }
        }
        assertEquals("saved", pending.await())
    }

    @Test fun aLockedLeaseDoesNotStartANewRenewalOrEraseCredentials() = runTest {
        val f = Fixture()
        val a = f.config()
        f.commit(listOf(a), emptyList())
        f.secrets[f.leaseKey(a)] = """{"baseUrl":"https://saved.invalid","cacheId":"saved"}"""
        val before = f.secrets.toMap()
        f.unavailable += f.leaseKey(a)
        f.renew = { error("Must not renew") }
        val session = f.session(a)
        assertFailsWith<AddonUnavailable> { session.cacheIdentity(a.baseUrl) }
        assertFailsWith<IllegalStateException> { f.commit(emptyList(), listOf(a)) }
        assertEquals(before, f.secrets)
        f.unavailable.clear()
        assertEquals("saved", session.cacheIdentity(a.baseUrl))
    }

    @Test fun editorSessionsAreSharedOnlyWithinOneProbeAndNeverTouchSavedLeases() = runTest {
        val f = Fixture()
        val a = f.config()
        f.commit(listOf(a), emptyList())
        val saved = f.session(a)
        val identity = saved.cacheIdentity(a.baseUrl)
        val before = f.secrets.toMap()
        var requests = 0
        repeat(2) {
            val probe = AddonRefresh(get = {
                requests++
                """{"baseUrl":"https://temporary.invalid"}"""
            }, post = { _, _ -> error("Unexpected request") })
            val session = probe.attach(a.baseUrl, a.refreshUrl)
            for (path in listOf("/manifest.json", "/search")) {
                assertEquals("https://temporary.invalid" + path, session.rewrite(a.baseUrl + path, a.baseUrl))
            }
        }
        assertEquals(2, requests)
        assertEquals(before, f.secrets)
        assertEquals(identity, saved.cacheIdentity(a.baseUrl))
    }

    @Test fun sourceActionConvertsFailuresToOneSanitizedCallback() {
        for (operation in listOf("toggle", "remove", "reorder")) {
            var calls = 0
            SourceResolverBridge.sourceAction(SourceResolverBridge.ActionCallback { ok, message ->
                calls++
                assertFalse(ok)
                assertTrue(message.orEmpty().contains("unlock"))
                assertFalse(message.orEmpty().contains("private-token"))
            }) { error("$operation failed: private-token") }
            assertEquals(1, calls)
        }
        var success = false
        SourceResolverBridge.sourceAction(SourceResolverBridge.ActionCallback { ok, message ->
            success = ok && message == null
        }) { }
        assertTrue(success)
    }
}
