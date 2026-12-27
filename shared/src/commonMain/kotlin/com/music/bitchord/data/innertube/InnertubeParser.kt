package com.music.bitchord.data.innertube

import com.music.bitchord.data.model.Account
import com.music.bitchord.data.model.ArtistSubscriptionState
import com.music.bitchord.data.model.BrowseItem
import com.music.bitchord.data.model.BrowseType
import com.music.bitchord.data.model.HomeShelf
import com.music.bitchord.data.model.LibraryState
import com.music.bitchord.data.model.LikeStatus
import com.music.bitchord.data.model.MoodGenre
import com.music.bitchord.data.model.MoodGenreSection
import com.music.bitchord.data.model.SearchFilter
import com.music.bitchord.data.model.SearchResult
import com.music.bitchord.data.model.ShelfItem
import com.music.bitchord.data.model.Song
import com.music.bitchord.data.model.SongMenu
import com.music.bitchord.data.model.UserPlaylist
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.booleanOrNull

/**
 * Port of upstream `data/innertube/InnertubeParser.kt` — the search subset.
 * Search results are heterogeneous: songs carry a videoId, albums/artists/
 * playlists carry a browseId plus a page type, both arriving as
 * `musicResponsiveListItemRenderer`, so each row is classified on the way out.
 */
object InnertubeParser {

    fun parseSearchSongs(response: JsonObject): List<Song> =
        parseSearch(response).filterIsInstance<SearchResult.Track>().map { it.song }

    /**
     * A whole search page: the promoted card first, then the ordinary rows.
     *
     * Split from [parseSearch] because only the unfiltered "All" tab has a card,
     * and because the card has to be read *before* the rows rather than picked out
     * of them — its song is often absent from the list entirely, and when it is
     * present it is the same object the walk below will find, so it has to be
     * claimed first or it appears twice.
     *
     * @param includeVideos whether this is the Videos tab. The mixed page is
     *   music-only, and a music-video upload belongs exclusively to Videos — so
     *   the card is not even read there, rather than read and then filtered.
     */
    fun parseSearchPage(
        response: JsonObject,
        includeVideos: Boolean = false,
    ): List<SearchResult> {
        val topResults: List<SearchResult> = if (includeVideos) emptyList() else {
            collectRenderers(response, "musicCardShelfRenderer").mapNotNull { card ->
                parseCardShelfSong(card)?.let { SearchResult.TopTrack(it) }
                    ?: parseCardShelfBrowse(card)?.let { SearchResult.Browse(it) }
            }
        }
        val rows = collectRenderers(response, "musicResponsiveListItemRenderer")
        val cardCredits: List<Pair<JsonObject, Credits>> = if (includeVideos) emptyList() else {
            collectRenderers(response, "musicCardShelfRenderer").flatMap { card ->
                val credit = cardShelfCredit(card) ?: return@flatMap emptyList()
                collectRenderers(card, "musicResponsiveListItemRenderer").map { it to credit }
            }
        }
        val seen = HashSet<String>()
        return buildList {
            topResults.forEach { result ->
                when (result) {
                    is SearchResult.TopTrack ->
                        if (!result.song.isVideo && seen.add("v:${result.song.videoId}")) {
                            add(result)
                        }
                    is SearchResult.Browse ->
                        if (seen.add("b:${result.item.browseId}")) add(result)
                    is SearchResult.Track -> Unit
                }
            }
            rows.forEach { renderer ->
                val browse = parseBrowseItem(renderer)
                if (browse != null) {
                    if (seen.add("b:${browse.browseId}")) add(SearchResult.Browse(browse))
                } else {
                    val fallback = cardCredits.firstOrNull { it.first === renderer }?.second
                    parseResponsiveListItem(renderer, fallback ?: Credits())?.let { song ->
                        // Whether playback should substitute an audio release must
                        // never hide a video from the Videos tab or its lookup.
                        if (song.isVideo == includeVideos && seen.add("v:${song.videoId}")) {
                            add(SearchResult.Track(song))
                        }
                    }
                }
            }
        }
    }

    fun parseSearch(response: JsonObject): List<SearchResult> =
        parseSearchPage(response)

    fun parseSearchSuggestions(response: JsonObject): List<String> =
        collectRenderers(response, "searchSuggestionRenderer")
            .mapNotNull { renderer ->
                val query = renderer.o("navigationEndpoint").o("searchEndpoint").s("query")
                    ?: renderer.o("suggestion").runs()
                query.takeIf { it.isNotBlank() }
            }
            .distinct()

    /** Depth-first collection of a named renderer, preserving document order. */
    private fun collectRenderers(root: JsonElement, name: String): List<JsonObject> {
        val out = mutableListOf<JsonObject>()
        fun walk(node: JsonElement) {
            when (node) {
                is JsonObject -> {
                    (node[name] as? JsonObject)?.let(out::add)
                    node.values.forEach(::walk)
                }
                is JsonArray -> node.forEach(::walk)
                else -> Unit
            }
        }
        walk(root)
        return out
    }

    private fun parseBrowseItem(renderer: JsonObject): BrowseItem? {
        val columns = renderer.a("flexColumns").orEmpty()
        val titleText = columns.getOrNull(0)
            .o("musicResponsiveListItemFlexColumnRenderer").o("text")
        val title = titleText.runs()
        if (title.isBlank()) return null
        val isPlayable = responsiveVideoId(renderer) != null
        val endpoint = browseEndpoint(
            renderer.o("navigationEndpoint"),
            titleText.takeUnless { isPlayable },
        ) ?: return null
        val browseId = endpoint.s("browseId") ?: return null
        val type = browseEndpointType(endpoint)
        if (type == BrowseType.ARTIST && isPlayable) return null
        val subtitle = columns.getOrNull(1)
            .o("musicResponsiveListItemFlexColumnRenderer").o("text").runs()
        if (type != BrowseType.ARTIST &&
            (VIDEO_WORD.containsMatchIn(title) || VIDEO_WORD.containsMatchIn(subtitle))
        ) return null

        return BrowseItem(
            browseId = browseId,
            title = title,
            subtitle = subtitle,
            thumbnailUrl = renderer.o("thumbnail").o("musicThumbnailRenderer")
                .o("thumbnail").a("thumbnails").best(),
            type = type,
        )
    }

    private fun responsiveVideoId(renderer: JsonObject): String? =
        renderer.o("playlistItemData").s("videoId")?.takeIf { it.isNotBlank() }
            ?: renderer.o("overlay").o("musicItemThumbnailOverlayRenderer").o("content")
                .o("musicPlayButtonRenderer").o("playNavigationEndpoint").o("watchEndpoint").s("videoId")
                ?.takeIf { it.isNotBlank() }

