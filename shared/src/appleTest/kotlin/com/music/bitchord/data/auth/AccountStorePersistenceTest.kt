package com.music.bitchord.data.auth

import com.music.bitchord.data.settings.SecretStoreBridge
import com.music.bitchord.data.settings.SecretRead
import com.music.bitchord.data.innertube.Innertube
import kotlinx.serialization.builtins.ListSerializer
import kotlinx.serialization.json.Json
import kotlin.test.AfterTest
import kotlin.test.BeforeTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue

/** Uses the real Apple PlatformSettings bridge with an in-memory Keychain
 * implementation, so no test can touch the listener's credentials. */
class AccountStorePersistenceTest {
    private val secrets = mutableMapOf<String, String>()
    private var refuseWrites = false
    private var unavailable = false

    @BeforeTest
    fun setUp() {
        SecretStoreBridge.setImpl(object : SecretStoreBridge.Impl {
            override fun get(key: String): String? = if (unavailable) null else secrets[key]
            override fun read(key: String) = SecretRead(get(key), !unavailable)
            override fun put(key: String, value: String?) {
                if (refuseWrites) return
                if (value == null) secrets.remove(key) else secrets[key] = value
            }
        })
        refuseWrites = false
        unavailable = false
        AccountStore.restore()
    }

    @AfterTest
    fun tearDown() {
        secrets.clear()
        refuseWrites = false
        unavailable = false
        AccountStore.restore()
        SecretStoreBridge.setImpl(null)
    }

    @Test
    fun restores_the_account_and_channel_selected_before_relaunch() {
        val first = listOf(
            YouTubeProfile(profileId = "first", name = "First", pageId = "page-first"),
            YouTubeProfile(profileId = "second", name = "Second", pageId = "page-second"),
        )
        assertTrue(AccountStore.record("a", "SAPISID=a", "A", profiles = first))
        assertTrue(AccountStore.record(
            "b", "SAPISID=b", "B",
            profiles = listOf(YouTubeProfile(profileId = "third", name = "Third")),
        ))
        AccountStore.select("a", "second")

        // `restore` reloads from the encrypted blob; it must replace the
        // singleton's in-memory selection, just as a new process would.
        AccountStore.restore()
        assertEquals("a", AccountStore.activeSelection()?.account?.accountId)
        assertEquals("second", AccountStore.activeSelection()?.profile?.profileId)
    }

    @Test
    fun refreshed_avatar_is_bound_to_the_selected_profile_after_restore() {
        val profiles = listOf(
            YouTubeProfile(profileId = "one", name = "One", avatar = "https://example.invalid/one"),
            YouTubeProfile(profileId = "two", name = "Two"),
        )
        assertTrue(AccountStore.record("test", "SAPISID=test", profiles = profiles))
        assertTrue(AccountStore.select("test", "two"))
        assertEquals(false, AccountStore.updateProfileAvatar("test", "one", "wrong"))
        assertEquals(false, AccountStore.updateProfileAvatar("other", "two", "wrong"))
        assertTrue(AccountStore.updateProfileAvatar("test", "two", "https://example.invalid/two"))
        AccountStore.restore()
        assertEquals("two", AccountStore.activeSelection()?.profile?.profileId)
        assertEquals("https://example.invalid/two", AccountStore.activeSelection()?.profile?.avatar)
        assertEquals("https://example.invalid/one", AccountStore.activeAccount()?.profiles?.first()?.avatar)
    }

    @Test
    fun removing_active_account_restores_the_remaining_one() {
        assertTrue(AccountStore.record("a", "SAPISID=a", "A",
            profiles = listOf(YouTubeProfile(profileId = "one", name = "One"))))
        assertTrue(AccountStore.record("b", "SAPISID=b", "B",
            profiles = listOf(YouTubeProfile(profileId = "two", name = "Two"))))
        AccountStore.forget("b")
        AccountStore.restore()
        assertEquals("a", AccountStore.activeSelection()?.account?.accountId)
        assertEquals("one", AccountStore.activeSelection()?.profile?.profileId)
    }

    @Test
    fun failed_keychain_write_does_not_replace_or_remove_a_saved_session() {
        assertTrue(AccountStore.record("a", "SAPISID=a", "A",
            profiles = listOf(YouTubeProfile(profileId = "one", name = "One"))))
        refuseWrites = true
        assertEquals(false, AccountStore.record("b", "SAPISID=b", "B"))
        assertEquals(false, AccountStore.forget("a"))
        AccountStore.restore()
        assertEquals("a", AccountStore.activeSelection()?.account?.accountId)
        assertEquals("one", AccountStore.activeSelection()?.profile?.profileId)
    }

    @Test
    fun an_unavailable_keychain_is_not_an_empty_account_list() {
        assertTrue(AccountStore.record("a", "SAPISID=a"))
        val before = secrets["account_sessions"]
        unavailable = true
        Innertube.cookie = null
        assertFalse(AccountStore.restore())
        assertTrue(Innertube.cookie == null)
        assertFalse(AccountStore.record("b", "SAPISID=b"))
        assertFalse(AccountStore.forget("a"))
        assertTrue(secrets["account_sessions"] == before)
        unavailable = false
        assertTrue(AccountStore.restore())
        assertTrue(Innertube.cookie == "SAPISID=a")
        assertEquals("a", AccountStore.activeAccount()?.accountId)
    }

