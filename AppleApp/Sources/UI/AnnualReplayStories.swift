import SwiftUI

enum ReplayType {
    static let name = "DelaGothicOne-Regular"
}

struct ReplayContours: View {
    let accent: Color
    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            ZStack {
                Color(red: 0.066, green: 0.058, blue: 0.095)
                ForEach(0..<11) { i in
                    Path { path in
                        let shift = CGFloat(i) * w * 0.026
                        path.move(to: CGPoint(x: -w * 0.1, y: shift - w * 0.24))
                        path.addQuadCurve(to: CGPoint(x: w * 1.1, y: shift + h * 0.17),
                                          control: CGPoint(x: w * 0.67, y: shift - h * 0.17))
                        path.move(to: CGPoint(x: w * 0.5 + shift, y: h * 1.04))
                        path.addQuadCurve(to: CGPoint(x: w * 1.05 + shift, y: h * 0.73),
                                          control: CGPoint(x: w * 0.55 + shift, y: h * 0.83))
                    }.stroke(i.isMultiple(of: 3) ? Color.pink : accent, lineWidth: w * 0.013)
                }
            }.clipped()
        }.accessibilityHidden(true).allowsHitTesting(false)
    }
}

/// The same twelve bars appear on the story and its exported sleeve.
struct ReplayWave: View {
    var months: [ReplayMonth]
    var body: some View {
        GeometryReader { geo in
            let peak = months.map(\.ms).max() ?? 1
            HStack(alignment: .bottom, spacing: geo.size.width / 75) {
                ForEach(1...12, id: \.self) { month in
                    let ms = months.first { $0.number == month }?.ms ?? 0
                    Capsule().fill(ms > 0 ? Color.mint : .white.opacity(0.22))
                        .frame(height: max(3, geo.size.height * ms / peak))
                }
            }
            .frame(maxHeight: .infinity, alignment: .bottom)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Monthly listening")
        .accessibilityValue(months.map { "\(monthName($0.number)): \(replayDuration($0.ms))" }.joined(separator: ", "))
    }
}

private func monthName(_ month: Int) -> String {
    let formatter = DateFormatter()
    formatter.calendar = Calendar(identifier: .gregorian)
    return formatter.standaloneMonthSymbols[month - 1]
}

#if os(iOS)
import UIKit
import BitChordShared

struct SeasonalReplayBanner: View {
    @Environment(AppModel.self) private var appModel
    var featured = false

    var body: some View {
        if let season = appModel.replaySeason {
            if featured {
                Button { appModel.openAnnualReplay(year: season.year) } label: {
                    VStack(alignment: .leading, spacing: 14) {
                        Text(verbatim: "Replay \(season.year)")
                            .font(.custom(ReplayType.name, size: 42, relativeTo: .largeTitle))
                            .foregroundStyle(.white)
                        Label("View Replay stories", systemImage: "arrow.right")
                            .font(.headline.bold())
                            .padding(.horizontal, 16).padding(.vertical, 9)
                            .background(.mint, in: Capsule())
                            .foregroundStyle(.black)
                    }
                    .padding(24)
                    .frame(maxWidth: .infinity, minHeight: 170, alignment: .leading)
                    .background {
                        ZStack {
                            ReplayContours(accent: .mint)
                            LinearGradient(colors: [.black.opacity(0.9), .black.opacity(0.1)],
                                           startPoint: .leading, endPoint: .trailing)
                        }
                    }
                    .clipShape(.rect(cornerRadius: 22))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("homeAnnualReplayCard")
                .padding(.horizontal, 20).padding(.top, 12)
            } else {
                ReplayBanner(onOpen: { appModel.openAnnualReplay(year: season.year) }, season: season)
                    .padding(.horizontal, 24)
                    .accessibilityIdentifier("annualReplayCard")
            }
        }
    }
}

/// Identifies an annual story or its details in the visible UIKit controller,
/// whether the entry came from the library, home, or a notification.
@MainActor
struct AnnualReplayPresentationMarker: UIViewRepresentable {
    final class Marker: UIView {
        var year = 0
    }