    /**
     * One track row. [fallback] is what the page it came from is billed to —
     * see [pageCredit] — and is used only where the row itself says nothing.
     */
    private fun parseResponsiveListItem(
        renderer: JsonObject?,
        fallback: Credits = Credits(),
    ): Song? {
        if (renderer == null) return null
        val videoId = responsiveVideoId(renderer) ?: return null

        val columns = renderer.a("flexColumns").orEmpty()
        val title = columns.getOrNull(0)
            .o("musicResponsiveListItemFlexColumnRenderer").o("text").runs()
        if (title.isBlank()) return null

        val subtitleRuns = columns.getOrNull(1)
            .o("musicResponsiveListItemFlexColumnRenderer").o("text").a("runs").orEmpty()
        val subtitle = subtitleRuns.joinToString("") { it.s("text").orEmpty() }
        val parts = subtitle.split(" • ").filter { it.isNotBlank() }
        val duration = parts.lastOrNull()?.takeIf { it.matches(DURATION) }
            ?: renderer.a("fixedColumns").orEmpty().firstNotNullOfOrNull { column ->
                column.o("musicResponsiveListItemFixedColumnRenderer")
                    .o("text").runs().takeIf { it.matches(DURATION) }
            }
        val rowType = parts.firstNotNullOfOrNull(::mediaType)
        // A track row on an album lists its play count where a search row
        // lists the artist, so a segment that reads as a tally is no credit.
        val artist = parts.firstOrNull {
            !it.matches(DURATION) && mediaType(it) == null && !it.matches(TALLY)
        }

        // The artist/album names in the subtitle carry browse endpoints; pull
        // them out so rows know where their pages are.
        val credits = creditsOf(
            columns.flatMap {
                it.o("musicResponsiveListItemFlexColumnRenderer").o("text").a("runs").orEmpty()
            },
        )
        val creditedArtists = artistNamesFromRuns(subtitleRuns)

        val thumbnails = renderer.o("thumbnail").o("musicThumbnailRenderer")
            .o("thumbnail").a("thumbnails")

        return Song(
            videoId = videoId,
            title = title,
            // The run that links to an artist page is the authoritative
            // credit; the "All" tab often lists only "Song • 4:30" otherwise,
            // and an album's own rows carry no credit at all — the release is
            // billed once, in the header the row hangs under.
            artist = creditedArtists
                ?: credits.artistName?.takeIf { it.isNotBlank() }
                ?: artist
                ?: fallback.artistName
                ?: "Unknown artist",
            thumbnailUrl = thumbnails.best(),
            durationText = duration,
            artistId = credits.artistId ?: fallback.artistId,
            albumId = credits.albumId ?: fallback.albumId,
            albumName = credits.albumName ?: fallback.albumName,
            // Only playlist rows carry one — absent on an album or search hit.
            setVideoId = renderer.o("playlistItemData").s("playlistSetVideoId")?.takeIf { it.isNotBlank() },
            // A music-video upload gives itself away with widescreen art
            // where a catalogue track has square cover art.
            isVideo = rowType == "video" || thumbnails.isNotSquare(),
        )
    }

    /** The artist / album pages a run list links out to, and their names. */
    internal data class Credits(
        val artistId: String? = null,
        val artistName: String? = null,
        val albumId: String? = null,
        val albumName: String? = null,
    )

    private fun creditsOf(runs: List<JsonElement>): Credits {
        var credits = Credits()
        runs.forEach { run ->
            val browse = run.o("navigationEndpoint").o("browseEndpoint")
            val id = browse.s("browseId") ?: return@forEach
            val pageType = browse.o("browseEndpointContextSupportedConfigs")
                .o("browseEndpointContextMusicConfig").s("pageType").orEmpty()
            credits = when {
                "ARTIST" in pageType && credits.artistId == null ->
                    credits.copy(artistId = id, artistName = run.s("text"))
                "ALBUM" in pageType && credits.albumId == null ->
                    credits.copy(albumId = id, albumName = run.s("text"))
                else -> credits
            }
        }
        return credits
    }

    /**
     * Who a release page is billed to, off its own header. An album or single
     * doesn't repeat the credit on every track — it says "Single • Artist"
     * once at the top and then lists bare titles, so every row read on its
     * own comes back as "Unknown artist". Only releases, never playlists: a
     * playlist's header names whoever put it together, which is not what its
     * tracks are by.
     */
    private fun pageCredit(root: JsonElement): Credits {
        val header = HEADER_RENDERERS.firstNotNullOfOrNull {
            collectRenderers(root, it).firstOrNull()
        } ?: return Credits()
        // The current header hangs the artist off a strapline above the
        // title; the older one packs it into the subtitle,
        // "Album • Artist • 2024". Split per line, not across them.
        val lines = HEADER_CREDIT_LINES.map { header.o(it).a("runs").orEmpty() }
        val parts = lines.flatMap { line ->
            line.joinToString("") { it.s("text").orEmpty() }.split(" • ").map(String::trim)
        }
        if (parts.none { mediaType(it) in RELEASE_TYPES }) return Credits()

        val credits = creditsOf(lines.flatten())
        if (credits.artistName?.isNotBlank() == true) return credits
        // An artist YouTube has no page for is named in the same line
        // without a link to follow, leaving the name as the only lead.
        val name = parts.firstOrNull {
            it.isNotBlank() && mediaType(it) == null && !it.matches(TALLY) &&
                !it.matches(YEAR) && !it.matches(DURATION)
        }
        return credits.copy(artistName = name)
    }

    // ---- Home feed ----------------------------------------------------------

    /**
     * Shelves off a browse page (Home, Explore, charts, new releases all
     * arrive through `browse`). Upstream's `parseHome` verbatim.
     */
    fun parseHome(response: JsonObject): List<HomeShelf> {
        val sections = homeSectionContents(response)
        val fromColumn = sections.mapNotNull { section ->
            section.o("musicCarouselShelfRenderer")?.let(::carouselShelf)
                ?: section.o("musicShelfRenderer")?.let(::plainShelf)
        }
        if (fromColumn.isNotEmpty()) return fromColumn
        // Signed-in WEB_REMIX often serves twoColumnBrowseResultsRenderer;
        // walk the tree the same way continuations do.
        return parseHomeContinuation(response)
    }

    private fun homeSectionContents(response: JsonObject): List<JsonElement> {
        val contents = response.o("contents")
        contents.o("singleColumnBrowseResultsRenderer")
            .a("tabs")?.firstOrNull()
            .o("tabRenderer").o("content").o("sectionListRenderer").a("contents")
            ?.takeIf { it.isNotEmpty() }
            ?.let { return it }
        val two = contents.o("twoColumnBrowseResultsRenderer")
        sequenceOf(
            two.o("primaryContents").o("sectionListRenderer").a("contents"),
            two.o("secondaryContents").o("sectionListRenderer").a("contents"),
            two.a("tabs")?.firstOrNull()
                .o("tabRenderer").o("content").o("sectionListRenderer").a("contents"),
        ).firstOrNull { !it.isNullOrEmpty() }?.let { return it }
        return emptyList()
    }

    /**
     * More Home shelves off a continuation (or a two-column first page).
     * Walks carousel/plain shelves wherever they land.
     */
    fun parseHomeContinuation(root: JsonElement): List<HomeShelf> {
        val out = mutableListOf<HomeShelf>()
        fun walk(node: JsonElement) {
            when (node) {
                is JsonObject -> {
                    (node["musicCarouselShelfRenderer"] as? JsonObject)
                        ?.let(::carouselShelf)?.let(out::add)
                    (node["musicShelfRenderer"] as? JsonObject)
                        ?.let(::plainShelf)?.let(out::add)
                    node.values.forEach(::walk)
                }
                is JsonArray -> node.forEach(::walk)
                else -> Unit
            }
        }
        walk(root)
        return out
    }

