import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif
import BitChordShared
import UniformTypeIdentifiers

struct ExploreGenre: Identifiable {
    let title: String
    let query: String
    var id: String { title }

    init(_ title: String, _ query: String) {
        self.title = title
        self.query = query
    }

    struct Group: Identifiable {
        let title: String
        let genres: [ExploreGenre]
        var id: String { title }
    }

    static let groups: [Group] = [
        Group(title: "日本の音楽", genres: [
            .init("J-POP", "J-POP 最新 ヒット曲"),
            .init("邦ロック", "邦ロック 人気バンド"),
            .init("アニソン", "アニソン 人気 アニメ主題歌"),
            .init("ボカロ", "ボカロ 人気曲"),
            .init("歌い手", "歌い手 歌ってみた"),
            .init("アイドル", "日本のアイドル 人気曲"),
            .init("邦楽ヒップホップ", "日本語ラップ ヒップホップ"),
            .init("シティポップ", "シティポップ 邦楽 名曲"),
            .init("J-R&B", "邦楽 R&B"),
            .init("演歌・歌謡曲", "演歌 歌謡曲 名曲"),
            .init("ゲーム音楽", "ゲーム音楽 名曲 サントラ"),
            .init("VTuber", "VTuber オリジナル曲")
        ]),
        Group(title: "海外の音楽", genres: [
            .init("K-POP", "K-POP 人気曲"),
            .init("洋楽ポップス", "洋楽 ポップス ヒット曲"),
            .init("洋楽ロック", "洋楽 ロック 名曲"),
            .init("ヒップホップ", "洋楽 ヒップホップ"),
            .init("EDM", "EDM 人気曲"),
            .init("ジャズ", "ジャズ 名曲"),
            .init("クラシック", "クラシック 名曲")
        ]),
        Group(title: "気分・シチュエーション", genres: [
            .init("勉強・作業用", "勉強 作業用BGM 集中"),
            .init("チル", "チル 邦楽"),
            .init("ドライブ", "ドライブ 邦楽"),
            .init("睡眠", "睡眠用BGM リラックス"),
            .init("恋愛・失恋", "恋愛 失恋ソング 邦楽"),
            .init("カラオケ定番", "カラオケ 定番 人気曲"),
            .init("青春・卒業", "青春 卒業ソング"),
            .init("テンションを上げたい", "テンションが上がる曲 邦楽")
        ]),
        Group(title: "年代別", genres: [
            .init("令和のヒット曲", "令和 ヒット曲 邦楽"),
            .init("平成のヒット曲", "平成 ヒット曲 邦楽"),
            .init("昭和の名曲", "昭和の名曲 歌謡曲")
        ])
    ]
}

// A visible tile and its destination share the same playlist request.
@MainActor @Observable
final class ExploreResults {
    private var generation: Int64?
    private var pending: Task<[ShelfCard], Error>?
    private(set) var playlists: [ShelfCard] = []

    func load(_ genre: ExploreGenre, force: Bool = false) async throws -> [ShelfCard] {
        let current = PageSession.generation()
        if generation != current {
            pending?.cancel()
            pending = nil
            playlists = []
            generation = current
        }
        if let pending { return try await pending.value }
        if !force && !playlists.isEmpty { return playlists }
        let task = Task {
            let hits = try await InnertubeSearch.shared.search(genre.query, scope: "playlists")
            try Task.checkCancellation()
            var seen = Set<String>()
            return hits.compactMap { hit -> ShelfCard? in
                guard hit.browseType == "PLAYLIST", let id = hit.browseId,
                      !id.isEmpty, seen.insert(id).inserted else { return nil }
                return ShelfCard(title: hit.title, subtitle: hit.subtitle,
                                 thumbnailUrl: hit.thumbnailUrl, browseId: id)
            }
        }
        pending = task
        defer { if generation == current { pending = nil } }
        let cards = try await task.value
        guard current == PageSession.generation() else { throw CancellationError() }
        playlists = cards
        return cards
    }

