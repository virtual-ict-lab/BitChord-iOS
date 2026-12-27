import com.music.bitchord.data.discord.DiscordBridge
import com.music.bitchord.data.settings.AppSettings
import kotlinx.serialization.json.*

fun main() {
    var failures = 0
    fun verify(name: String, block: () -> Boolean) {
        val ok = runCatching(block).getOrDefault(false)
        println("${if (ok) "PASS" else "FAIL"}: $name")
        if (!ok) failures++
    }
    fun activity(title: String = "song", video: String? = "abc_123") = Json.parseToJsonElement(
        DiscordBridge.presencePayload(title, "artist", null, 0, 100000, 1f, video)
    ).jsonObject["d"]!!.jsonObject["activities"]!!.jsonArray[0].jsonObject
    val cover = "https://lh3.googleusercontent.com/album-cover=w544-h544"
    fun lookup(url: String): String? {
        val result = java.util.concurrent.CompletableFuture<String?>()
        DiscordBridge.resolveArtwork("test-only", url) { asset, _ -> result.complete(asset) }
        return result.get(5, java.util.concurrent.TimeUnit.SECONDS)
    }
    verify("no artwork request before consent") {
        lookup(cover) == null && com.music.bitchord.data.http.Http.urls.isEmpty()
    }
    DiscordBridge.beginSession()
    verify("lookup exchanges only the public URL at the application's Discord endpoint") {
        lookup(cover) == "mp:external/sample/https/i.ytimg.com/cover.jpg" &&
            com.music.bitchord.data.http.Http.urls == listOf(cover)
    }
    verify("local or private images never start a request") {
        lookup("file:///private/local.jpg") == null && lookup("https://example.net/private") == null &&
            com.music.bitchord.data.http.Http.urls == listOf(cover)
    }
    verify("signed or private catalogue paths never leave the device") {
        listOf("?signature=fixture", "#private", "%3Ftoken=fixture", "\\private").all {
            lookup(cover + it) == null && DiscordBridge.artworkCandidates(cover + it, null, null).isEmpty()
        } && com.music.bitchord.data.http.Http.urls == listOf(cover)
    }
    DiscordBridge.endSession()
    verify("no artwork request after disconnection") {
        lookup(cover) == null && com.music.bitchord.data.http.Http.urls == listOf(cover)
    }
    val path = "external/hash-123/https/lh3.googleusercontent.com/cover"
    verify("external asset response becomes a gateway media proxy reference") {
        DiscordBridge.artworkResult(200, """[{"external_asset_path":"$path"}]""") == ("mp:$path" to 0.0)
    }
    verify("the proxy response cannot restore a private query") {
        DiscordBridge.artworkResult(200, """[{"external_asset_path":"$path?private"}]""").first == null
    }
    verify("invalid or unavailable assets yield text-only activity") {
        listOf("[]", "not JSON", """[{"external_asset_path":"https://example.org/cover"}]""")
            .all { DiscordBridge.artworkResult(200, it).first == null } &&
            DiscordBridge.artworkResult(403, "forbidden").first == null
    }
    verify("rate limit uses the supplied delay, including fractions and header-only responses") {
        DiscordBridge.artworkResult(429, """{"retry_after":42.5}""") == (null to 42.5) &&
            DiscordBridge.artworkResult(429, "", "12.25") == (null to 12.25) &&
            DiscordBridge.artworkResult(429, "") == (null to 60.0)
    }
    val video = "sample-1234"
    val thumbnail = "https://i.ytimg.com/vi/$video/hqdefault.jpg"
    verify("public catalogue cover and row thumbnail precede the video fallback") {
        DiscordBridge.artworkCandidates(cover, thumbnail, video) == listOf(cover, thumbnail) &&
            DiscordBridge.artworkCandidates(cover, "$cover-extra", video) == listOf(cover, "$cover-extra", thumbnail)
    }
    verify("only a valid YouTube ID supplies a last-resort thumbnail") {
        DiscordBridge.artworkCandidates(null, "bitchord-local-artwork:///private", video) == listOf(thumbnail) &&
            DiscordBridge.artworkCandidates(null, null, "a/b").isEmpty() &&
            DiscordBridge.artworkCandidates(null, null, null).isEmpty()
    }
    verify("private, oversized, and unsupported image locations are not candidates") {
        listOf("file:///private/cover.jpg", "http://127.0.0.1/cover.jpg",
            "https://user:secret@lh3.googleusercontent.com/cover.jpg",
            "https://lh3.googleusercontent.com.evil.example/cover.jpg", "data:image/png;base64,AA",
            cover + "x".repeat(2048), " ").all { DiscordBridge.artworkCandidates(it, it, null).isEmpty() }
    }
    verify("base activity leaves image selection to the gateway") {
        activity()["assets"] == null
    }
    verify("default buttons have matching destination URLs") {
        val a = activity()
        a["metadata"]!!.jsonObject["button_urls"]!!.jsonArray.let {
            it.size == a["buttons"]!!.jsonArray.size &&
                it[0].jsonPrimitive.content == "https://music.youtube.com/watch?v=abc_123" &&
                it[1].jsonPrimitive.content == "https://github.com/kushagrasinghx/BitChord"
        }
    }
    AppSettings.discordButton1Visible.value = false
    AppSettings.discordButton2Visible.value = false
    verify("application identity survives hidden buttons") {
        activity()["application_id"]!!.jsonPrimitive.content == "1411019391843172514"
    }
    verify("control characters produce valid JSON without losing title") {
        val title = "song\tpart\r\u0001"
        val raw = DiscordBridge.presencePayload(title, "artist", null, 0, 100000, 1f, null)
        raw.none { it.code < 32 } && activity(title)["details"]!!.jsonPrimitive.content == title
    }
    AppSettings.discordButton1Visible.value = true
    AppSettings.discordButton1Text.value = "x".repeat(80)
    verify("custom button labels respect the 32 character limit") {
        activity()["buttons"]!!.jsonArray[0].jsonPrimitive.content.length == 32
    }
    verify("local tracks have no misleading YouTube button") {
        activity(video = null)["buttons"] == null
    }
    AppSettings.discordButton1Text.value = "a".repeat(31) + "🎵"
    verify("truncation never leaves half of a Unicode character") {
        !activity()["buttons"]!!.jsonArray[0].jsonPrimitive.content.last().isHighSurrogate()
    }
    AppSettings.discordButton1Text.value = "{album_name}"
    verify("empty variable expansion gets a nonempty button label") {
        activity()["buttons"]!!.jsonArray[0].jsonPrimitive.content.isNotBlank()
    }
    check(failures == 0) { "$failures payload checks failed" }
}