    /**
     * The server-defined mood and genre categories behind Explore.
     *
     * A fixed path rather than a walk, because these are `gridRenderer`
     * sections of `musicNavigationButtonRenderer` and nothing else on a browse
     * response has that shape — a walk would pick up any nested grid and call it
     * a mood, which is how a page ends up offering "for you" as a category.
     *
     * A section with no heading or no buttons is dropped rather than rendered
     * empty: an empty grid is a hole in the page, and the heading is what makes
     * the buttons mean anything ("Moods" and "Genres" are different sets).
     */
    fun parseMoodAndGenres(response: JsonObject): List<MoodGenreSection> {
        val sections = response.o("contents")
            .o("singleColumnBrowseResultsRenderer").a("tabs")?.firstOrNull()
            .o("tabRenderer").o("content").o("sectionListRenderer").a("contents")
            .orEmpty()
        val parsed = sections.mapNotNull { section ->
            val grid = section.o("gridRenderer") ?: return@mapNotNull null
            val title = grid.o("header").o("gridHeaderRenderer").o("title").runs()
            val items = grid.a("items").orEmpty().mapNotNull { item ->
                val button = item.o("musicNavigationButtonRenderer") ?: return@mapNotNull null
                // `clickCommand` is what the button was built to do; the bare
                // `navigationEndpoint` is the fallback for a response that only
                // carries the one. A button with neither is not navigable, so
                // there is nothing to represent.
                val endpoint = button.o("clickCommand").o("browseEndpoint")
                    ?: button.o("navigationEndpoint").o("browseEndpoint")
                    ?: return@mapNotNull null
                val browseId = endpoint.s("browseId") ?: return@mapNotNull null
                val label = button.o("buttonText").runs().takeIf { it.isNotBlank() }
                    ?: return@mapNotNull null
                MoodGenre(
                    title = label,
                    browseId = browseId,
                    params = endpoint.s("params"),
                    stripeColor = button.o("solid").s("leftStripeColor")?.toLongOrNull(),
                )
            }
            if (title.isBlank() || items.isEmpty()) null else MoodGenreSection(title, items)
        }
        // A signed-in page leads with a personalised "For you" grid, which is
        // only shortcuts to buttons the Moods and Genres grids already hold.
        // Dropped: Explore shows the full set once, not a second copy of a
        // few. The heading is localised, so it is recognised by repeating a
        // later section's button, with the English title as a backstop.
        return parsed.filterIndexed { index, section ->
            val later = parsed.drop(index + 1)
                .flatMapTo(HashSet()) { it.items.map { item -> item.browseId to item.params } }
            val shortcuts = section.items.any { (it.browseId to it.params) in later }
            !shortcuts && !section.title.equals("For you", ignoreCase = true) &&
                section.title != "あなたへのおすすめ"
        }
    }

    /**
     * The token for the next page of a browse feed, null once exhausted.
     *
     * Two formats are in circulation (upstream #816): the command directly on
     * the endpoint, and — newer — wrapped in a `commandExecutorCommand` next to
     * a playlist-voting popup. Only the first renderer's endpoint is read, at
     * exactly those two depths: a page with several shelves carries several
     * renderers, and a token found deeper may page a different shelf.
     */
    fun continuationToken(root: JsonElement): String? {
        val endpoint = collectRenderers(root, "continuationItemRenderer").firstOrNull()
            .o("continuationEndpoint")
        (endpoint.o("continuationCommand")
            ?: endpoint.o("commandExecutorCommand").a("commands")
                ?.firstNotNullOfOrNull { it.o("continuationCommand") })
            .s("token")?.takeIf { it.isNotBlank() }
            ?.let { return it }
        return collectRenderers(root, "nextContinuationData").firstOrNull().s("continuation")
            ?.takeIf { it.isNotBlank() }
    }

    private fun carouselShelf(carousel: JsonObject): HomeShelf? {
        val header = carousel.o("header").o("musicCarouselShelfBasicHeaderRenderer")
        val title = header.o("title").runs()
        val strapline = header.o("strapline").runs()
        // Whole shelves like "Video charts" carry nothing but video
        // compilations — each card would fail its own video check on the
        // way to a dead-end page, so the shelf is dropped outright.
        if (VIDEO_WORD.containsMatchIn(title)) return null
        val items = carousel.a("contents").orEmpty().mapNotNull { item ->
            parseTwoRowItem(item.o("musicTwoRowItemRenderer"))
                ?: parseResponsiveListItem(item.o("musicResponsiveListItemRenderer"))
                    ?.takeUnless { it.isVideo }
                    ?.let { song ->
                        ShelfItem(song.title, song.artist, song.thumbnailUrl, song.videoId, null)
                    }
                // A chart row with nothing to play — "Top artists" lists the
                // artist alone, no track — falls through parseResponsiveListItem
                // (it demands a videoId) and would drop the whole shelf.
                ?: parseArtistRow(item.o("musicResponsiveListItemRenderer"))
        }
        return if (items.isEmpty()) null else HomeShelf(title.ifBlank { "For you" }, items, strapline)
    }

    private fun plainShelf(shelf: JsonObject): HomeShelf? {
        val title = shelf.o("title").runs()
        if (VIDEO_WORD.containsMatchIn(title)) return null
        val items = shelf.a("contents").orEmpty().mapNotNull {
            parseResponsiveListItem(it.o("musicResponsiveListItemRenderer"))
        }.filterNot { it.isVideo }
            .map { ShelfItem(it.title, it.artist, it.thumbnailUrl, it.videoId, null) }
        return if (items.isEmpty()) null else HomeShelf(title.ifBlank { "For you" }, items)
    }

    /**
     * Cards on a library feed — saved playlists, albums, artists.
     * Grid view is `musicTwoRowItemRenderer`; list view is responsive rows.
     */
    fun parseLibraryItems(root: JsonElement): List<ShelfItem> {
        val out = LinkedHashMap<String, ShelfItem>()
        collectRenderers(root, "musicTwoRowItemRenderer").forEach { renderer ->
            val item = parseTwoRowItem(renderer) ?: return@forEach
            item.browseId?.let { id -> out.getOrPut(id) { item } }
        }
        collectRenderers(root, "musicResponsiveListItemRenderer").forEach { renderer ->
            val item = parseBrowseItem(renderer) ?: return@forEach
            out.getOrPut(item.browseId) {
                ShelfItem(item.title, item.subtitle, item.thumbnailUrl, null, item.browseId)
            }
        }
        return out.values.toList()
    }

    /**
     * A chart row with no playable track — "Top artists" lists the artist
     * alone. The browseId is read off the row's own navigationEndpoint (the
     * flex columns carry only the name and a tally).
     */
    private fun parseArtistRow(renderer: JsonObject?): ShelfItem? {
        if (renderer == null) return null
        val endpoint = renderer.o("navigationEndpoint").o("browseEndpoint")
        val pageType = endpoint.o("browseEndpointContextSupportedConfigs")
            .o("browseEndpointContextMusicConfig").s("pageType").orEmpty()
        if ("ARTIST" !in pageType) return null
        val browseId = endpoint.s("browseId") ?: return null

        val columns = renderer.a("flexColumns").orEmpty()
        val title = columns.getOrNull(0)
            .o("musicResponsiveListItemFlexColumnRenderer").o("text").runs()
        if (title.isBlank()) return null
        val subtitle = columns.getOrNull(1)
            .o("musicResponsiveListItemFlexColumnRenderer").o("text").runs()

        val thumbnails = renderer.o("thumbnail").o("musicThumbnailRenderer")
            .o("thumbnail").a("thumbnails")
        return ShelfItem(
            title = title,
            subtitle = subtitle,
            thumbnailUrl = thumbnails.best(),
            videoId = null,
            browseId = browseId,
        )
    }

