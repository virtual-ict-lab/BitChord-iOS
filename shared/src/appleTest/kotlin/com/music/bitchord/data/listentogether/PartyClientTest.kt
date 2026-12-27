package com.music.bitchord.data.listentogether

import io.ktor.client.HttpClient
import io.ktor.client.engine.mock.MockEngine
import io.ktor.client.engine.mock.respond
import io.ktor.client.engine.mock.toByteArray
import io.ktor.http.HttpStatusCode
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.jsonObject
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class PartyClientTest {
    private val base = "https://jam.example/music"
    private val membership = """{"code":"ABC123","token":"sample","you":{"memberId":"me"},"party":{"code":"ABC123"}}"""

    @Test
    fun creationIncludesSizeBeforeTheSocketCanSendControls() = runTest {
        var path = ""
        var body = ""
        val client = HttpClient(MockEngine { request ->
            path = request.url.encodedPath
            body = request.body.toByteArray().decodeToString()
            respond(membership, HttpStatusCode.Created)
        })
        try {
            val api = PartyClient(this, client) { 0L }
            api.create(base, "user", "device", "音".repeat(26) + "🎵", "https://jam.example/" + "x".repeat(1_000),
                autoplayEnabled = false, maxMembers = 8)
            assertEquals("/music/api/parties", path)
            val request = Json.parseToJsonElement(body).jsonObject
            assertEquals(JsonPrimitive(8), request["maxMembers"])
            assertEquals(JsonPrimitive(false), request["autoplayEnabled"])
            assertEquals(JsonPrimitive("音".repeat(26)), request["displayName"])
            assertFalse("avatarUrl" in request)
        } finally {
            client.close()
        }
    }

    @Test
    fun invalidTargetsAndMismatchingRepliesCannotSelectAnotherParty() = runTest {
        var requests = 0
        var reply = membership
        val client = HttpClient(MockEngine {
            requests++
            respond(reply)
        })
        try {
            val api = PartyClient(this, client) { 0L }
            assertFailsWith<PartyException> { api.preview("", "ABC123") }
            assertFailsWith<PartyException> { api.preview(base, "abc/123") }
            assertEquals(0, requests)
            assertEquals("ABC123", api.preview(base, "abcI23").code)
            assertFailsWith<PartyException> { api.preview(base, "DEF456") }
            assertFailsWith<PartyException> { api.join(base, "DEF456", "user", "device", "guest") }
            reply = membership.replace("sample", "")
            assertFailsWith<PartyException> { api.join(base, "ABC123", "user", "device", "guest") }
            reply = membership.replace("sample", "a\\nb")
            assertFailsWith<PartyException> { api.join(base, "ABC123", "user", "device", "guest") }
            assertEquals(5, requests)
        } finally {
            client.close()
        }
    }

    @Test
    fun aReconnectMayChangeRolesButNotRoomOrIdentity() = runTest {
        val client = HttpClient(MockEngine { respond(membership) })
        try {
            val api = PartyClient(this, client) { 0L }
            val session = api.join(base, "ABC123", "user", "device", "guest")
            val promoted = session.you.copy(isHost = true)
            val welcome = PartyFrame.Welcome(promoted, session.party)
            assertTrue(api.matchesWelcome(session, welcome))
            assertTrue(api.matchesWelcome(session, welcome.copy(party = session.party.copy(code = ""))))
            assertFalse(api.matchesWelcome(session, welcome.copy(you = promoted.copy(memberId = "other"))))
            for (code in listOf("DEF456", "abc/123")) {
                assertFalse(api.matchesWelcome(session, welcome.copy(party = session.party.copy(code = code))))
            }
        } finally {
            client.close()
        }
    }

    @Test
    fun healthUsesTheTopLevelBooleanAndErrorBodiesAreReadOnce() = runTest {
        var reply = """{"ok": true}"""
        var status = HttpStatusCode.OK
        val client = HttpClient(MockEngine { respond(reply, status) })
        try {
            val api = PartyClient(this, client) { 0L }
            // Ktor runs on a real dispatcher. Do not advance the virtual test
            // clock to the probe timeout while the mock is still dispatching.
            suspend fun online() = withContext(Dispatchers.Default) { api.probe(base, 5_000L).isOnline }
            assertTrue(online())
            reply = """{"nested":{"ok":true},"ok":false}"""
            assertFalse(online())
            reply = """{"ok":"true"}"""
            assertFalse(online())
            reply = """{"error":"party_full","message":"Full"}"""
            status = HttpStatusCode.Conflict
            val error = assertFailsWith<PartyException> { api.preview(base, "ABC123") }
            assertEquals(409, error.statusCode)
            assertEquals("party_full", error.errorCode)
            assertEquals("Full", error.message)
        } finally {
            client.close()
        }
    }

    @Test
    fun oversizedResponsesStopBeforeJsonDecoding() = runTest {
        val client = HttpClient(MockEngine { respond(ByteArray(4 * 1024 * 1024 + 1)) })
        try {
            val api = PartyClient(this, client) { 0L }
            val error = assertFailsWith<PartyException> { api.preview(base, "ABC123") }
            assertEquals("response_too_large", error.errorCode)
        } finally {
            client.close()
        }
    }
}
