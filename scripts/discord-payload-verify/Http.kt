package com.music.bitchord.data.http

import kotlinx.serialization.json.*

object Http {
    data class Response(val status: Int, val body: ByteArray?, val retryAfter: String? = null)
    var urls = mutableListOf<String>()

    suspend fun getText(url: String, headers: Map<String, String>): String =
        error("The offline formatter test never signs in")

    suspend fun postBytes(url: String, body: ByteArray, contentType: String,
                          headers: Map<String, String>, timeoutMillis: Long): Response {
        require(url == "https://discord.com/api/v9/applications/1411019391843172514/external-assets")
        require(headers == mapOf("Authorization" to "test-only"))
        require(contentType == "application/json" && timeoutMillis in 1..5000)
        val requested = Json.parseToJsonElement(body.decodeToString()).jsonObject
        urls += requested.getValue("urls").jsonArray.single().jsonPrimitive.content
        return Response(200, """[{"external_asset_path":"external/sample/https/i.ytimg.com/cover.jpg"}]""".encodeToByteArray())
    }
}