    /**
     * A shelf card: album/playlist/artist (browseId) or a playable track
     * (videoId). Upstream's `parseTwoRowItem` verbatim, including the MPED
     * non-music-audio unwrap and the video-compilation dead-end drops.
     */
    private fun parseTwoRowItem(renderer: JsonObject?): ShelfItem? {
        if (renderer == null) return null
        val title = renderer.o("title").runs()
        if (title.isBlank()) return null
        val endpoint = renderer.o("navigationEndpoint")
        val browseId = endpoint.o("browseEndpoint").s("browseId")
        // History/"Listen again" cards for tracks YouTube never catalogued
        // as a proper Song carry no watchEndpoint at all — just a browseId
        // to a "non-music audio track page" prefixed MPED<videoId>. That's
        // the actual video id, not a real browsable page.
        val videoId = endpoint.o("watchEndpoint").s("videoId")
            ?: browseId?.takeIf { it.startsWith("MPED") }?.removePrefix("MPED")
        val resolvedBrowseId = browseId?.takeUnless { it.startsWith("MPED") }
        val thumbnails = renderer.o("thumbnailRenderer").o("musicThumbnailRenderer")
            .o("thumbnail").a("thumbnails")
        val subtitle = renderer.o("subtitle").runs()
        // A card with no browse target is a playable track; widescreen art
        // on one means a music-video upload rather than the catalogue track.
        if (resolvedBrowseId == null && videoId != null && thumbnails.isNotSquare()) return null
        // An album/playlist billed as a video chart/compilation is a
        // dead-end. A plain track card is exempt: a song can legitimately
        // be titled "Video Games" without being a music-video upload.
        if (resolvedBrowseId != null &&
            (VIDEO_WORD.containsMatchIn(title) || VIDEO_WORD.containsMatchIn(subtitle))
        ) {
            return null
        }
        return ShelfItem(
            title = title,
            subtitle = subtitle,
            thumbnailUrl = thumbnails.best(),
            videoId = videoId,
            browseId = resolvedBrowseId,
        )
    }

    // ---- Detail pages -------------------------------------------------------

    /** An artist page: top songs, the release/carousel shelves below, and the
     *  header's own picture, name and stats. */
    data class ArtistPage(
        val songs: List<Song>,
        val sections: List<HomeShelf>,
        val thumbnailUrl: String?,
        val name: String?,
        val description: String?,
        val subscriberCountText: String?,
        val monthlyListenerCount: String?,
        val subscription: ArtistSubscriptionState?,
    )

    /**
     * Port of upstream's `parseArtistPage`. The first `musicShelfRenderer`
     * holds the top songs; carousels below become browsable sections. Rows
     * are credited to the artist by the page they sit on.
     */
    fun parseArtistPage(response: JsonObject): ArtistPage {
        val sections = response.o("contents")
            .o("singleColumnBrowseResultsRenderer").a("tabs")?.firstOrNull()
            .o("tabRenderer").o("content").o("sectionListRenderer").a("contents")
            .orEmpty()

        val songs = mutableListOf<Song>()
        val shelves = mutableListOf<HomeShelf>()
        val header = response["header"]
        // "Top songs" rows are billed by the page they sit on: the subtitle
        // beside them counts plays where a search row names the artist.
        val credit = Credits(artistName = artistName(header))

        sections.forEach { section ->
            section.o("musicShelfRenderer")?.let { shelf ->
                shelf.a("contents").orEmpty().forEach { row ->
                    parseResponsiveListItem(row.o("musicResponsiveListItemRenderer"), credit)
                        ?.let(songs::add)
                }
            }
            section.o("musicCarouselShelfRenderer")?.let { carousel ->
                val carouselHeader = carousel.o("header").o("musicCarouselShelfBasicHeaderRenderer")
                val title = carouselHeader.o("title").runs()
                if (VIDEO_WORD.containsMatchIn(title)) return@let
                val items = carousel.a("contents").orEmpty().mapNotNull {
                    parseTwoRowItem(it.o("musicTwoRowItemRenderer"))
                }.filter { it.browseId != null }
                if (title.isNotBlank() && items.isNotEmpty()) {
                    shelves += HomeShelf(title, items)
                }
            }
        }
        return ArtistPage(
            songs = songs,
            sections = shelves,
            thumbnailUrl = artistThumbnail(header),
            name = credit.artistName,
            description = parseDescription(response),
            subscriberCountText = subscriberCount(header),
            monthlyListenerCount = monthlyListeners(header),
            subscription = subscription(header),
        )
    }

    /** Read current signed-in subscribe state and target channel from the header action. */
    private fun subscription(header: JsonElement?): ArtistSubscriptionState? {
        val immersive = header.o("musicImmersiveHeaderRenderer") ?: return null
        val buttons = listOfNotNull(
            immersive.o("subscriptionButton2").o("subscribeButtonRenderer"),
            immersive.o("subscriptionButton").o("subscribeButtonRenderer"),
        )
        return buttons.firstNotNullOfOrNull { button ->
            val subscribed = (button["subscribed"] as? JsonPrimitive)?.booleanOrNull
                ?: return@firstNotNullOfOrNull null
            val channelId = button.s("channelId")
                ?: button.a("serviceEndpoints")?.firstNotNullOfOrNull { endpoint ->
                    endpoint.o("subscribeEndpoint").a("channelIds")
                        ?.firstOrNull().let { (it as? JsonPrimitive)?.contentOrNull }
                }
                ?: return@firstNotNullOfOrNull null
            ArtistSubscriptionState(channelId = channelId, subscribed = subscribed)
        }
    }

    /**
     * "1.2M subscribers" off the artist header's subscribe button — YouTube
     * ships two shapes of it, and the button carries the count under one of
     * three different keys across those shapes.
     */
    private fun subscriberCount(header: JsonElement?): String? {
        val immersive = header.o("musicImmersiveHeaderRenderer") ?: return null
        val button2 = immersive.o("subscriptionButton2").o("subscribeButtonRenderer")
        val button1 = immersive.o("subscriptionButton").o("subscribeButtonRenderer")
        return button1.o("longSubscriberCountText").labelText()
            ?: button1.o("shortSubscriberCountText").labelText()
            ?: button2.o("subscriberCountWithSubscribeText").labelText()
    }

    /** "3.4M monthly listeners", off the same header as [subscriberCount]. */
    private fun monthlyListeners(header: JsonElement?): String? =
        header.o("musicImmersiveHeaderRenderer").o("monthlyListenerCount").labelText()

    /** The name the page bills itself under. */
    private fun artistName(header: JsonElement?): String? {
        val renderer = header.o("musicImmersiveHeaderRenderer")
            ?: header.o("musicVisualHeaderRenderer")
            ?: return null
        return renderer.o("title").runs().takeIf { it.isNotBlank() }
    }