    private static let markers = NSHashTable<Marker>.weakObjects()
    let year: Int

    func makeUIView(context: Context) -> Marker {
        let view = Marker()
        view.isUserInteractionEnabled = false
        Self.markers.add(view)
        return view
    }

    func updateUIView(_ view: Marker, context: Context) { view.year = year }

    static func isShowing(year: Int, in view: UIView) -> Bool {
        markers.allObjects.contains { $0.year == year && $0.isDescendant(of: view) }
    }
}

struct AnnualReplayEntry: View {
    let season: AnnualReplaySeason
    var close: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var showingDetails = false
    @Environment(AuthController.self) private var auth
    @State private var model: ReplayModel?

    var body: some View {
        Group {
            if let model {
                if showingDetails {
                    ReplayView(annualSnapshot: model, close: close)
                } else {
                    AnnualReplayStories(model: model, start: .intro, onClose: close ?? { dismiss() },
                                        onDetails: { showingDetails = true })
                }
            } else {
                ProgressView()
            }
        }
        .background(AnnualReplayPresentationMarker(year: season.year).accessibilityHidden(true))
        .task {
            guard model == nil else { return }
            let holder = auth.accountName ?? ""
            var snapshot = ReplayModel.load(period: .thisYear, holder: holder, referenceDate: season.referenceDate)
            if ArtistFacts.genresEnabled {
                for artist in snapshot.summary.artists {
                    ListeningStore.shared.knownGenres[artist.name] = await ArtistFacts.shared.genresFor(artist.name)
                }
                snapshot = ReplayModel.load(period: .thisYear, holder: holder, referenceDate: season.referenceDate)
            }
            model = snapshot
        }
    }
}

struct AnnualReplayStories: View {
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(PlaybackController.self) private var controller
    @AccessibilityFocusState private var focused: Bool
    @State private var model: ReplayModel
    @State private var index: Int
    @State private var clock = ReplayPageClock()
    @State private var share: ReplayShareItem?
    @State private var paused = false
    @State private var showFinalCount = false
    @GestureState private var touching = false
    @State private var pressedAt: TimeInterval?
    let onClose: () -> Void
    let onDetails: () -> Void

    init(model: ReplayModel, start: ReplayStoryPage, onClose: @escaping () -> Void, onDetails: @escaping () -> Void) {
        _model = State(initialValue: model)
        let pages = AnnualReplayPage.pages(for: model.summary)
        let initial = pages.firstIndex { page in
            switch (start, page) {
            case (.intro, .cover), (.minutes, .minutes), (.artists, .artist), (.songs, .song),
                 (.albums, .album), (.genres, .genre), (.habits, .hour), (.summary, .summary): true
            default: false
            }
        }
        _index = State(initialValue: initial ?? 0)
        self.onClose = onClose
        self.onDetails = onDetails
    }

    private var summary: ReplaySummary { model.summary }
    private var pages: [AnnualReplayPage] { AnnualReplayPage.pages(for: summary) }
    private var page: AnnualReplayPage { pages[index] }
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    private var running: Bool {
        phase == .active && !voiceOver && !reduceMotion && !paused && !touching && share == nil && index < pages.count - 1
    }
    private var tint: Color {
        switch page {
        case .artist, .album: .orange
        case .song, .genre: .cyan
        case .hour, .day: Color(red: 0.73, green: 0.62, blue: 1)
        default: .mint
        }
    }

