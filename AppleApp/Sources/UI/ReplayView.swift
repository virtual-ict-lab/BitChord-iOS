import SwiftUI
import BitChordShared
import UniformTypeIdentifiers

enum ReplayStoryPage: Int, CaseIterable, Identifiable {
    case intro, minutes, artists, songs, albums, genres, habits, summary
    var id: Int { rawValue }
}

struct ReplayHeroCard: Identifiable {
    var label: String
    var value: String
    var detail: String?
    var artwork: String?
    var page: ReplayStoryPage
    var id: String { label }
}

/// Replay numbers for one `ListeningPeriod` — songs, artists, albums, genres,
/// minutes, and stories all come from `ListeningStore.summary(period:)`.
struct ReplayModel {
    var period: ListeningPeriod
    var summary: ReplaySummary
    var memberSince: String?
    var holder: String

    @MainActor
    func entry(for t: ListeningStore.Track, controller: PlaybackController) -> QueueEntry? {
        if WebDavBridge.shared.isRemoteId(videoId: t.id) {
            return webDAVEntry(for: t)
        }
        if let entry = controller.queue.first(where: { $0.id == t.id }) { return entry }
        if let local = LocalLibrary.shared.tracks.first(where: { $0.id == t.id }) { return QueueEntry.from(local) }
        if t.id.hasPrefix("src:") || t.id.hasPrefix("saavn:") {
            return QueueEntry(id: t.id, title: t.title, artist: t.artist, source: t.id,
                              thumbnailUrl: t.art, albumName: t.album, isLocal: false,
                              artistId: t.artistId, albumId: t.albumId)
        }
        let entry = QueueEntry.youtube(videoId: t.id, title: t.title, artist: t.artist, thumbnailUrl: t.art,
                                       albumName: t.album, artistId: t.artistId, albumId: t.albumId)
        return entry.catalogueRatingID == nil ? nil : entry
    }

    @MainActor
    private func webDAVEntry(for track: ListeningStore.Track) -> QueueEntry? {
        let store = WebDavStore.shared
        guard let fileURL = WebDavBridge.shared.fileUrlOf(videoId: track.id) else { return nil }
        return track.replayWebDAVEntry(fileURL: fileURL, shareURL: store.url,
                                       listed: store.albums.contains { album in
                                           album.songs.contains { $0.videoId == track.id && $0.localPath == fileURL }
                                       })
    }

    @MainActor
    func loadReplayListingIfNeeded(limit: Int) async {
        let store = WebDavStore.shared
        guard store.isConfigured, summary.songs.prefix(limit).contains(where: {
            WebDavBridge.shared.isRemoteId(videoId: $0.id) && webDAVEntry(for: $0) == nil
        }) else { return }
        await store.load()
    }

    var cards: [ReplayHeroCard] {
        var list: [ReplayHeroCard] = [
            ReplayHeroCard(
                label: "Minutes listened",
                value: Self.grouped(summary.minutes),
                detail: "\(summary.totalPlays) plays · \(summary.label)",
                artwork: summary.songs.first?.art,
                page: .minutes
            )
        ]
        if let artist = summary.artists.first {
            list.append(ReplayHeroCard(
                label: "Top artist",
                value: artist.name,
                detail: "\(Self.formatListening(artist.ms)) · \(artist.plays) plays",
                artwork: summary.songs.first { $0.artist == artist.name }?.art,
                page: .artists
            ))
        }
        if let song = summary.songs.first {
            list.append(ReplayHeroCard(
                label: "Top song",
                value: song.title,
                detail: "\(song.artist) · \(song.plays) plays",
                artwork: song.art,
                page: .songs
            ))
        }
        if let album = summary.albums.first {
            list.append(ReplayHeroCard(
                label: "Top album",
                value: album.name,
                detail: "\(Self.formatListening(album.ms)) · \(album.plays) plays",
                artwork: summary.songs.first { $0.album == album.name }?.art,
                page: .albums
            ))
        }
        return list
    }

    static func load(period: ListeningPeriod, holder: String, referenceDate: Date = AnnualReplaySeason.today) -> ReplayModel {
        let includeGenres = PlatformSettings.shared.getBoolean(key: "replay_genres", default: true)
        let summary = ListeningStore.shared.summary(period: period, includeGenres: includeGenres, now: referenceDate)
        return ReplayModel(
            period: period,
            summary: summary,
            memberSince: formatSince(summary.since),
            holder: holder
        )
    }

    private static func formatSince(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        let parts = raw.split(separator: "-")
        guard parts.count >= 2, let y = Int(parts[0]), let m = Int(parts[1]) else { return raw }
        return String(format: "%02d/%02d", m, y % 100)
    }

    static func formatListening(_ ms: Double) -> String {
        let minutes = Int(ms / 60_000)
        if minutes < 60 { return "\(minutes) min" }
        if minutes < 1_440 { return "\(minutes / 60) hr \(minutes % 60) min" }
        return "\(grouped(minutes)) min"
    }