    /**
     * The artist's own picture, off whichever header shape came back — the
     * immersive header serves it as `thumbnail`, the visual header as
     * `foregroundThumbnail` over a banner.
     */
    private fun artistThumbnail(header: JsonElement?): String? {
        if (header == null) return null
        val immersive = header.o("musicImmersiveHeaderRenderer")
        val visual = header.o("musicVisualHeaderRenderer")
        return immersive.o("thumbnail").headerArtwork()
            ?: visual.o("foregroundThumbnail").headerArtwork()
            ?: visual.o("thumbnail").headerArtwork()
            ?: collectRenderers(header, "musicThumbnailRenderer").firstNotNullOfOrNull {
                it.o("thumbnail").a("thumbnails").best()
            }
    }

    private fun JsonElement?.headerArtwork(): String? {
        val container = this ?: return null
        return container.o("croppedSquareThumbnailRenderer").o("thumbnail").a("thumbnails").best()
            ?: container.a("thumbnails").best()
            ?: collectRenderers(container, "musicThumbnailRenderer").firstNotNullOfOrNull {
                it.o("thumbnail").a("thumbnails").best()
            }
    }

    /**
     * Walks the whole response collecting any `musicResponsiveListItemRenderer`
     * that carries a videoId. Layout-agnostic, so it survives the differences
     * between playlist and album pages.
     */
    fun collectSongsDeep(root: JsonElement): List<Song> {
        val out = LinkedHashMap<String, Song>()
        // A release's own rows are credited by its header, not one by one.
        val pageCredit = pageCredit(root)
        fun walk(node: JsonElement) {
            when (node) {
                is JsonObject -> {
                    node["musicResponsiveListItemRenderer"]?.let { renderer ->
                        parseResponsiveListItem(renderer as? JsonObject, pageCredit)
                            ?.let { out[it.videoId] = it }
                    }
                    node.values.forEach(::walk)
                }
                is JsonArray -> node.forEach(::walk)
                else -> Unit
            }
        }
        walk(root)
        return out.values.toList()
    }

    /** A playlist page's own tracks, plus suggested rows and the token for the rest. */
    data class PlaylistShelfPage(
        val songs: List<Song>,
        val continuation: String?,
        val suggested: List<Song> = emptyList(),
    )

    /**
     * Membership comes from the playlist shelf, not the whole page. A saved
     * occurrence has its own setVideoId; equal videoIds can be separate entries.
     * Rows without an edit identifier still belong when inside that shelf.
     * Returns null off a page with nothing
     * playlist-shaped in scope (an album), so callers fall back to the
     * generic walk.
     */
    fun parsePlaylistShelf(root: JsonElement): PlaylistShelfPage? {
        val contents = root.o("contents")
        val tabs = contents.o("singleColumnBrowseResultsRenderer").a("tabs")
            ?.mapNotNull { it.o("tabRenderer") }
        val scope = root.o("continuationContents")
            ?: contents.o("twoColumnBrowseResultsRenderer").o("secondaryContents")
            ?: (tabs?.singleOrNull { it.s("selected") == "true" } ?: tabs?.singleOrNull()).o("content")
        val playlist = if (scope != null) {
            collectRenderers(scope, "musicPlaylistShelfRenderer").firstOrNull()
                ?: scope.o("musicPlaylistShelfContinuation")
                ?: return null
        } else {
            // Albums can use the same append action. Only identify an appended
            // playlist from explicit occurrence IDs, never the action name alone.
            root.a("onResponseReceivedActions")?.mapNotNull { it.o("appendContinuationItemsAction") }
                ?.singleOrNull { action ->
                    action.a("continuationItems").orEmpty().any {
                        !it.o("musicResponsiveListItemRenderer").o("playlistItemData").s("playlistSetVideoId").isNullOrBlank()
                    }
                } ?: return null
        }

        val pageCredit = pageCredit(root)
        val songs = collectRenderers(playlist, "musicResponsiveListItemRenderer")
            .mapNotNull { parseResponsiveListItem(it, pageCredit) }
            .distinctBy { it.setVideoId?.let { id -> "set:$id" } ?: "video:${it.videoId}" }
        val savedVideoIds = songs.mapTo(mutableSetOf()) { it.videoId }
        val suggested = if (scope == null) emptyList() else collectRenderers(scope, "musicResponsiveListItemRenderer")
            .mapNotNull { parseResponsiveListItem(it, pageCredit) }
            .filter { it.setVideoId == null && it.videoId !in savedVideoIds }
            .distinctBy { it.videoId }
        // A short playlist has no next page, but its sibling recommendation
        // shelf often does. Never follow that token as saved playlist tracks.
        val token = continuationToken(playlist)
        return PlaylistShelfPage(songs, token, suggested)
    }

    /** Read only playlist members. An unrecognised response is not an empty playlist. */
    fun playlistMemberPage(root: JsonElement, continuation: Boolean): Pair<List<String>, String?> {
        val shelf = if (continuation) root.o("continuationContents").o("musicPlaylistShelfContinuation")
            else collectRenderers(root, "musicPlaylistShelfRenderer").singleOrNull()
        val appended = if (continuation && shelf == null)
            collectRenderers(root, "appendContinuationItemsAction").singleOrNull() else null
        // Empty owned playlists can have an explicit shelf with no contents field.
        if (!continuation && shelf != null && "contents" !in shelf &&
            "continuations" !in shelf && continuationToken(shelf) == null) return emptyList<String>() to null
        val contents = shelf.a("contents") ?: appended.a("continuationItems")
            ?: error("Could not verify playlist contents")
        val ids = contents.mapNotNull { item ->
            if (item.o("continuationItemRenderer") != null || item.o("messageRenderer") != null) return@mapNotNull null
            val row = item.o("musicResponsiveListItemRenderer") ?: error("Could not verify a playlist row")
            responsiveVideoId(row) ?: error("Could not identify a playlist item")
        }
        val container = shelf ?: checkNotNull(appended)
        val next = continuationToken(container)
        check(next != null || (collectRenderers(container, "continuationItemRenderer").isEmpty() &&
            collectRenderers(container, "nextContinuationData").isEmpty())) {
            "Could not read the next playlist page"
        }
        return ids to next
    }

    /** How an album or playlist page bills itself, off its own header. */
    data class BrowseHeader(
        val title: String,
        /** The line under it — "Album • Artist • 2024", or a playlist's blurb. */
        val subtitle: String,
        val thumbnailUrl: String?,
    )

    /** The title/credit/cover a release or playlist page calls itself by. */
    fun parseBrowseHeader(root: JsonElement): BrowseHeader? {
        val header = HEADER_RENDERERS.firstNotNullOfOrNull {
            collectRenderers(root, it).firstOrNull()
        } ?: return null
        val title = header.o("title").runs()
        if (title.isBlank()) return null
        val subtitle = header.o("straplineTextOne").runs()
            .ifBlank { header.o("subtitle").runs() }
        return BrowseHeader(
            title = title,
            subtitle = subtitle,
            thumbnailUrl = header.o("thumbnail").headerArtwork() ?: header.o("thumbnailRenderer").headerArtwork(),
        )
    }

