package com.music.bitchord.data.sources

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertFailsWith
import kotlin.test.assertNull
import kotlin.test.assertTrue

/**
 * The built-in seeding and the one-time migrations.
 *
 * Both are the kind of thing that is invisible in the happy path and destructive
 * in the unhappy one: a migration that runs twice duplicates a source, and one
 * that does not run at all quietly discards something the user configured.
 */
class SourceRegistryInitTest {

    private fun config(kind: SourceKind, id: String = kind.name, enabled: Boolean = kind != SourceKind.JIOSAAVN) =
        SourceConfig(id = id, kind = kind, enabled = enabled)

    // ---- Seeding -----------------------------------------------------------

    @Test
    fun `a fresh install gets exactly the built-in kinds`() {
        val seeded = SourceRegistry.sourcesForInit(emptyList(), forceJioSaavnOff = true)
        assertEquals(
            listOf(SourceKind.JIOSAAVN, SourceKind.YOUTUBE),
            seeded.map { it.kind },
        )
    }

    @Test
    fun `seeding does not duplicate a kind already stored`() {
        val stored = listOf(config(SourceKind.YOUTUBE), config(SourceKind.ADDON))
        val seeded = SourceRegistry.sourcesForInit(stored, forceJioSaavnOff = true)
        assertEquals(1, seeded.count { it.kind == SourceKind.YOUTUBE })
        assertEquals(1, seeded.count { it.kind == SourceKind.ADDON })
    }

    // ---- YouTube -----------------------------------------------------------

    @Test
    fun `YouTube cannot be switched off and an old install that had it off gets it back`() {
        val stored = listOf(config(SourceKind.YOUTUBE, enabled = false))
        val seeded = SourceRegistry.sourcesForInit(stored, forceJioSaavnOff = true)
        // A switch off YouTube would be a switch hiding itself: it needs no
        // configuration, so there is nothing to re-create it from.
        assertTrue(seeded.first { it.kind == SourceKind.YOUTUBE }.enabled)
    }

    // ---- JioSaavn ----------------------------------------------------------

    @Test
    fun `JioSaavn is forced off once whatever was stored`() {
        val stored = listOf(config(SourceKind.JIOSAAVN, enabled = true))
        val seeded = SourceRegistry.sourcesForInit(stored, forceJioSaavnOff = true)
        assertTrue(!seeded.first { it.kind == SourceKind.JIOSAAVN }.enabled)
    }

    @Test
    fun `a deliberate opt-in survives after the marker is written`() {
        val stored = listOf(config(SourceKind.JIOSAAVN, enabled = true))
        val seeded = SourceRegistry.sourcesForInit(stored, forceJioSaavnOff = false)
        assertTrue(seeded.first { it.kind == SourceKind.JIOSAAVN }.enabled)
    }

    // ---- The retired built-in module ---------------------------------------

    @Test
    fun `the retired built-in module goes and a custom one stays`() {
        // They are different kinds, so retiring the built-in must not take a
        // module the user configured with it.
        val stored = listOf(
            config(SourceKind.MODULE, id = "builtin"),
            config(SourceKind.CUSTOM_MODULE, id = "mine", enabled = true),
        )
        val seeded = SourceRegistry.sourcesForInit(stored, forceJioSaavnOff = true)
        assertNull(seeded.firstOrNull { it.kind == SourceKind.MODULE })
        assertEquals("mine", seeded.firstOrNull { it.kind == SourceKind.CUSTOM_MODULE }?.id)
    }

    // ---- The legacy settings key -------------------------------------------

    @Test
    fun `a module index from the old settings screen becomes a source`() {
        val seeded = SourceRegistry.sourcesForInit(
            emptyList(), forceJioSaavnOff = true,
            legacyModuleIndexUrl = "https://example.invalid/index.json",
        )
        val migrated = seeded.first { it.kind == SourceKind.CUSTOM_MODULE }
        assertEquals("https://example.invalid/index.json", migrated.baseUrl)
        assertFalse(migrated.enabled)
        assertFalse(migrated.canExecuteModule)
    }

    @Test fun onlyExplicitApprovalOfTheCurrentIndexEnablesScripts() {
        for (kind in listOf(SourceKind.MODULE, SourceKind.CUSTOM_MODULE)) {
            val old = config(kind, "mine", enabled = true).copy(baseUrl = "https://index.invalid:8443/user/list?version=1")
            assertEquals("https://index.invalid:8443", old.moduleOrigin)
            assertFalse(old.canExecuteModule)
            assertTrue(SourceRegistry.enabledConfigs(listOf(old)).isEmpty())
            assertFailsWith<IllegalArgumentException> { old.toggled(true) }
            assertFailsWith<IllegalArgumentException> { old.approvedFor("https://changed.invalid/list") }
            assertFailsWith<IllegalArgumentException> { old.copy(baseUrlUnavailable = true).approvedFor(old.baseUrl) }
            val approved = old.approvedFor(old.baseUrl)
            assertEquals(listOf(approved), SourceRegistry.enabledConfigs(listOf(approved)))
            assertFalse(approved.copy(id = "other").canExecuteModule)
            assertFalse(approved.toggled(false).canExecuteModule)
            assertTrue(SourceRegistry.edited(approved, old.copy(label = "new")).canExecuteModule)
            assertFalse(SourceRegistry.edited(approved.toggled(false), old).enabled)
            for (url in listOf("https://changed.invalid/list", old.baseUrl + "2", "https://index.invalid:8443/other")) {
                assertFalse(approved.copy(baseUrl = url).canExecuteModule)
                val edited = SourceRegistry.edited(approved, old.copy(baseUrl = url))
                assertEquals(url, edited.baseUrl)
                assertFalse(edited.enabled)
                assertNull(edited.moduleApproval)
            }
        }
    }