    static func grouped(_ value: Int) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        return formatter.string(from: NSNumber(value: value)) ?? "\(value)"
    }

    /// The hour of the day with the most listening, or nil when the period has
    /// no listening in it at all. The index is the bucket, so it is already the
    /// 0..23 hour rather than a minute-of-day or an offset into the array.
    static func peakHourIndex(_ hours: [Double]) -> Int? {
        guard let (index, value) = hours.enumerated().max(by: { $0.element < $1.element }),
              value > 0 else { return nil }
        return index % 24
    }

    /// Upstream `formatHour`: the two hours with names of their own, so the
    /// sentence reads "around midnight" rather than "around 12 AM".
    static func formatHour(_ hour: Int) -> String {
        switch hour {
        case 0: return "midnight"
        case 12: return "midday"
        case 1...11: return "\(hour) AM"
        default: return "\(hour - 12) PM"
        }
    }

    /// Upstream `formatDay`: `2026-08-14` as "14 August" in the user's locale.
    ///
    /// A year of 2000 is a placeholder that only has to be a leap year, so
    /// February 29 survives the round trip. Anything that is not a date comes
    /// back as it arrived — upstream's own fallback, and the reason this is not
    /// a thrown error: a malformed day should not cost the user the section.
    static func formatDay(_ iso: String) -> String {
        let parts = iso.split(separator: "-")
        guard parts.count == 3, let month = Int(parts[1]), let day = Int(parts[2]) else { return iso }
        let formatter = DateFormatter()
        formatter.locale = .current
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "d MMMM"
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = formatter.timeZone
        var components = DateComponents()
        formatter.calendar = calendar
        components.year = 2000
        components.month = month
        components.day = day
        guard let date = calendar.date(from: components) else { return iso }
        return formatter.string(from: date)
    }
}

struct ReplayView: View {
    @Environment(\.dismiss) private var dismiss
    private let seasonalDetails: Bool
    private let close: (() -> Void)?
    @Environment(PlaybackController.self) private var controller
    @Environment(AppModel.self) private var appModel
    @Environment(AuthController.self) private var auth
    @State private var period: ListeningPeriod = .thisYear
    @State private var model: ReplayModel
    @State private var storyPage: ReplayStoryPage?
    @State private var shareItem: ReplayShareItem?

    init(annualSnapshot: ReplayModel? = nil, close: (() -> Void)? = nil) {
        self.close = close
        seasonalDetails = annualSnapshot != nil
        _model = State(initialValue: annualSnapshot ?? ReplayModel.load(period: .thisYear, holder: ""))
    }