    /**
     * The editorial blurb YouTube Music writes for a release or an artist —
     * "About the album" / "About the artist". Arrives as its own shelf
     * (`musicDescriptionShelfRenderer`) on a current-layout page, but also
     * turns up directly on the header itself on some responses.
     */
    fun parseDescription(root: JsonElement): String? {
        val shelf = collectRenderers(root, "musicDescriptionShelfRenderer")
            .firstOrNull()?.o("description").runs()
        if (shelf.isNotBlank()) return shelf
        return (HEADER_RENDERERS + "musicImmersiveHeaderRenderer")
            .firstNotNullOfOrNull { name ->
                collectRenderers(root, name).firstOrNull()
                    ?.o("description").runs().takeIf { it.isNotBlank() }
            }
    }

    // ---- Watch queue (AutoPlay radio) ---------------------------------------

    /** Tracks of a watch queue (`next` response) — the AutoPlay radio mix. */
    fun parseWatchQueue(root: JsonElement): List<Song> {
        val out = LinkedHashMap<String, Song>()
        collectRenderers(root, "playlistPanelVideoRenderer").forEach { renderer ->
            val videoId = renderer.s("videoId")?.takeIf { it.isNotBlank() } ?: return@forEach
            val title = renderer.o("title").runs()
            if (title.isBlank()) return@forEach
            // The byline packs artist, views and likes into one run list;
            // only the leading runs before the first bullet are the credit.
            val bylineRuns = renderer.o("longBylineText").a("runs").orEmpty()
            val byline = bylineRuns.map { it.s("text").orEmpty() }
            val artist = byline.takeWhile { !it.contains("•") }.joinToString("").trim()
            val credits = creditsOf(bylineRuns)
            out[videoId] = Song(
                videoId = videoId,
                title = title,
                artist = artist.ifBlank { "Unknown artist" },
                thumbnailUrl = renderer.o("thumbnail").a("thumbnails").best(),
                durationText = renderer.o("lengthText").runs().takeIf { it.isNotBlank() },
                artistId = credits.artistId,
                albumId = credits.albumId,
                albumName = credits.albumName,
                // A catalogue track is credited "Artist • Album • Year"; the
                // matching music video is "Artist • 417M views • 2.4M likes".
                isVideo = byline.any {
                    it.contains("views", ignoreCase = true) || JAPANESE_VIEWS.matches(it.trim())
                },
            )
        }
        return out.values.toList()
    }

    // ---- Account ------------------------------------------------------------

    /**
     * The account header buried in the `account_menu` popup. Not every client
     * gets an `email` back — some return only the @handle — so whichever is
     * present is used as the secondary line.
     */
    fun parseAccount(response: JsonElement): Account? {
        val header = collectRenderers(response, "activeAccountHeaderRenderer").firstOrNull()
            ?: return null
        val name = header.o("accountName").runs()
        if (name.isBlank()) return null
        val email = header.o("email").runs()
            .ifBlank { header.o("email").s("simpleText").orEmpty() }
            .ifBlank { header.o("channelHandle").runs() }
        return Account(
            name = name,
            email = email,
            photoUrl = header.o("accountPhoto").a("thumbnails").best(),
        )
    }

    fun parseSongMenu(root: JsonElement, videoId: String): SongMenu? {
        if (videoId.isBlank() || isSignedOutResponse(root)) return null
        // WEB_REMIX may put the only rating on a player action above the queue.
        // A targetless button inherits the current endpoint or its own queue row.
        val currentId = root.o("currentVideoEndpoint").o("watchEndpoint").s("videoId")
        val playerRating = root.o("playerOverlays").o("playerOverlayRenderer").a("actions").orEmpty()
            .firstNotNullOfOrNull { it.o("likeButtonRenderer").ratingFor(videoId, currentId) }
        val row = collectRenderers(root, "playlistPanelVideoRenderer")
            .firstOrNull { it.s("videoId") == videoId }
        if (row == null) return playerRating?.let { SongMenu(likeStatus = it.name) }
        val likeStatus = playerRating ?: row.o("menu")?.let { menu ->
            collectRenderers(menu, "likeButtonRenderer").firstNotNullOfOrNull { it.ratingFor(videoId, videoId) }
        }
        val toggle = collectRenderers(row, "toggleMenuServiceItemRenderer")
            .firstOrNull { it.feedbackToken("defaultServiceEndpoint") != null && it.isLibraryToggle }
        val defaultAdds = toggle.o("defaultIcon").s("iconType") == "LIBRARY_ADD"
        val defaultToken = toggle.feedbackToken("defaultServiceEndpoint")
        val toggledToken = toggle.feedbackToken("toggledServiceEndpoint")
        return SongMenu(
            likeStatus = likeStatus?.name,
            inLibrary = toggle != null && !defaultAdds,
            addToLibraryToken = if (defaultAdds) defaultToken else toggledToken,
            removeFromLibraryToken = if (defaultAdds) toggledToken else defaultToken,
        )
    }

    private fun JsonObject?.ratingFor(videoId: String, enclosingId: String?): LikeStatus? {
        if (this == null) return null
        val targetId = if ("target" in this) o("target").s("videoId") else enclosingId
        if (targetId != videoId) return null
        val status = s("likeStatus")
        return LikeStatus.entries.firstOrNull { it.name == status }
    }

    internal fun isSignedOutResponse(root: JsonElement): Boolean {
        // A guest watch response can still contain an explicit INDIFFERENT button.
        val context = root.o("responseContext")
        if (context.o("mainAppWebResponseContext").s("loggedOut") == "true") return true
        return context.a("serviceTrackingParams").orEmpty().any { service ->
            service.s("service") == "GFEEDBACK" && service.a("params").orEmpty().any {
                it.s("key") == "logged_in" && it.s("value") == "0"
            }
        }
    }

    private fun JsonElement?.feedbackToken(endpoint: String): String? =
        this.o(endpoint).o("feedbackEndpoint").s("feedbackToken")

    private val JsonElement?.isLibraryToggle: Boolean
        get() = LIBRARY_ICONS.any {
            o("defaultIcon").s("iconType") == it || o("toggledIcon").s("iconType") == it
        }

    private val LIBRARY_ICONS = setOf("LIBRARY_ADD", "LIBRARY_REMOVE", "LIBRARY_SAVED")

    fun parseLibraryState(root: JsonElement): LibraryState? {
        val buttons = collectRenderers(root, "musicResponsiveHeaderRenderer")
            .firstOrNull()
            .a("buttons")
            .orEmpty()
        val save = buttons.firstNotNullOfOrNull {
            it.o("toggleButtonRenderer")?.takeIf { b -> b.isSaveToggle }
        } ?: return null
        if (save.s("isDisabled") == "true") return null
        val play = buttons.firstNotNullOfOrNull {
            it.o("musicPlayButtonRenderer").o("playNavigationEndpoint")
        }
        return LibraryState(
            playlistId = play.o("watchPlaylistEndpoint").s("playlistId")
                ?: play.o("watchEndpoint").s("playlistId")
                ?: return null,
            saved = save.s("isToggled") == "true",
        )
    }

    private val JsonElement?.isSaveToggle: Boolean
        get() = o("defaultIcon").s("iconType") == "BOOKMARK_BORDER" ||
            o("toggledIcon").s("iconType") == "BOOKMARK"