    var body: some View {
        GeometryReader { geo in
            VStack(spacing: 0) {
                progress
                HStack {
                    Text(verbatim: "BitChord Replay").font(.custom(ReplayType.name, size: 16, relativeTo: .headline))
                    Spacer()
                    if !voiceOver && !reduceMotion && index < pages.count - 1 {
                        Button { paused.toggle() } label: {
                            Label("Auto-advance", systemImage: paused ? "play.fill" : "pause.fill")
                                .font(.caption.bold()).frame(minHeight: 44)
                        }
                        .accessibilityIdentifier("annualReplayPause")
                        .accessibilityLabel(paused ? Text("Resume auto-advance") : Text("Pause auto-advance"))
                    }
                    Button(action: onClose) { Image(systemName: "xmark").frame(width: 44, height: 44) }
                        .accessibilityLabel("Close")
                }
                .padding(.horizontal, 6)
                .background(.black.opacity(0.65), in: Capsule())
                ScrollView {
                    VStack(alignment: .leading, spacing: 15) {
                        content(width: geo.size.width)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 14)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("annualReplayPage\(index)")
                    .accessibilityFocused($focused)
                }
                .id(index)
                .defaultScrollAnchor(.center, for: .alignment)
                .scrollBounceBehavior(.basedOnSize)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .simultaneousGesture(turnGesture(width: geo.size.width - 40))
                .transition(reduceMotion ? .identity : .opacity.combined(with: .offset(y: 12)))
                if page == .summary {
                    Button { share = ReplayShareItem(model: model, page: .summary) } label: {
                        Label("Save or share Replay", systemImage: "square.and.arrow.up")
                            .font(.headline).frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .accessibilityIdentifier("annualReplayShare")
                    .buttonStyle(.borderedProminent).tint(.mint).foregroundStyle(.black)
                }
                if let entry = replayEntry {
                    let selected = controller.current?.id == entry.id && controller.current?.source == entry.source
                    let active = selected && (controller.isPlaying || controller.isBuffering)
                    Button {
                        guard let entry = replayEntry else { return }
                        paused = true
                        if controller.current?.id == entry.id && controller.current?.source == entry.source
                            && (controller.isPlaying || controller.isBuffering || controller.state == .paused) {
                            controller.togglePlayPause()
                        } else {
                            controller.play([entry], at: 0)
                        }
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: active ? "pause.fill" : "play.fill")
                            VStack(alignment: .leading, spacing: 2) {
                                Text(active ? LocalizedStringKey("Pause track") : "Play track").font(.headline)
                                Text(verbatim: entry.title).font(.caption).lineLimit(1)
                            }
                        }.frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.bordered).buttonBorderShape(.capsule)
                    .accessibilityIdentifier("annualReplayPlayTrack")
                }
                HStack {
                    Button { step(-1) } label: { Image(systemName: "chevron.left").frame(width: 44, height: 44) }
                        .accessibilityIdentifier("annualReplayBack")
                        .accessibilityLabel("Previous page").disabled(index == 0)
                    Spacer()
                    Button("Listening details", action: onDetails).accessibilityIdentifier("annualReplayDetails").font(.subheadline).frame(minHeight: 44)
                    Spacer()
                    Button { step(1) } label: { Image(systemName: "chevron.right").frame(width: 44, height: 44) }
                        .accessibilityIdentifier("annualReplayNext")
                        .accessibilityLabel("Next page").disabled(index == pages.count - 1)
                }
            }
            .padding(.horizontal, 20)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background {
                ReplayContours(accent: tint).ignoresSafeArea()
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white)
        .preferredColorScheme(.dark)
        .onChange(of: touching) { _, down in if !down { pressedAt = nil } }
        .onChange(of: running, initial: true) { _, active in clock.run(active, at: now) }
        .task(id: WebDavStore.shared.configurationRevision) {
            await model.loadReplayListingIfNeeded(limit: 5)
        }
        .task(id: clock.started) {
            guard let started = clock.started, running else { return }
            do { try await Task.sleep(for: .seconds(clock.duration - clock.time(at: now))) } catch { return }
            guard running, clock.started == started else { return }
            step(1)
        }
        .sheet(item: $share) { ReplayShareSheet(item: $0) }
        .accessibilityAction(.escape, onClose)
    }