    func shelves(_ genre: ExploreGenre, force: Bool) async throws -> [FeedShelf] {
        var shelves: [FeedShelf] = []
        var failure: Error?
        do {
            let cards = try await load(genre, force: force)
            if !cards.isEmpty { shelves.append(FeedShelf(title: "プレイリスト", items: cards)) }
        } catch { failure = error }
        try Task.checkCancellation()
        do {
            let hits = try await InnertubeSearch.shared.search(genre.query, scope: "songs")
            var seen = Set<String>()
            let songs = hits.compactMap { hit -> ShelfCard? in
                guard let id = hit.videoId, !id.isEmpty, seen.insert(id).inserted else { return nil }
                return ShelfCard(title: hit.title, subtitle: hit.subtitle,
                                 thumbnailUrl: hit.thumbnailUrl, videoId: id)
            }
            if !songs.isEmpty { shelves.append(FeedShelf(title: "楽曲", items: songs)) }
        } catch { failure = error }
        if shelves.isEmpty {
            throw failure ?? NSError(domain: "Explore", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "時間をおいてもう一度お試しください。"])
        }
        return shelves
    }
}

struct ExploreView: View {
    @State private var refreshID = UUID()
    @Environment(AuthController.self) private var auth

    var body: some View {
        PageStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 28) {
                    ForEach(ExploreGenre.groups) { section in
                        VStack(alignment: .leading, spacing: 12) {
                            Text(section.title)
                                .font(.title3.bold())
                                .accessibilityAddTraits(.isHeader)
                            LazyVGrid(columns: moodColumns, spacing: 12) {
                                ForEach(section.genres) { genre in
                                    ExploreLink(genre: genre)
                                }
                            }
                        }
                    }
                }
                .id(refreshID)
                .id(auth.sessionEpoch)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { gridWidth = $0 }
                .padding(.horizontal, 24)
                .padding(.vertical, 20)
            }
            .navigationTitle("Explore")
            .toolbar {
                #if os(iOS)
                TopBarLeadingItems()
                ToolbarItem(placement: .topBarTrailing) { TopBarAccountButton() }
                #endif
            }
            .refreshable { refreshID = UUID() }
        }
    }

    @State private var gridWidth: CGFloat = 0

    /// Upstream's `moodColumns`: as many 220pt-minimum columns as the row
    /// fits, between two and six, so a phone still gets its two and a wide
    /// window stops growing at six.
    private var moodColumnCount: Int {
        let row = gridWidth - 48
        let count = Int((row + 12) / (220 + 12))
        return min(6, max(2, count))
    }

    private var moodColumns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: 12), count: moodColumnCount)
    }
}

private struct ExploreLink: View {
    let genre: ExploreGenre
    @State private var results = ExploreResults()

    var body: some View {
        PushLink {
            MoodGenrePlaylistsView(genre: genre, results: results)
        } label: {
            MoodTile(title: genre.title, thumbnailUrl: results.playlists.lazy.compactMap { $0.thumbnailUrl }.first)
        }
        .buttonStyle(.plain)
        .task { _ = try? await results.load(genre) }
    }
}

/// One category tile: a solid stripe down the left and the category's cover
/// filling the rest, redrawn as a duotone of the stripe's colour so the tile
/// reads as one tinted sleeve rather than a photo pasted onto a swatch —
/// upstream's `MoodGenreSleeve` (1.72 aspect, 18pt corners, title over a
/// legibility wash at the top-start).
private struct MoodTile: View {
    let title: String
    let thumbnailUrl: String?

    /// How much of the tile the solid stripe covers before the artwork starts.
    private let stripeFraction: CGFloat = 0.28

    // MARK: Tone (upstream `moodTone`)