    fun parsePlaylistOwned(root: JsonElement): Boolean? {
        if (collectRenderers(root, "musicEditablePlaylistDetailHeaderRenderer").isNotEmpty()) {
            return true
        }
        val header = collectRenderers(root, "musicResponsiveHeaderRenderer").firstOrNull()
            ?: return null
        if (collectRenderers(header, "menuNavigationItemRenderer")
                .any { it.o("icon").s("iconType") in OWNER_ICONS }
        ) {
            return true
        }
        return header.a("buttons").orEmpty().none { it.o("toggleButtonRenderer").isSaveToggle }
    }

    private val OWNER_ICONS = setOf("DELETE", "EDIT")

    fun parseUserPlaylists(root: JsonElement): List<UserPlaylist> =
        parseLibraryItems(root).mapNotNull { item ->
            val browseId = item.browseId ?: return@mapNotNull null
            if (!browseId.startsWith("VL")) return@mapNotNull null
            if (NOT_EDITABLE.any { browseId.startsWith("VL$it") }) return@mapNotNull null
            UserPlaylist(
                playlistId = browseId.removePrefix("VL"),
                title = item.title,
                subtitle = item.subtitle,
                thumbnailUrl = item.thumbnailUrl,
            )
        }

    private val NOT_EDITABLE = listOf("LM", "SE", "RD", "OLAK", "MPRE")

    // ---- Filter scope -------------------------------------------------------

    /** Serialized params for a search scope, from the shared model's table. */
    /**
     * The search parameters for one filter, or null for the mixed page.
     *
     * Null is meaningful rather than a fallback: it is what asks for YouTube
     * Music's unfiltered page, which is the only page that promotes a card and the
     * only one that carries artists and playlists at all. Defaulting an unknown
     * name to Songs would quietly turn a "Videos" search into a Songs one, which
     * looks like the filter having no effect.
     */
    fun paramsFor(scope: String): String? = when (scope.lowercase()) {
        "all" -> SearchFilter.ALL.params
        "albums" -> SearchFilter.ALBUMS.params
        "artists" -> SearchFilter.ARTISTS.params
        "playlists" -> SearchFilter.PLAYLISTS.params
        "videos" -> SearchFilter.VIDEOS.params
        "songs" -> SearchFilter.SONGS.params
        else -> SearchFilter.ALL.params
    }

    private val DURATION = Regex("""\d+:\d{2}""")

    // ---- Promoted search cards ---------------------------------------------

    /**
     * A promoted card that is a track.
     *
     * Reads the same fields as [parseResponsiveListItem] but from a different
     * shape, because a card is a header with its own title rather than a
     * two-column row. The two cannot be one function: the card's title is a bare
     * `title` and its credits hang off the subtitle's runs, where a row's are in
     * `flexColumns`.
     */
    private fun parseCardShelfSong(renderer: JsonObject): Song? {
        val videoId = renderer.o("onTap").o("watchEndpoint").s("videoId") ?: return null
        val title = renderer.o("title").runs()
        if (title.isBlank()) return null

        val subtitleRuns = renderer.o("subtitle").a("runs").orEmpty()
        val subtitle = subtitleRuns.joinToString("") { it.s("text").orEmpty() }
        val parts = subtitle.split(" • ").filter { it.isNotBlank() }
        val duration = parts.lastOrNull()?.takeIf { it.matches(DURATION) }
        val rowType = parts.firstNotNullOfOrNull(::mediaType)
        val credits = creditsOf(subtitleRuns)
        val creditedArtists = artistNamesFromRuns(subtitleRuns)
        val artist = parts.firstOrNull {
            !it.matches(DURATION) && mediaType(it) == null && !it.matches(TALLY)
        }
        val thumbnails = renderer.o("thumbnail").o("musicThumbnailRenderer")
            .o("thumbnail").a("thumbnails")

        return Song(
            videoId = videoId,
            title = title,
            artist = creditedArtists
                ?: credits.artistName?.takeIf { it.isNotBlank() }
                ?: artist
                ?: "Unknown artist",
            thumbnailUrl = thumbnails.best(),
            durationText = duration,
            artistId = credits.artistId,
            albumId = credits.albumId,
            albumName = credits.albumName,
            // A card whose artwork is not square is a video's, and the mixed page
            // is music-only.
            isVideo = rowType == "video" || thumbnails.isNotSquare(),
            isExplicit = renderer["subtitleBadges"].hasExplicitBadge(),
        )
    }

    /**
     * Who the rows inside a promoted card are by, or null when the card is not one
     * that bills them.
     *
     * An artist card is a header with a track list under it: searching "mc stan"
     * promotes the artist and hangs three of their songs off the card, and those
     * rows say only "Song • 3:16" — the credit is on the card, stated once, so
     * every row read on its own came back as "Unknown artist".
     *
     * Only artist cards, which is why this reads `onTap` rather than the subtitle.
     * A song or video card's rows are *related* uploads rather than its own —
     * "Shape of You" promotes the track and lists a dance cover and a
     * choreography video under it, by other people entirely — so lending them the
     * card's credit would put the wrong name on rows that were not missing one.
     */
    private fun cardShelfCredit(card: JsonObject): Credits? {
        val onTap = card.o("onTap")
        if (onTap.o("watchEndpoint").s("videoId") != null) return null
        val endpoint = browseEndpoint(onTap, card.o("title")) ?: return null
        if (browseEndpointType(endpoint) != BrowseType.ARTIST) return null
        val name = card.o("title").runs().takeIf { it.isNotBlank() } ?: return null
        // Deliberately no album: the card says who the song is by and nothing about
        // which release it came off, and a guess there would show up as a wrong
        // "go to album" in the row's own long-press menu.
        return Credits(artistId = endpoint.s("browseId"), artistName = name)
    }

    /**
     * An artist, album or playlist card, which uses the same promoted-search
     * container as a song.
     */
    private fun parseCardShelfBrowse(renderer: JsonObject): BrowseItem? {
        val endpoint = browseEndpoint(renderer.o("onTap"), renderer.o("title")) ?: return null
        val browseId = endpoint.s("browseId") ?: return null
        val type = browseEndpointType(endpoint)
        val title = renderer.o("title").runs()
        if (title.isBlank()) return null
        val subtitle = renderer.o("subtitle").runs()
        // A card whose own title or subtitle says "video" is a video, and the
        // mixed page is music-only.
        if (type != BrowseType.ARTIST &&
            (VIDEO_WORD.containsMatchIn(title) || VIDEO_WORD.containsMatchIn(subtitle))
        ) return null
        return BrowseItem(
            browseId = browseId,
            title = title,
            subtitle = subtitle,
            thumbnailUrl = renderer.o("thumbnail").o("musicThumbnailRenderer")
                .o("thumbnail").a("thumbnails").best(),
            type = type,
        )
    }

