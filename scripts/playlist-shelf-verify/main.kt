import com.music.bitchord.data.innertube.InnertubeParser
import kotlinx.serialization.json.Json

private fun row(id: String, saved: Boolean) = """
    {"musicResponsiveListItemRenderer":{
      "playlistItemData":{"videoId":"$id"${if (saved) ",\"playlistSetVideoId\":\"set-$id\"" else ""}},
      "flexColumns":[{"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"$id"}]}}}]
    }}
""".trimIndent()

private fun token(value: String) =
    """{"continuationItemRenderer":{"continuationEndpoint":{"continuationCommand":{"token":"$value"}}}}"""

fun main() {
    var failures = 0
    fun test(name: String, block: () -> Unit) {
        try { block(); println("PASS: $name") }
        catch (error: Throwable) { failures++; println("FAIL: $name: ${error.message}") }
    }
    fun page(savedRows: String, ownNext: String = "", recommendedFirst: Boolean = false, singleColumn: Boolean = false): String {
        val own = """{"musicPlaylistShelfRenderer":{"contents":[$savedRows${if (ownNext.isEmpty()) "" else ",${token(ownNext)}"}]}}"""
        val recommended = """{"musicShelfRenderer":{"contents":[${row("suggested", false)},${token("RECOMMENDATIONS")}]}}"""
        val shelves = if (recommendedFirst) "$recommended,$own" else "$own,$recommended"
        val list = """{"sectionListRenderer":{"contents":[$shelves]}}"""
        return if (singleColumn) """{"contents":{"singleColumnBrowseResultsRenderer":{"tabs":[{"tabRenderer":{"content":$list}}]}}}"""
        else """{"contents":{"twoColumnBrowseResultsRenderer":{"secondaryContents":$list}}}"""
    }
    test("short playlist stops before recommendation pagination") {
        val parsed = checkNotNull(InnertubeParser.parsePlaylistShelf(Json.parseToJsonElement(page(row("saved", true)))))
        check(parsed.songs.map { it.videoId } == listOf("saved"))
        check(parsed.suggested.map { it.videoId } == listOf("suggested"))
        check(parsed.continuation == null) { "unexpected next page: ${parsed.continuation}" }
    }
    test("empty playlist does not page recommendations") {
        val parsed = checkNotNull(InnertubeParser.parsePlaylistShelf(Json.parseToJsonElement(page(""))))
        check(parsed.songs.isEmpty())
        check(parsed.continuation == null)
    }
    test("only the playlist's own next page is followed even if suggestions come first") {
        val parsed = checkNotNull(InnertubeParser.parsePlaylistShelf(Json.parseToJsonElement(page(row("saved", true), "OWN_NEXT", true))))
        check(parsed.continuation == "OWN_NEXT") { "wrong next page: ${parsed.continuation}" }
    }
    test("playlist continuation keeps its own token") {
        val root = Json.parseToJsonElement("""{"continuationContents":{"musicPlaylistShelfContinuation":{"contents":[${row("saved2", true)}],"continuations":[{"nextContinuationData":{"continuation":"OWN_NEXT"}}]}}}""")
        val parsed = checkNotNull(InnertubeParser.parsePlaylistShelf(root))
        check(parsed.songs.single().videoId == "saved2")
        check(parsed.continuation == "OWN_NEXT")
    }
    test("non-playlist pages retain generic parsing") {
        check(InnertubeParser.parsePlaylistShelf(Json.parseToJsonElement("{}")) == null)
        val other = """{"onResponseReceivedActions":[{"appendContinuationItemsAction":{"continuationItems":[${row("album", false)}]}}]}"""
        check(InnertubeParser.parsePlaylistShelf(Json.parseToJsonElement(other)) == null)
    }
    test("single-column playlists keep suggestions out of saved rows and pagination") {
        val root = Json.parseToJsonElement(page(row("saved", true), recommendedFirst = true, singleColumn = true))
        val parsed = checkNotNull(InnertubeParser.parsePlaylistShelf(root))
        check(parsed.songs.map { it.videoId } == listOf("saved"))
        check(parsed.suggested.map { it.videoId } == listOf("suggested"))
        check(parsed.continuation == null)
    }
    test("appended playlist rows preserve duplicate registrations in order") {
        val first = row("saved", true)
        val second = first.replace("set-saved", "set-second")
        val root = Json.parseToJsonElement("""{"onResponseReceivedActions":[{"appendContinuationItemsAction":{
            "continuationItems":[$first,$second,${token("NEXT")}]}}]}""")
        val parsed = checkNotNull(InnertubeParser.parsePlaylistShelf(root))
        check(parsed.songs.map { it.setVideoId } == listOf("set-saved", "set-second"))
        check(parsed.continuation == "NEXT")
    }
    test("empty edit identifiers do not collapse distinct read-only tracks") {
        val rows = listOf("one", "two").joinToString(",") { row(it, true).replace("set-$it", "") }
        val parsed = checkNotNull(InnertubeParser.parsePlaylistShelf(Json.parseToJsonElement(page(rows))))
        check(parsed.songs.map { it.videoId } == listOf("one", "two"))
        check(parsed.songs.all { it.setVideoId == null })
    }
    test("unplayable rows in the watch queue do not reach suggestions") {
        val root = Json.parseToJsonElement("""{"contents":[
            {"playlistPanelVideoRenderer":{"videoId":" ","title":{"runs":[{"text":"A"}]}}},
            {"playlistPanelVideoRenderer":{"videoId":"valid","title":{"runs":[{"text":"B"}]}}}
        ]}""")
        check(InnertubeParser.parseWatchQueue(root).map { it.videoId } == listOf("valid"))
    }

    test("review: duplicate occurrences retain their own playlist IDs") {
        val first = row("saved", true)
        val second = first.replace("set-saved", "set-second-occurrence")
        val parsed = checkNotNull(InnertubeParser.parsePlaylistShelf(Json.parseToJsonElement(page("$first,$second"))))
        check(parsed.songs.size == 2) { "expected two saved occurrences, got ${parsed.songs.size}" }
    }
    test("review: recommendation before the saved copy cannot hide that saved song") {
        val parsed = checkNotNull(InnertubeParser.parsePlaylistShelf(Json.parseToJsonElement(page(row("suggested", true), "", true))))
        check(parsed.songs.size == 1) { "saved copy was lost: ${parsed.songs.size} saved songs" }
    }
    test("a saved row without an edit ID stays in its own shelf") {
        val parsed = checkNotNull(InnertubeParser.parsePlaylistShelf(Json.parseToJsonElement(page(row("read-only", false)))))
        check(parsed.songs.map { it.videoId } == listOf("read-only"))
        check(parsed.suggested.map { it.videoId } == listOf("suggested"))
    }
    test("a repeated rendering of the same occurrence is not a second registration") {
        val saved = row("saved", true)
        val parsed = checkNotNull(InnertubeParser.parsePlaylistShelf(Json.parseToJsonElement(page("$saved,$saved"))))
        check(parsed.songs.size == 1)
    }

    test("membership follows only the saved shelf, including its last page") {
        val first = Json.parseToJsonElement(page(row("saved", true), "NEXT", true))
        check(InnertubeParser.playlistMemberPage(first, false) == (listOf("saved") to "NEXT"))
        val last = Json.parseToJsonElement("""{"onResponseReceivedActions":[{"appendContinuationItemsAction":{"continuationItems":[""" + row("last", true) + """]}}]}""")
        check(InnertubeParser.playlistMemberPage(last, true) == (listOf("last") to null))
        check(InnertubeParser.playlistMemberPage(Json.parseToJsonElement(page("")), false).first.isEmpty())
        check(InnertubeParser.playlistMemberPage(Json.parseToJsonElement("""{"musicPlaylistShelfRenderer":{}}"""), false).first.isEmpty())
    }
    test("unrecognised responses cannot authorize an add") {
        val bad = listOf("{}", """{"continuationContents":{"musicPlaylistShelfContinuation":{"contents":[{"continuationItemRenderer":{}}]}}}""",
            """{"continuationContents":{"musicPlaylistShelfContinuation":{"contents":[],"continuations":[{"nextContinuationData":{"continuation":""}}]}}}""",
            """{"continuationContents":{"musicPlaylistShelfContinuation":{"contents":[{"unknownRenderer":{}}]}}}""")
        for (raw in bad) check(runCatching { InnertubeParser.playlistMemberPage(Json.parseToJsonElement(raw), true) }.isFailure)
        check(runCatching { InnertubeParser.playlistMemberPage(Json.parseToJsonElement(page(row("", true))), false) }.isFailure)
        check(runCatching { InnertubeParser.playlistMemberPage(Json.parseToJsonElement(page(row("saved", true), " ")), false) }.isFailure)
    }
    check(failures == 0) { "$failures playlist checks failed" }
}