    /// Kotlin String.hashCode uses UTF-16 units and a 31 multiplier — the same
    /// hash picks the fallback for the same title on every platform.
    private var colorIndex: Int {
        let hash = title.utf16.reduce(Int32(0)) { value, unit in
            value &* 31 &+ Int32(unit)
        }
        return Int((UInt32(bitPattern: hash) & 0x7fff_ffff) % 8)
    }

    private func argb(_ value: Int64) -> Color {
        Color(.sRGB,
              red: Double((value >> 16) & 0xFF) / 255,
              green: Double((value >> 8) & 0xFF) / 255,
              blue: Double(value & 0xFF) / 255,
              opacity: Double((value >> 24) & 0xFF) / 255)
    }

    private func lerp(_ from: (Double, Double, Double), to: (Double, Double, Double), _ t: Double) -> (Double, Double, Double) {
        (from.0 + (to.0 - from.0) * t, from.1 + (to.1 - from.1) * t, from.2 + (to.2 - from.2) * t)
    }

    private var baseRGB: (Double, Double, Double) {
        // For a button that came without YouTube's colour: muted, never neon.
        let colors: [(Int, Int, Int)] = [
            (0xCC, 0x6A, 0x55), (0xC0, 0x7A, 0x92), (0x9C, 0x8A, 0xC0), (0x80, 0x90, 0xC8),
            (0xD0, 0xA0, 0x60), (0x6A, 0x88, 0xB0), (0x7A, 0xAE, 0xD0), (0x86, 0xB8, 0x90),
        ]
        let (r, g, b) = colors[colorIndex]
        return (Double(r) / 255, Double(g) / 255, Double(b) / 255)
    }

    private var stripeRGB: (Double, Double, Double) {
        // YouTube's palette is already pastel; a touch of black keeps it from
        // glowing against the page.
        lerp(baseRGB, to: (0, 0, 0), 0.08)
    }

    private var shadowRGB: (Double, Double, Double) {
        lerp(baseRGB, to: (0, 0, 0), 0.68)
    }

    private var highlightRGB: (Double, Double, Double) {
        lerp(baseRGB, to: (1, 1, 1), 0.32)
    }

    private var placeholderRGB: (Double, Double, Double) {
        lerp(shadowRGB, to: highlightRGB, 0.45)
    }

    private func rgbColor(_ rgb: (Double, Double, Double)) -> Color {
        Color(red: rgb.0, green: rgb.1, blue: rgb.2)
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            rgbColor(stripeRGB)
            // The duotone: a grayscale cover multiplied by the ramp's span and
            // added over the shadow tone is exactly the luminance ramp
            // upstream's ColorMatrix maps, composed from two blend modes.
            ZStack {
                rgbColor(placeholderRGB)
                if let url = thumbnailUrl {
                    // The ramp's span: highlight minus shadow, per channel,
                    // which the grayscale cover's luminance walks.
                    let span = (
                        max(0, highlightRGB.0 - shadowRGB.0),
                        max(0, highlightRGB.1 - shadowRGB.1),
                        max(0, highlightRGB.2 - shadowRGB.2)
                    )
                    ArtworkView(url: url, data: nil, fill: true)
                        .grayscale(1)
                        .colorMultiply(rgbColor(span))
                        .blendMode(.plusLighter)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.leading, stripeFraction * 300)
            // Pale stripes would swallow white type; a soft wash under the
            // title keeps it legible.
            LinearGradient(
                colors: [.black.opacity(0.24), .clear],
                startPoint: .top,
                endPoint: .init(x: 0.5, y: 0.62)
            )
            Text(title)
                .font(.headline.bold())
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.35), radius: 6, x: 0, y: 1)
                .lineLimit(2)
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
        }
        .aspectRatio(1.72, contentMode: .fit)
        .clipShape(.rect(cornerRadius: 18, style: .continuous))
        .contentShape(.rect(cornerRadius: 18, style: .continuous))
        .accessibilityLabel(title)
    }
}