    /**
     * Every name in the artist segment, including names without a browse link.
     * YouTube alternates name and separator runs inside a bullet-delimited
     * segment, but only some names are guaranteed to carry an artist endpoint.
     */
    private fun artistNamesFromRuns(runs: List<JsonElement>): String? {
        val groups = mutableListOf<MutableList<JsonElement>>(mutableListOf())
        runs.forEach { run ->
            if (run.s("text")?.trim() == "•") {
                groups += mutableListOf<JsonElement>()
            } else {
                groups.last() += run
            }
        }
        val artistGroup = groups.firstOrNull { group ->
            group.any { run ->
                val pageType = run.o("navigationEndpoint").o("browseEndpoint")
                    .o("browseEndpointContextSupportedConfigs")
                    .o("browseEndpointContextMusicConfig").s("pageType").orEmpty()
                "ARTIST" in pageType
            }
        } ?: return null
        return artistGroup.mapIndexedNotNull { index, run ->
            if (index % 2 != 0) return@mapIndexedNotNull null
            run.s("text")?.trim()?.takeIf { it.isNotBlank() }
        }.distinct().joinToString(", ").ifBlank { null }
    }

    /**
     * The credit out of a shelf card's subtitle, which reads "Song • Chelsea
     * Wolfe" rather than just the artist. Same split as [parseResponsiveListItem]'s
     * subtitle, so a "Song" or "Single" heading drops out the same way.
     */
    fun artistFromSubtitle(subtitle: String): String {
        val parts = subtitle.split(" • ").map(String::trim).filter { it.isNotBlank() }
        return parts.firstOrNull {
            mediaType(it) == null && !it.matches(TALLY) && !it.matches(DURATION) &&
                !it.equals("Unknown artist", ignoreCase = true) && it != "不明なアーティスト"
        }.orEmpty()
    }

    /** Some search results carry the artist link on the title instead of the container. */
    private fun browseEndpoint(navigation: JsonObject?, title: JsonObject?): JsonObject? =
        navigation.o("browseEndpoint")?.takeIf { !it.s("browseId").isNullOrBlank() }
            ?: title.a("runs").orEmpty().firstNotNullOfOrNull { run ->
                run.o("navigationEndpoint").o("browseEndpoint")?.takeIf {
                    !it.s("browseId").isNullOrBlank() && browseEndpointType(it) == BrowseType.ARTIST
                }
            }

    private fun browseEndpointType(endpoint: JsonObject): BrowseType {
        val pageType = endpoint.o("browseEndpointContextSupportedConfigs")
            .o("browseEndpointContextMusicConfig").s("pageType").orEmpty()
        return when {
            "ALBUM" in pageType -> BrowseType.ALBUM
            "PLAYLIST" in pageType -> BrowseType.PLAYLIST
            "ARTIST" in pageType || endpoint.s("browseId")?.startsWith("UC") == true -> BrowseType.ARTIST
            else -> BrowseType.OTHER
        }
    }

    private const val JAPANESE_COUNT = """[\d.,]+\s*(?:万|億)?\s*"""
    private val JAPANESE_VIEWS = Regex(
        """$JAPANESE_COUNT(?:回視聴|回再生)|(?:視聴回数|再生回数)\s*[:：]?\s*${JAPANESE_COUNT}回?""",
    )
    private val TALLY = Regex(
        """(?:[\d.,]+\s*[KMB]?\s+(?:plays|views|likes|songs|tracks|subscribers|""" +
            """hours?|minutes?|seconds?)\b.*|(?:視聴回数|再生回数)\s*[:：]?\s*${JAPANESE_COUNT}回?|""" +
            """$JAPANESE_COUNT(?:回(?:視聴|再生)?|曲|件|人|時間|分|秒|いいね))""",
        RegexOption.IGNORE_CASE,
    )
    private val TYPE_WORDS = setOf(
        "song", "video", "album", "single", "ep", "artist",
        "playlist", "podcast", "episode",
    )
    private val JAPANESE_TYPE_WORDS = mapOf(
        "曲" to "song", "楽曲" to "song", "動画" to "video", "ミュージック ビデオ" to "video",
        "アルバム" to "album", "シングル" to "single", "アーティスト" to "artist",
        "プレイリスト" to "playlist", "ポッドキャスト" to "podcast", "エピソード" to "episode",
    )
    private fun mediaType(label: String): String? =
        label.trim().lowercase().let { JAPANESE_TYPE_WORDS[it] ?: it.takeIf(TYPE_WORDS::contains) }

    private val VIDEO_WORD = Regex("""\bvideos?\b|^(?:ミュージック\s*)?ビデオ$|^動画$""", RegexOption.IGNORE_CASE)

    /**
     * Whether this element carries an explicit-content badge, or null if it says
     * nothing either way.
     *
     * Tri-state, and null is the common answer: a promoted card often carries no
     * badge row at all, which is not the same as a badge that says "clean". The
     * cross-source matcher distinguishes the two — it rejects a candidate whose
     * stated edition contradicts the target's and accepts one that has simply made
     * no claim — so reading a missing badge as "clean" would have it refuse
     * matches it should accept.
     */
    private fun JsonElement?.hasExplicitBadge(): Boolean? {
        val element = this ?: return null
        val badges = (element as? JsonObject)?.a("subtitleBadges").orEmpty()
        if (badges.isEmpty()) return null
        val explicit = badges.any { badge ->
            val icon = badge.o("musicInlineBadgeRenderer").s("icon")
            icon?.contains("EXPLICIT", ignoreCase = true) == true
        }
        return if (explicit) true else null
    }
    private val YEAR = Regex("""\d{4}""")
    private val RELEASE_TYPES = setOf("album", "single", "ep")
    private val HEADER_RENDERERS = listOf(
        "musicResponsiveHeaderRenderer",
        "musicDetailHeaderRenderer",
    )

    /** Header lines that name the artist, in either header shape. */
    private val HEADER_CREDIT_LINES = listOf("straplineTextOne", "subtitle")
}

// ---- Tiny JSON navigation helpers (null-safe, never throw) ------------------

internal fun JsonElement?.o(key: String): JsonObject? =
    (this as? JsonObject)?.get(key) as? JsonObject

internal fun JsonElement?.a(key: String): JsonArray? =
    (this as? JsonObject)?.get(key) as? JsonArray

internal fun JsonElement?.s(key: String): String? =
    ((this as? JsonObject)?.get(key) as? JsonPrimitive)?.contentOrNull

internal fun JsonElement?.runs(): String =
    this.a("runs")?.joinToString("") { it.s("text").orEmpty() }.orEmpty()

private fun JsonElement?.labelText(): String? =
    runs().ifBlank { s("simpleText").orEmpty() }.trim().takeIf { it.isNotEmpty() }

/** Choose among renditions of the same image. On a tie, keep the provider's last usable URL. */
internal fun JsonArray?.best(): String? {
    var bestUrl: String? = null
    var bestArea = -1L
    for (thumbnail in this.orEmpty()) {
        val url = (thumbnail as? JsonObject)?.get("url") as? JsonPrimitive ?: continue
        if (!url.isString || url.content.isBlank()) continue
        val width = thumbnail.s("width")?.toIntOrNull()?.coerceAtLeast(0) ?: 0
        val height = thumbnail.s("height")?.toIntOrNull()?.coerceAtLeast(0) ?: 0
        val area = width.toLong() * height
        if (area >= bestArea) {
            bestArea = area
            bestUrl = url.content
        }
    }
    return bestUrl
}

internal fun JsonArray?.isNotSquare(): Boolean {
    val last = this?.lastOrNull()
    val width = last.s("width")?.toDoubleOrNull() ?: return false
    val height = last.s("height")?.toDoubleOrNull() ?: return false
    if (width <= 0 || height <= 0) return false
    return width / height !in 0.85..1.15
}