    var body: some View {
        NavigationStack {
            Group {
                if model.summary.isEmpty {
                    VStack {
                        if !seasonalDetails { periodPicker }
                        EmptyStateView(
                            icon: Image(.bchClock),
                            title: "Your Replay is growing",
                            subtitle: emptyCopy,
                            buttonTitle: nil, action: nil
                        )
                    }
                } else {
                    replayPage
                }
            }
            .navigationTitle("Replay")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", action: close ?? { dismiss() })
                }
                if !model.summary.isEmpty {
                    ToolbarItem(placement: .primaryAction) {
                        Button("Share", systemImage: "square.and.arrow.up") {
                            shareItem = ReplayShareItem(model: model, page: nil)
                        }
                    }
                }
            }
            .onAppear {
                guard !seasonalDetails else { return }
                reload()
                // A library hero card asked for its chart: consumed one-shot
                // so reopening Replay later starts at the main page again.
                if let page = appModel.replayInitialPage {
                    appModel.replayInitialPage = nil
                    storyPage = page
                }
            }
            .task(id: "\(model.period.rawValue):\(WebDavStore.shared.configurationRevision)") {
                await model.loadReplayListingIfNeeded(limit: 10)
            }
            .onChange(of: period) { _, _ in reload() }
            .task(id: model.period) {
                guard !seasonalDetails, ArtistFacts.genresEnabled else { return }
                await loadGenres()
            }
            .modifier(ReplayStoriesPresentation(
                storyPage: $storyPage,
                shareItem: $shareItem,
                model: model,
                seasonalDetails: seasonalDetails
            ))
            .sheet(item: $shareItem) { item in
                ReplayShareSheet(item: item)
            }
        }
        .environment(\.colorScheme, .dark)
    }

    private var emptyCopy: LocalizedStringKey {
        switch period {
        case .thisWeek: "Nothing from this week yet. Play a few songs and it will fill in."
        case .thisMonth: "There isn't much from this month yet. Play a few songs and it will fill in."
        case .thisYear: "Play a few songs this year and this page will fill in with minutes, top tracks and artists."
        case .allTime: "Play a few songs and this page will fill in with minutes, top tracks and artists."
        }
    }

    private var replayPage: some View {
        ZStack {
            MeshBackdrop(seed: model.summary.songs.first?.title.hashValue ?? 0)
                .ignoresSafeArea()
            LinearGradient(
                colors: [.black.opacity(0.30), .black.opacity(0.72), .black.opacity(0.88)],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Replay")
                            .font(.largeTitle.weight(.heavy))
                            .foregroundStyle(.white)
                        Text(model.summary.label)
                            .font(.title3)
                            .foregroundStyle(.white.opacity(0.6))
                        if !seasonalDetails { periodPicker }
                    }
                    .padding(.horizontal, 24)

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 12) {
                            ForEach(model.cards) { card in
                                ReplayCreditCardView(
                                    card: card,
                                    holder: model.holder,
                                    memberSince: model.memberSince
                                ) {
                                    storyPage = card.page
                                }
                                .frame(width: 300)
                            }
                        }
                        .padding(.horizontal, 24)
                    }

                    Button {
                        storyPage = .intro
                    } label: {
                        actionRow(system: "rectangle.stack", title: "View Replay stories")
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 24)

                    chart("Top songs", rows: model.summary.songs.prefix(10).map {
                        ReplayChartRow(id: $0.id, title: $0.title, subtitle: $0.artist, art: $0.art, ms: $0.ms)
                    }) { row in
                        if let song = model.summary.songs.first(where: { $0.id == row.id }),
                           let entry = model.entry(for: song, controller: controller) {
                            controller.play([entry], at: 0)
                        }
                    }
                    chart("Top artists", rows: model.summary.artists.prefix(10).map {
                        ReplayChartRow(
                            id: $0.id, title: $0.name,
                            subtitle: $0.sub, art: $0.art, ms: $0.ms
                        )
                    }, circular: true) { row in
                        if let artist = model.summary.artists.first(where: { $0.id == row.id }), let id = artist.browseId {
                            appModel.pendingDetail = .detail(browseId: id, title: artist.name)
                        }
                    }
                    chart("Top albums", rows: model.summary.albums.prefix(10).map {
                        ReplayChartRow(
                            id: $0.id, title: $0.name,
                            subtitle: $0.sub, art: $0.art, ms: $0.ms
                        )
                    }) { row in
                        if let album = model.summary.albums.first(where: { $0.id == row.id }), let id = album.browseId {
                            appModel.pendingDetail = .detail(browseId: id, title: album.name)
                        }
                    }
                    if !model.summary.genres.isEmpty {
                        chart("Top genres", rows: model.summary.genres.prefix(10).map {
                            ReplayChartRow(
                                id: $0.id, title: $0.name,
                                subtitle: nil, art: nil, ms: $0.ms
                            )
                        }) { _ in }
                    }

                    listeningShape

                    Button {
                        shareItem = ReplayShareItem(model: model, page: nil)
                    } label: {
                        actionRow(system: "square.and.arrow.up", title: "Share my Replay")
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 24)
                    .padding(.bottom, 28)
                }
                .padding(.top, 12)
            }
        }
    }

    private var periodPicker: some View {
        HStack(spacing: 2) {
            ForEach([ListeningPeriod.thisWeek, .thisMonth, .thisYear, .allTime]) { item in
                Button {
                    Haptics.play(.select)
                    period = item
                } label: {
                    Text(item.chip)
                        .font(.caption.weight(.bold))
                        .foregroundStyle(period == item ? .black : .white.opacity(0.75))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(period == item ? Color.white.opacity(0.92) : Color.clear, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    /// Upstream `Habits`: the three distinct counts as tiles, then the two
    /// sentences the tiles cannot say. Both notes are conditional — a period
    /// with no listening at all has neither an hour nor a day, and upstream
    /// omits the line rather than printing a zero it cannot mean.
    private var listeningShape: some View {
        let summary = model.summary
        let peak = ReplayModel.peakHourIndex(summary.hourOfDay)
        return VStack(alignment: .leading, spacing: 10) {
            Text("Your listening pattern")
                .font(.title2.weight(.heavy))
                .foregroundStyle(.white)
                .padding(.top, 8)

            HStack(spacing: 10) {
                statTile("Songs", summary.distinctSongs)
                statTile("Artists", summary.distinctArtists)
                statTile("Albums", summary.distinctAlbums)
            }

            if let peak {
                note("You listen most around \(ReplayModel.formatHour(peak)).")
            }
            if let day = summary.busiestDay, summary.busiestDayMs > 0 {
                note("Your biggest day was \(ReplayModel.formatDay(day)) with \(ReplayModel.formatListening(summary.busiestDayMs)) of listening.")
            }
        }
        .padding(.horizontal, 24)
    }

    private func statTile(_ label: String, _ value: Int) -> some View {
        VStack(spacing: 2) {
            Text(ReplayModel.grouped(value))
                .font(.title2.weight(.heavy))
                .foregroundStyle(.white)
            Text(label)
                .font(.caption2)
                .tracking(1)
                .foregroundStyle(.white.opacity(0.55))
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 14)
        .background(.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.subheadline)
            .foregroundStyle(.white.opacity(0.6))
    }

    private func actionRow(system: String, title: String) -> some View {
        HStack {
            Image(systemName: system)
            Text(LocalizedStringKey(title)).font(.body.weight(.semibold))
            Spacer()
        }
        .foregroundStyle(.white)
        .padding(14)
        .background(.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func chart(_ title: String, rows: [ReplayChartRow], circular: Bool = false, onTap: @escaping (ReplayChartRow) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.title3.weight(.bold))
                .foregroundStyle(.white)
                .padding(.horizontal, 24)
            let times = rows.map(\.ms)
            ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                Button { onTap(row) } label: {
                    HStack(spacing: 12) {
                        Text("\(AnnualReplayPage.rank(index, times: times))")
                            .font(.callout.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.white.opacity(0.45))
                            .frame(width: 22)
                        if circular {
                            Circle().fill(.white.opacity(0.12)).frame(width: 40, height: 40)
                                .overlay {
                                    ArtworkView(url: row.art, data: nil, side: 40)
                                        .clipShape(Circle())
                                }
                        } else if row.art != nil {
                            ArtworkView(url: row.art, data: nil, side: 40)
                                .clipShape(.rect(cornerRadius: 6, style: .continuous))
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(row.title).foregroundStyle(.white).lineLimit(1)
                            if let subtitle = row.subtitle, !subtitle.isEmpty {
                                Text(subtitle).font(.caption).foregroundStyle(.white.opacity(0.6)).lineLimit(1)
                            }
                        }
                        Spacer()
                        Text("\(Int(row.ms / 60_000))m")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.white.opacity(0.55))
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 4)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func reload() {
        let name = auth.accountName ?? ""
        model = ReplayModel.load(period: period, holder: name.isEmpty ? "You" : name)
    }

    private func loadGenres() async {
        let requested = model.period
        let artists = model.summary.artists.map(\.name)
        if requested != .thisYear { await ArtistFacts.shared.warmup(artists: artists) }
        var map: [String: [String]] = [:]
        for name in artists {
            guard !Task.isCancelled else { return }
            map[name] = await ArtistFacts.shared.genresFor(name)
        }
        guard !Task.isCancelled, period == requested, ArtistFacts.genresEnabled else { return }
        ListeningStore.shared.knownGenres.merge(map) { _, fresh in fresh }
        model = ReplayModel.load(period: requested, holder: model.holder)
    }
}

private struct ReplayChartRow: Identifiable {
    var id: String
    var title: String
    var subtitle: String?
    var art: String?
    var ms: Double
}

private struct StoryRoute: Identifiable {
    var page: ReplayStoryPage
    var id: Int { page.rawValue }
}

/// iOS gets a 9:16 full-screen story; macOS has no `fullScreenCover`.
private struct ReplayStoriesPresentation: ViewModifier {
    @Binding var storyPage: ReplayStoryPage?
    @Binding var shareItem: ReplayShareItem?
    var model: ReplayModel

    let seasonalDetails: Bool

    private var storyRoute: Binding<StoryRoute?> {
        Binding(
            get: { storyPage.map { StoryRoute(page: $0) } },
            set: { storyPage = $0?.page }
        )
    }

    func body(content: Content) -> some View {
        #if os(iOS)
        content.fullScreenCover(item: storyRoute) { route in
            if seasonalDetails {
                AnnualReplayStories(model: model, start: route.page, onClose: { storyPage = nil }, onDetails: { storyPage = nil })
            } else {
                ReplayStoriesView(model: model, start: route.page) { page in
                    shareItem = ReplayShareItem(model: model, page: page)
                }
            }
        }
        #else
        content.sheet(item: storyRoute) { route in
            ReplayStoriesView(model: model, start: route.page) { page in
                shareItem = ReplayShareItem(model: model, page: page)
            }
            .frame(minWidth: 420, minHeight: 720)
        }
        #endif
    }
}

struct ReplayCreditCardView: View {
    let card: ReplayHeroCard
    var holder: String
    var memberSince: String?
    var onClick: () -> Void

    /// The card's figure, tracking Dynamic Type.
    ///
    /// Fixed at 26pt it sat next to a `.caption2` label that grows, so past a
    /// certain text size the number became the *smaller* of the two — backwards on
    /// a card whose whole job is to show a figure. Clamped at both ends, because a
    /// shareable card is a fixed-geometry artefact and a figure that grows without
    /// limit stops fitting the one it is printed on.
    @ScaledMetric(relativeTo: .title3) private var valueSize: CGFloat = 26

    var body: some View {
        Button(action: onClick) {
            ZStack(alignment: .topLeading) {
                MeshBackdrop(seed: card.value.hashValue)
                LinearGradient(
                    colors: [.black.opacity(0.15), .black.opacity(0.55)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("BITCHORD")
                            .font(.caption2.weight(.bold))
                            .tracking(1.4)
                        Spacer()
                        Text(card.label.uppercased())
                            .font(.caption2.weight(.semibold))
                            .tracking(0.6)
                    }
                    .foregroundStyle(.white.opacity(0.75))
                    Spacer()
                    Text(card.value)
                        // Scales, because it sits next to scaled text: fixed at 26pt
                        // it became the *smallest* thing on the card once the
                        // reader's text grew past it. Clamped, because a figure
                        // that grows without limit stops being a figure and starts
                        // being the card.
                        .font(.system(size: min(64, max(26, valueSize)), weight: .bold, design: .monospaced))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                        .minimumScaleFactor(0.7)
                    if let detail = card.detail {
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.75))
                            .lineLimit(1)
                    }
                    HStack {
                        Text(holder.uppercased())
                        Spacer()
                        if let memberSince {
                            Text(memberSince)
                        }
                    }
                    .font(.caption2.monospaced())
                    .foregroundStyle(.white.opacity(0.7))
                }
                .padding(16)
            }
            .aspectRatio(1.586, contentMode: .fit)
            .clipShape(.rect(cornerRadius: 16, style: .continuous))
            .shadow(color: .black.opacity(0.35), radius: 12, y: 6)
        }
        .buttonStyle(.plain)
    }
}

/// Library hero: upstream's replay slot on `LibraryScreen`. The personalised
/// credit-card row when there is listening data — each card opens Replay at
/// the chart it summarises — and the banner only before that (which opens
/// the intro story, like upstream's empty-state banner). The holder names
/// the account, like the cardholder line upstream.
struct ReplayHeroSection: View {
    @Environment(\.scenePhase) private var scenePhase
    var onOpen: (ReplayStoryPage) -> Void
    @Environment(AuthController.self) private var auth
    @State private var model = ReplayModel.load(period: .thisYear, holder: "You")

    var body: some View {
        #if os(iOS)
        SeasonalReplayBanner()
        #endif
        Group {
            if model.summary.isEmpty {
                ReplayBanner(onOpen: { onOpen(.intro) })
                    .accessibilityIdentifier("regularReplayIntro")
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 12) {
                        ForEach(model.cards) { card in
                            ReplayCreditCardView(
                                card: card,
                                holder: model.holder,
                                memberSince: model.memberSince
                            ) {
                                onOpen(card.page)
                            }
                            .frame(width: 300)
                            .accessibilityIdentifier("regularReplayCard\(card.page.rawValue)")
                        }
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 2)
                }
            }
        }
        .onAppear { reload() }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in reload() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active && model.summary.label != ListeningPeriod.thisYear.label() { reload() }
        }
    }

    private func reload() {
        let name = auth.accountName ?? ""
        model = ReplayModel.load(period: .thisYear, holder: name.isEmpty ? "You" : name)
    }
}

struct ReplayBanner: View {
    var onOpen: () -> Void
    var season: AnnualReplaySeason? = nil

    private var title: Text {
        if let season { return Text(verbatim: "Replay \(season.year)") }
        return Text("Your Replay")
    }

    private var subtitle: LocalizedStringKey {
        season == nil ? "Top songs, artists, albums and genres — counted on this device" : "Your year in sound"
    }

    var body: some View {
        Button(action: onOpen) {
            ZStack(alignment: .leading) {
                MeshBackdrop(seed: season?.year ?? 1)
                LinearGradient(
                    colors: [.black.opacity(0.34), .black.opacity(0.12), .clear],
                    startPoint: .leading,
                    endPoint: .trailing
                )
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        title
                            .font(.title3.weight(.bold))
                            .foregroundStyle(.white)
                        Text(subtitle)
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.82))
                            .lineLimit(2)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .foregroundStyle(.white.opacity(0.7))
                }
                .padding(18)
            }
            .clipShape(.rect(cornerRadius: 18, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

private struct ReplayStoriesView: View {
    let model: ReplayModel
    let start: ReplayStoryPage
    var onShare: (ReplayStoryPage) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var index = 0
    @State private var held = false
    /// When the current page's countdown began. The progress bars derive their
    /// width from this against the display clock, so nothing has to poll.
    @State private var pageStartedAt: Date?

    private var pages: [ReplayStoryPage] {
        ReplayStoryPage.allCases.filter { page in
            switch page {
            case .albums: !model.summary.albums.isEmpty
            case .genres: !model.summary.genres.isEmpty
            default: true
            }
        }
    }

    var body: some View {
        GeometryReader { geo in
            let card = min(geo.size.width, geo.size.height * 9 / 16)
            ZStack {
                Color.black.ignoresSafeArea()
                storyCard
                    .frame(width: card, height: card * 16 / 9)
                    .clipShape(.rect(cornerRadius: 18, style: .continuous))
            }
            .overlay(alignment: .top) {
                // Driven off the display's own clock rather than by a 20Hz `Task`
                // mutating `@State` every 50ms. Same animation, one fewer wake-up
                // per second, and the bars are smooth because they are redrawn
                // with the display instead of when SwiftUI re-evaluates.
                TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: held)) { timeline in
                    let elapsed = pageStartedAt.map { timeline.date.timeIntervalSince($0) } ?? 0
                    let live = min(max(elapsed / Self.pageDurationSeconds, 0), 1)
                    HStack(spacing: 4) {
                        ForEach(pages.indices, id: \.self) { i in
                            GeometryReader { bar in
                                Capsule().fill(.white.opacity(0.28))
                                Capsule()
                                    .fill(.white)
                                    .frame(
                                        width: bar.size.width
                                            * (i < index ? 1 : i == index ? live : 0)
                                    )
                            }
                            .frame(height: 3)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                }
            }
            .overlay(alignment: .topTrailing) {
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(12)
                }
                .accessibilityLabel("Close")
                .accessibilityIdentifier("ordinaryReplayStoryClose")
                .padding(.top, 22)
                .padding(.trailing, 8)
            }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in held = true }
                    .onEnded { value in
                        held = false
                        if value.translation.width < -40 { step(true) }
                        else if value.translation.width > 40 { step(false) }
                        else if value.startLocation.x > geo.size.width * 0.55 { step(true) }
                        else { step(false) }
                    }
            )
        }
        .onAppear {
            index = pages.firstIndex(of: start) ?? 0
            pageStartedAt = Date()
        }
        .task(id: "\(index)-\(held)") {
            guard !held else { return }
            // One sleep for the page, not a 20Hz poll. The bars read the clock
            // themselves; this task only has to notice when the page is over.
            guard index < pages.count - 1 else { return }
            try? await Task.sleep(for: Self.pageDuration)
            guard !Task.isCancelled, !held else { return }
            step(true)
        }
        .onChange(of: held) { _, isHeld in
            // Holding pauses the countdown. The clock restarts from zero when the
            // finger lifts, which is what the bar shows.
            if !isHeld { pageStartedAt = Date() }
        }
        .onChange(of: index) { _, _ in pageStartedAt = Date() }
        .environment(\.colorScheme, .dark)
    }

    /// How long one story page holds before advancing.
    private static let pageDuration: Duration = .seconds(4.2)

    /// The same figure in seconds, for the progress bars' arithmetic.
    private static let pageDurationSeconds: Double = 4.2

    private var current: ReplayStoryPage {
        pages.indices.contains(index) ? pages[index] : .intro
    }

    private var storyCard: some View {
        ZStack(alignment: .topLeading) {
            MeshBackdrop(seed: current.rawValue + (model.summary.songs.first?.title.hashValue ?? 0))
            LinearGradient(
                colors: [.black.opacity(0.2), .black.opacity(0.72)],
                startPoint: .top,
                endPoint: .bottom
            )
            VStack(alignment: .leading, spacing: 16) {
                Spacer().frame(height: 36)
                headline
                    .font(.title.weight(.bold))
                    .foregroundStyle(.white)
                Spacer()
                middle
                Spacer()
                Button {
                    onShare(current)
                } label: {
                    Label("Share", systemImage: "square.and.arrow.up")
                        .font(.body.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(.white.opacity(0.16), in: Capsule())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.white)
            }
            .padding(24)
        }
    }

    /// One markdown sentence per card, not a `+` chain of fragments.
    ///
    /// Concatenating `Text` views splits each sentence into several catalog keys,
    /// and a translator then cannot reorder the words or the bold emphasis. A
    /// single key with `**…**` markers keeps the sentence whole and still renders
    /// the emphasised run in bold.
    @ViewBuilder
    private var headline: some View {
        let s = model.summary
        switch current {
        case .intro:
            Text("This is your **Replay** — the year in music you actually played.")
        case .minutes:
            Text("You listened to **\(ReplayModel.grouped(s.minutes)) minutes** of music.")
        case .songs:
            Text("You played **\(s.totalPlays) songs**, one was your anthem.")
        case .artists:
            Text("There was one **artist** you never got tired of.")
        case .albums:
            Text("One **album** you kept coming back to.")
        case .genres:
            Text("There was one **genre** you came back to again and again.")
        case .habits:
            Text("You got through **\(s.distinctSongs) songs** by **\(s.distinctArtists) artists**.")
        case .summary:
            Text("That was **\(s.label)**.")
        }
    }

    /// A size that tracks Dynamic Type, for the numbers a card is *about*.
    ///
    /// `@ScaledMetric` rather than a text style, because these are display figures
    /// whose size is a design decision, not a semantic role — and then clamped at
    /// both ends, because a hero number that grows with the reader is right and a
    /// hero number that grows without limit stops being a hero.
    @ScaledMetric(relativeTo: .largeTitle) private var heroNumberSize: CGFloat = 56

    @ViewBuilder
    private var middle: some View {
        let s = model.summary
        switch current {
        case .intro, .summary:
            if let song = s.songs.first {
                ArtworkView(url: song.art, data: nil, side: 180)
                    .clipShape(.rect(cornerRadius: 12, style: .continuous))
            }
        case .minutes:
            Text("\(ReplayModel.grouped(s.minutes))")
                // Same reasoning as the stat card, and the failure was more
                // obvious here: the sibling cases of this switch use `.title2`
                // and `.largeTitle`, so at an accessibility text size they grew
                // past a fixed 56pt and the number became the smallest thing on
                // screen — the one element whose whole job is to be read first.
                .font(.system(size: min(150, max(56, heroNumberSize)), weight: .bold, design: .rounded))
                .foregroundStyle(.white)
        case .songs:
            if let song = s.songs.first {
                VStack(spacing: 8) {
                    ArtworkView(url: song.art, data: nil, side: 160)
                        .clipShape(.rect(cornerRadius: 12, style: .continuous))
                    Text(song.title).font(.title2.weight(.bold)).foregroundStyle(.white)
                    Text(song.artist).foregroundStyle(.white.opacity(0.75))
                }
            }
        case .artists:
            if let artist = s.artists.first {
                Text(artist.name).font(.largeTitle.weight(.bold)).foregroundStyle(.white)
            }
        case .albums:
            if let album = s.albums.first {
                Text(album.name).font(.largeTitle.weight(.bold)).foregroundStyle(.white)
            }
        case .genres:
            if let genre = s.genres.first {
                Text(genre.name).font(.largeTitle.weight(.bold)).foregroundStyle(.white)
            }
        case .habits:
            VStack(alignment: .leading, spacing: 8) {
                Text("\(s.distinctSongs) songs").font(.title.weight(.bold))
                Text("\(s.distinctArtists) artists").font(.title.weight(.bold))
                if s.distinctAlbums > 0 {
                    Text("\(s.distinctAlbums) albums").font(.title.weight(.bold))
                }
                if let peak = Self.peakHour(s.hourOfDay) {
                    Text("Loudest around \(peak)").font(.title3)
                        .foregroundStyle(.white.opacity(0.8))
                }
            }
            .foregroundStyle(.white)
        }
    }

    private func step(_ forward: Bool) {
        // The new page restarts its own countdown; `.onChange(of: index)` resets
        // the clock the bars read from.
        if forward {
            if index < pages.count - 1 { index += 1 }
        } else if index > 0 {
            index -= 1
        }
    }

    static func peakHourIndex(_ hours: [Double]) -> Int? {
        guard let (index, value) = hours.enumerated().max(by: { $0.element < $1.element }),
              value > 0 else { return nil }
        return index % 24
    }

    private static func peakHour(_ hours: [Double]) -> String? {
        ReplayModel.peakHourIndex(hours).map(ReplayModel.formatHour)
    }
}

struct ReplayShareItem: Identifiable {
    let id = UUID()
    var model: ReplayModel
    var page: ReplayStoryPage?
}

struct ReplayShareSheet: View {
    let item: ReplayShareItem
    @Environment(\.dismiss) private var dismiss
    @State private var cover: Image?
    @State private var fileURL: URL?
    @State private var failed = false
    #if os(iOS)
    @State private var saving = false
    @State private var document: ReplayPNG?
    #endif

    var body: some View {
        NavigationStack {
            ScrollView {
              VStack(spacing: 16) {
                ReplayPosterView(model: item.model, cover: cover)
                    .frame(width: 270, height: 480)
                    .clipShape(.rect(cornerRadius: 12, style: .continuous))
                    .padding(.top, 12)
                if let fileURL {
                    ShareLink(item: fileURL) {
                        Label("Share poster", systemImage: "square.and.arrow.up")
                    }
                    .accessibilityIdentifier("replayShareLink")
                    .buttonStyle(.borderedProminent)
                    #if os(iOS)
                    Button("Save image to Files") { saving = true }
                        .accessibilityIdentifier("annualReplaySave")
                        .disabled(document == nil)
                    #endif
                } else if failed {
                    Text("The poster could not be saved.")
                } else {
                    ProgressView()
                }
                Spacer()
            }
            }
            #if os(iOS)
            .fileExporter(isPresented: $saving, document: document, contentType: .png,
                          defaultFilename: "BitChord Replay \(item.model.summary.label)") { result in
                if case .failure = result { failed = true }
            }
            .alert("The poster could not be saved.", isPresented: $failed) { Button("OK") {} }
            #endif
            .navigationTitle("Share")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .task {
                #if os(iOS)
                if let url = item.model.summary.songs.first?.art {
                    let data = await replayCachedCover(url)
                    guard !Task.isCancelled else { return }
                    if let data, let image = UIImage(data: data) { cover = Image(uiImage: image) }
                }
                #endif
                fileURL = renderPoster()
                failed = fileURL == nil
            }
            .onDisappear {
                if let fileURL { try? FileManager.default.removeItem(at: fileURL) }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 560)
        #endif
    }

    @MainActor
    private func renderPoster() -> URL? {
        // Authored at 1080×1920 and rendered at scale 1. The view is
        // resolution-independent, so this and the share sheet's preview are the
        // same layout rather than one being a crop of the other.
        let poster = ReplayPosterView(model: item.model, cover: cover)
            .frame(width: 1080, height: 1920)
        let renderer = ImageRenderer(content: poster)
        renderer.scale = 1
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("BitChord-Replay-\(item.id).png")
        #if os(iOS)
        guard let img = renderer.uiImage, let data = img.pngData() else { return nil }
        document = ReplayPNG(bytes: data)
        #else
        guard let img = renderer.nsImage,
              let tiff = img.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let data = rep.representation(using: .png, properties: [:]) else { return nil }
        #endif
        do {
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }
}

#if os(iOS)
private struct ReplayPNG: FileDocument {
    static let readableContentTypes: [UTType] = [.png]
    var bytes: Data
    init(bytes: Data) { self.bytes = bytes }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        bytes = data
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: bytes)
    }
}
#endif

/// The shareable poster, laid out relative to whatever size it is given.
///
/// Deliberately not a fixed 1080×1920 frame. A fixed-size child ignores its
/// parent's proposal, so the share sheet's 270×480 preview was showing a centre
/// crop of a 1080×1920 render — the listener never saw the poster they were
/// about to share. Every dimension is now a multiple of the width it is given,
/// which makes the preview and the export the same layout at two resolutions.
private struct ReplayPosterView: View {
    var model: ReplayModel
    var cover: Image?

    var body: some View {
        GeometryReader { geo in
            let k = geo.size.width / 1080
            let lime = Color(red: 0.82, green: 1, blue: 0.43)
            ZStack {
                ReplayContours(accent: lime)
                VStack(alignment: .leading, spacing: 24 * k) {
                    HStack {
                        Text(verbatim: "BitChord")
                        Spacer()
                        Text(verbatim: model.summary.label)
                    }
                    .font(.custom(ReplayType.name, fixedSize: 40 * k))
                    Spacer(minLength: 0)
                    Text(verbatim: "Replay").font(.custom(ReplayType.name, fixedSize: 136 * k))
                    if !model.holder.isEmpty {
                        Text(verbatim: model.holder).font(.system(size: 46 * k, weight: .semibold))
                            .lineLimit(1).minimumScaleFactor(0.7)
                    }
                    HStack(spacing: 32 * k) {
                        if let cover {
                            cover.resizable().scaledToFill()
                                .frame(width: 230 * k, height: 230 * k).clipped()
                        }
                        VStack(alignment: .leading, spacing: 8 * k) {
                            Text(verbatim: ReplayModel.grouped(model.summary.minutes))
                                .font(.custom(ReplayType.name, fixedSize: 98 * k))
                                .lineLimit(1).minimumScaleFactor(0.45)
                            Text("Minutes listened").font(.system(size: 37 * k, weight: .bold))
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(30 * k).foregroundStyle(.black).background(lime)
                    if !model.summary.songs.isEmpty {
                        Text("Top songs").font(.custom(ReplayType.name, fixedSize: 42 * k))
                            .padding(.top, 22 * k)
                        let times = model.summary.songs.prefix(5).map(\.ms)
                        ForEach(Array(model.summary.songs.prefix(5).enumerated()), id: \.element.id) { i, song in
                            Rectangle().fill(.white.opacity(0.35)).frame(height: 2 * k)
                            HStack(alignment: .firstTextBaseline, spacing: 24 * k) {
                                Text(verbatim: String(format: "%02d", AnnualReplayPage.rank(i, times: times)))
                                    .font(.custom(ReplayType.name, fixedSize: 41 * k)).foregroundStyle(lime)
                                VStack(alignment: .leading, spacing: 4 * k) {
                                    Text(verbatim: song.title).font(.system(size: 45 * k, weight: .heavy))
                                        .lineLimit(2).minimumScaleFactor(0.78)
                                    Text(verbatim: song.artist).font(.system(size: 32 * k))
                                        .foregroundStyle(.white.opacity(0.8)).lineLimit(1)
                                }
                            }
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 68 * k).padding(.vertical, 95 * k)
            }.foregroundStyle(.white)
        }.aspectRatio(9.0 / 16.0, contentMode: .fit)
    }
}