    private var progress: some View {
        TimelineView(.animation(minimumInterval: 1 / 24, paused: clock.started == nil)) { _ in
            HStack(spacing: 3) {
                ForEach(pages.indices, id: \.self) { i in
                    GeometryReader { bar in
                        Capsule().fill(.white.opacity(0.24))
                        Capsule().fill(.white).frame(width: bar.size.width * (i < index || i == index && i == pages.count - 1
                            ? 1 : i == index ? clock.time(at: now) / clock.duration : 0))
                    }
                }
            }
        }
        .frame(height: 3).padding(.top, 6)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Page \(index + 1) of \(pages.count)"))
    }

    private func turnGesture(width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .updating($touching) { _, state, _ in state = true }
            .onChanged { _ in if pressedAt == nil { pressedAt = now } }
            .onEnded { value in
                defer { pressedAt = nil }
                guard let start = pressedAt else { return }
                step(ReplayPageTurn.delta(dx: value.translation.width, dy: value.translation.height,
                                          duration: now - start, startX: value.startLocation.x, width: width))
            }
    }

    private func step(_ delta: Int) {
        let next = ReplayPageClock.step(index, by: delta, count: pages.count)
        guard next != index else { return }
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.25)) { index = next }
        showFinalCount = paused || reduceMotion || voiceOver
        clock.reset()
        clock.run(running, at: now)
        if voiceOver { focused = true }
    }

    @ViewBuilder
    private func content(width: CGFloat) -> some View {
        switch page {
        case .cover:
            Text("Your year in sound").font(.title3.weight(.medium))
            Text(summary.label).font(.custom(ReplayType.name, size: 80, relativeTo: .largeTitle))
                .lineLimit(1).minimumScaleFactor(0.45).foregroundStyle(tint)
            if let first = summary.months.first, let last = summary.months.last {
                ReplayWave(months: summary.months).frame(height: 92).accessibilityHidden(true)
                Text("Recorded on this device").font(.headline)
                Text(verbatim: first.first == last.last ? first.first : "\(first.first) – \(last.last)")
                    .font(.body.monospacedDigit())
                if first.first > "\(summary.label)-01-01" && first.first != "\(summary.label)-01" {
                    Text("This year's record starts here.").font(.subheadline)
                }
            } else {
                Text("Your Replay is growing").font(.title2.bold())
                Text("Play a song to start this year's record.")
            }
        case .minutes:
            Text("Time spent listening").font(.title3.bold())
            TimelineView(.animation(minimumInterval: 1 / 24, paused: clock.started == nil)) { _ in
                let fraction = showFinalCount || reduceMotion || voiceOver ? 1 : min(1, clock.time(at: now) / 1.2)
                let units = summary.minutes == 0 ? Int(summary.totalMs / 1000) : summary.minutes
                Text(verbatim: ReplayModel.grouped(Int((Double(units) * fraction).rounded())))
                    .font(.custom(ReplayType.name, size: 78, relativeTo: .largeTitle)).monospacedDigit()
                    .lineLimit(1).minimumScaleFactor(0.45)
            }
            .accessibilityHidden(true)
            Text(summary.minutes == 0 ? LocalizedStringKey("Seconds listened") : "Minutes listened")
                .accessibilityLabel(Text(replayDuration(summary.totalMs)))
        case .wave:
            Text("The shape of your year").font(.largeTitle.bold())
            ReplayWave(months: summary.months).frame(height: 175)
            HStack { Text(monthName(1)); Spacer(); Text(monthName(12)) }.font(.caption.monospaced())
        case .month:
            if let peak = summary.months.max(by: { $0.ms < $1.ms }) {
                feature("Peak month", value: monthName(peak.number), detail: replayDuration(peak.ms),
                        art: peak.cover?.art, side: width * 0.45)
            }
        case .day:
            if let key = summary.busiestDay {
                let month = summary.months.first { key.hasPrefix($0.key) }
                feature("Peak day", value: key, detail: replayDuration(summary.busiestDayMs),
                        art: month?.peakDayCover?.art, side: width * 0.45)
            }
        case .artist(let i):
            let row = summary.artists[i]
            ranking("Top artists", value: row.name, detail: replayDuration(row.ms), art: row.art,
                    i: i, times: summary.artists.map(\.ms), width: width)
        case .song(let i):
            let row = summary.songs[i]
            ranking("Top songs", value: row.title, detail: row.artist, art: row.art,
                    i: i, times: summary.songs.map(\.ms), width: width)
        case .album:
            let row = summary.albums[0]
            feature("Top album", value: row.name, detail: row.sub ?? "", art: row.art, side: width * 0.5)
        case .genre:
            feature("Top genre", value: summary.genres[0].name, detail: "", art: nil, side: width * 0.4)
        case .hour(let hour):
            Text("Your listening hour").font(.title3.bold())
            Text(verbatim: String(format: "%02d:00", hour)).font(.custom(ReplayType.name, size: 74, relativeTo: .largeTitle))
            Text("The hour with the most recorded listening time.")
        case .summary:
            Text(verbatim: "Replay \(summary.label)").font(.largeTitle.bold())
            ReplayWave(months: summary.months).frame(height: 80)
            Text(replayDuration(summary.totalMs)).font(.title.bold())
            if let top = summary.songs.first {
                Text(top.title).font(.title2.bold())
                Text(top.artist)
            }
        }
    }