    @Test fun savedModulesWaitForConsentWithoutChangingOtherSources() {
        val module = config(SourceKind.CUSTOM_MODULE).copy(baseUrl = "https://trusted.invalid/list")
        val addon = config(SourceKind.ADDON).copy(baseUrl = "https://addon.invalid")
        val youtube = config(SourceKind.YOUTUBE)
        val jio = config(SourceKind.JIOSAAVN, enabled = true)
        val saved = SourceRegistry.sourcesForInit(listOf(module, addon, youtube, jio), forceJioSaavnOff = false)
        assertEquals(module.withoutApproval(), saved.first())
        assertEquals(listOf(addon, youtube, jio), SourceRegistry.enabledConfigs(saved))
        assertFailsWith<IllegalArgumentException> { addon.approvedFor(addon.baseUrl) }
        assertEquals(addon, addon.toggled(false).toggled(true))
        val active = module.approvedFor(module.baseUrl)
        assertEquals(active, SourceRegistry.sourcesForInit(listOf(active), forceJioSaavnOff = false).first())
    }

    @Test
    fun `the legacy key is a one-shot and never joins a later source`() {
        // Once the listener has their own custom module, the stale key must not
        // bring a second copy along on the next launch.
        val stored = listOf(config(SourceKind.CUSTOM_MODULE, id = "mine", enabled = true))
        val seeded = SourceRegistry.sourcesForInit(
            stored, forceJioSaavnOff = true,
            legacyModuleIndexUrl = "https://example.invalid/index.json",
        )
        assertEquals(1, seeded.count { it.kind == SourceKind.CUSTOM_MODULE })
        assertEquals("mine", seeded.first { it.kind == SourceKind.CUSTOM_MODULE }.id)
    }

    @Test
    fun `a blank legacy key migrates nothing`() {
        val seeded = SourceRegistry.sourcesForInit(
            emptyList(), forceJioSaavnOff = true, legacyModuleIndexUrl = "   ",
        )
        assertTrue(seeded.none { it.kind == SourceKind.CUSTOM_MODULE })
    }

    @Test
    fun `legacy directory URLs keep their script resolution base`() {
        val seeded = SourceRegistry.sourcesForInit(
            emptyList(), forceJioSaavnOff = true,
            legacyModuleIndexUrl = "  https://example.invalid/index.json/  ",
        )
        assertEquals(
            "https://example.invalid/index.json/",
            seeded.first { it.kind == SourceKind.CUSTOM_MODULE }.baseUrl,
        )
        val url = seeded.single { it.isModule }.baseUrl
        val entry = SourceBridge.parseIndex("""{"modules":[{"id":"one","download":"audio.js"}]}""", url)
        assertEquals("https://example.invalid/index.json/audio.js", entry.single().download)
    }

    @Test fun migrationPreservesTheFullSignedIndexWithoutApprovingIt() {
        val signed = "https://index.invalid/list?revision=example/"
        val module = SourceRegistry.sourcesForInit(emptyList(), true, signed).single { it.isModule }
        assertEquals(signed, module.baseUrl)
        assertEquals("https://index.invalid", module.moduleOrigin)
        assertFalse(module.effectivelyEnabled)
    }

    @Test fun aLegacyMigrationCannotOverwriteAnExistingAddonAccount() {
        val addon = config(SourceKind.ADDON, "migrated-module-index")
        val seeded = SourceRegistry.sourcesForInit(
            listOf(addon), forceJioSaavnOff = false, legacyModuleIndexUrl = "https://example.invalid/index.json",
        )
        assertEquals(addon, seeded.single { it.id == addon.id })
        assertEquals(1, seeded.count { it.kind == SourceKind.CUSTOM_MODULE })
    }

    @Test fun aPendingLegacyKeySurvivesALockedLaunchButCannotResurrectADeletedModule() {
        val locked = config(SourceKind.CUSTOM_MODULE).copy(baseUrlUnavailable = true)
        val unlocked = locked.copy(baseUrl = "https://example.invalid/index.json", baseUrlUnavailable = false)
        assertFalse(SourceRegistry.canClearLegacyModule(emptyList(), listOf(locked)))
        assertFalse(SourceRegistry.canClearLegacyModule(listOf(locked), listOf(locked.copy(enabled = false))))
        assertTrue(SourceRegistry.canClearLegacyModule(listOf(locked), listOf(unlocked)))
        assertTrue(SourceRegistry.canClearLegacyModule(listOf(locked), emptyList()))
    }
}