    @Test
    fun a_damaged_blob_is_never_overwritten_as_an_empty_list() {
        val unreadable = "{"
        secrets["account_sessions"] = unreadable
        assertFalse(AccountStore.record("a", "SAPISID=a"))
        assertFalse(AccountStore.forget(""))
        assertTrue(secrets["account_sessions"] == unreadable)
    }

    @Test
    fun a_stale_profile_selection_does_not_select_a_different_channel() {
        assertTrue(AccountStore.record("a", "SAPISID=a", profiles = listOf(
            YouTubeProfile(profileId = "first", name = "First"),
            YouTubeProfile(profileId = "second", name = "Second"),
        )))
        assertTrue(AccountStore.select("a", "second"))
        assertFalse(AccountStore.selectExisting("a", "missing"))
        assertEquals("second", AccountStore.activeSelection()?.profile?.profileId)
        assertTrue(AccountStore.selectExisting("a", "first"))
        assertEquals("first", AccountStore.activeSelection()?.profile?.profileId)
        // Existing non-UI callers can explicitly request the default fallback.
        assertTrue(AccountStore.select("a", "missing"))
        assertEquals("first", AccountStore.activeSelection()?.profile?.profileId)
    }

    @Test
    fun an_unusable_cookie_is_not_applied_or_saved() {
        assertTrue(AccountStore.record("a", "SAPISID=a"))
        assertFalse(AccountStore.record("b", "unrelated=value"))
        assertFalse(AccountStore.record("b", "SAPISID=b\r\n"))
        assertTrue(Innertube.cookie == "SAPISID=a")
        assertEquals("a", AccountStore.activeAccount()?.accountId)
    }

    @Test
    fun unusable_active_row_does_not_select_another_account_or_the_legacy_mirror() {
        val stored = Json.encodeToString(
            ListSerializer(GoogleAccountSession.serializer()),
            listOf(
                GoogleAccountSession(accountId = "bad", cookie = ""),
                GoogleAccountSession(accountId = "other", cookie = "SAPISID=b"),
            ),
        )
        secrets["account_sessions"] = stored
        assertFalse(AccountStore.restore())
        assertTrue(Innertube.cookie == null)
        assertTrue(secrets["account_sessions"] == stored)
        assertTrue(AccountStore.record("new", "SAPISID=new"))
        assertTrue(AccountStore.forget("new"))
        assertTrue(Innertube.cookie == "SAPISID=b")
        assertTrue(AccountStore.forget("other"))
        assertTrue(Innertube.cookie == null)
        assertEquals(listOf("bad"), AccountStore.accounts().map { it.accountId })
        assertFalse(AccountStore.restore())
        assertTrue(AccountStore.record("bad", "SAPISID=a"))
        assertTrue(Innertube.cookie == "SAPISID=a")
        assertEquals(listOf("bad"), AccountStore.accounts().map { it.accountId })
    }

    @Test
    fun malformed_saved_channel_is_not_applied_or_persisted_by_a_selection() {
        val invalid = YouTubeProfile(profileId = "second", name = "Second", authUser = "0\n")
        val stored = Json.encodeToString(
            ListSerializer(GoogleAccountSession.serializer()),
            listOf(GoogleAccountSession(
                accountId = "a", cookie = "SAPISID=a",
                profiles = listOf(YouTubeProfile(profileId = "first", name = "First"), invalid),
            )),
        )
        secrets["account_sessions"] = stored
        assertTrue(AccountStore.restore())
        assertFalse(AccountStore.selectExisting("a", "second"))
        assertFalse(AccountStore.record("b", "SAPISID=b", profiles = listOf(invalid)))
        assertTrue(Innertube.cookie == "SAPISID=a")
        assertTrue(secrets["account_sessions"] == stored)
    }

    @Test
    fun signing_out_of_a_legacy_install_clears_the_in_memory_session() {
        Innertube.cookie = "SAPISID=legacy"
        assertTrue(AccountStore.forget(""))
        assertTrue(Innertube.cookie == null)
    }

    @Test
    fun older_list_blob_is_restored_and_upgraded_on_next_selection() {
        secrets["account_sessions"] = Json.encodeToString(
            ListSerializer(GoogleAccountSession.serializer()),
            listOf(GoogleAccountSession(
                accountId = "legacy", cookie = "SAPISID=legacy",
                profiles = listOf(YouTubeProfile(profileId = "channel", name = "Channel")),
                activeProfileId = "channel",
            )),
        )
        AccountStore.restore()
        assertEquals("legacy", AccountStore.activeSelection()?.account?.accountId)
        assertEquals("channel", AccountStore.activeSelection()?.profile?.profileId)
        val legacy = secrets["account_sessions"]
        refuseWrites = true
        assertFalse(AccountStore.select("legacy", "channel"))
        assertTrue(secrets["account_sessions"] == legacy)
        assertTrue(AccountStore.restore())
        refuseWrites = false
        assertTrue(AccountStore.select("legacy", "channel"))
        assertTrue(secrets["account_sessions"]?.contains("activeAccountId") == true)
    }
}