    private func ranking(_ label: LocalizedStringKey, value: String, detail: String, art: String?,
                         i: Int, times: [Double], width: CGFloat) -> some View {
        let rank = AnnualReplayPage.rank(i, times: times)
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(label)
                Text(verbatim: "#\(rank)").font(.custom(ReplayType.name, size: 44, relativeTo: .largeTitle)).foregroundStyle(tint)
                if times.filter({ $0 == times[i] }).count > 1 { Text("Tied").font(.caption) }
            }
            artworkAndTitle(value, detail: detail, art: art, side: min(340, width * (rank == 1 ? 0.78 : 0.60)))
        }
    }

    private func feature(_ label: LocalizedStringKey, value: String, detail: String, art: String?, side: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(label).font(.title3.weight(.medium))
            artworkAndTitle(value, detail: detail, art: art, side: side)
        }
    }

    private func artworkAndTitle(_ value: String, detail: String, art: String?, side: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            ReplaySleeve(url: art, tint: tint, side: side)
            Text(value).font(.custom(ReplayType.name, size: 34, relativeTo: .largeTitle)).fixedSize(horizontal: false, vertical: true)
            if !detail.isEmpty { Text(detail).foregroundStyle(.white.opacity(0.82)) }
        }
    }

    private var replayEntry: QueueEntry? {
        let t: ListeningStore.Track
        switch page {
        case .song(let i): t = summary.songs[i]
        case .cover, .summary:
            guard let first = summary.songs.first else { return nil }
            t = first
        default: return nil
        }
        return model.entry(for: t, controller: controller)
    }
}

private struct ReplaySleeve: View {
    let url: String?
    let tint: Color
    let side: CGFloat
    @State private var bytes: Data?

    var body: some View {
        ZStack {
            LinearGradient(colors: [tint.opacity(0.85), .black], startPoint: .topTrailing, endPoint: .bottomLeading)
            ForEach(1..<6) { n in
                Circle().stroke(.white.opacity(0.42), lineWidth: 1).padding(side * CGFloat(n) / 15)
            }
            if let bytes {
                ArtworkView(url: nil, data: bytes, side: side)
            }
        }
        .frame(width: side, height: side)
        .clipShape(.rect(cornerRadius: 12))
        .accessibilityHidden(true)
        .task(id: url) {
            bytes = nil
            guard let url else { return }
            let data = await replayCachedCover(url)
            if !Task.isCancelled { bytes = data }
        }
    }
}
@MainActor
func replayCachedCover(_ url: String) async -> Data? {
    if LocalArtwork.isReference(url) { return await LocalArtwork.shared.data(for: url) }
    let headers = WebDavBridge.shared.playbackHeaders(fileUrl: url)
    return await OfflineArtworkStore.shared.cachedData(url: url, headers: headers)
}
#endif
