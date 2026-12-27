import SwiftUI
import BitChordShared

/// A WebDAV share, read as a library.
///
/// Upstream's `local:webdav` detail page, and the same three states it has: a share
/// that answered with tracks, a share that answered with none, and a share that
/// refused. They are drawn differently on purpose — see [WebDavStore.State] — because
/// "no audio files" sent to somebody whose password has changed is a bug report they
/// file and we cannot answer.
///
/// The albums are the folders on the share, which is what makes this feel like a
/// library rather than a file listing without reading a single tag.
struct WebDavLibraryView: View {
    @Environment(PlaybackController.self) private var controller
    @State private var store = WebDavStore.shared

    var body: some View {
        content
            .navigationTitle("WebDAV")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                TopBarLeadingItems()
                ToolbarItem(placement: .topBarTrailing) {
                    TopBarAccountButton()
                }
            }
            #endif
            .task(id: store.configurationRevision) { await store.load(force: true) }
            .onChange(of: store.configurationRevision) { _, _ in
                activeConflict = nil
                reviewedConflicts.removeAll()
            }
            .refreshable { await store.load(force: true) }
    }

    @ViewBuilder
    private var content: some View {
        switch store.state {
        case .notConfigured:
            EmptyStateView(
                icon: Image(.bchLibrary),
                title: "No remote library yet",
                subtitle: "Point BitChord at a WebDAV share in Sources and it will appear here.",
                buttonTitle: nil,
                action: nil
            )
        case .loading:
            ProgressView().controlSize(.large).frame(maxWidth: .infinity, maxHeight: .infinity)
        case .empty:
            EmptyStateView(
                icon: Image(.bchLibrary),
                title: "Nothing on that share",
                subtitle: "The server answered and there is no audio in it. If you expected a folder here, it may be somewhere else on the share.",
                buttonTitle: nil,
                action: nil
            )
        case .failed(let message):
            EmptyStateView(
                icon: Image(.bchLibrary),
                title: "Can’t read that share",
                subtitle: message,
                buttonTitle: "Try Again",
                action: { Task { await store.load(force: true) } }
            )
        case .loaded:
            list
        }
    }

    private var list: some View {
        let currentConflicts = conflicts
        return List {
            Section {
                header
            }
            if !currentConflicts.isEmpty {
                Section {
                    Button {
                        reviewedConflicts.removeAll()
                        activeConflict = currentConflicts.first
                    } label: {
                        HStack {
                            Image(systemName: "exclamationmark.triangle")
                                .foregroundStyle(.orange)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(currentConflicts.count == 1 ? "1 track in two places" : "\(currentConflicts.count) tracks in two places")
                                    .foregroundStyle(.primary)
                                Text("Same song in Downloads and on this share. Choose which copy wins.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .buttonStyle(.plain)
                } header: {
                    Text("Sync Conflicts")
                }
            }
            ForEach(store.albums) { album in
                Section {
                    ForEach(Array(album.songs.enumerated()), id: \.element.videoId) { _, song in
                        SongRow(
                            entry: entry(for: song),
                            play: { play(song) }
                        )
                        .listRowInsets(EdgeInsets(top: 2, leading: 24, bottom: 2, trailing: 24))
                    }
                } header: {
                    AlbumHeader(album: album)
                }
            }
        }
        #if os(iOS)
        .listStyle(.insetGrouped)
        #else
        .listStyle(.inset)
        #endif
        .navigationTitle("WebDAV")
        .sheet(item: $activeConflict) { conflict in
            WebDavConflictAlert(
                conflict: conflict,
                rest: currentConflicts.filter { $0.id != conflict.id && !reviewedConflicts.contains($0.id) },
                onDone: { next in
                    reviewedConflicts.insert(conflict.id)
                    activeConflict = next
                }
            )
        }
    }
    @State private var activeConflict: WebDavConflict?
    @State private var reviewedConflicts = Set<String>()

    /// Every local download that names the same song as a remote track.
    ///
    /// Both sides are read live — the remote listing from `WebDavStore`, the
    /// local files from `DownloadStore` — so a conflict that was resolved by
    /// deleting a copy disappears without any bookkeeping here.
    private var conflicts: [WebDavConflict] {
        WebDavConflictDetector.conflicts(
            remote: store.albums.flatMap(\.songs),
            local: DownloadStore.shared.items,
            shareRoot: store.url
        )
    }

    /// Which share this is, and how much of it there is.
    ///
    /// Above the tracks rather than in a toolbar, because it is the answer to the
    /// question a remote page raises first — is this the share I meant? — and a
    /// toolbar title is the worst place on a Mac window to put a sentence.
    private var header: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(store.subtitle)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Text(countLabel)
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    private var countLabel: String {
        let albums = store.albums.count
        let tracks = store.trackCount
        let albumWord = albums == 1 ? "album" : "albums"
        let trackWord = tracks == 1 ? "track" : "tracks"
        return "\(albums) \(albumWord) · \(tracks) \(trackWord)"
    }

    private func entry(for song: Song) -> QueueEntry { QueueEntry.from(song) }

    /// Play a track, with the rest of the share behind it.
    ///
    /// The whole share rather than the album, because a queue that stopped at the end
    /// of an album is not what anybody means by pressing play in a library, and
    /// re-ordering by hand is a worse answer than a sensible one.
    private func play(_ song: Song) {
        let entries = store.albums.flatMap { $0.songs }.map(entry(for:))
        guard let index = entries.firstIndex(where: { $0.id == song.videoId }) else { return }
        controller.play(entries, at: index)
    }
}

/// One folder's heading: its cover, and its name.
private struct AlbumHeader: View {
    let album: WebDavStore.RemoteAlbum

    var body: some View {
        HStack(spacing: 10) {
            // The embedded cover is only asked for when no picture was filed: the
            // task behind `remoteId` runs whatever the other fields say, and a folder
            // with a real `cover.jpg` should not pay for a ranged read to find out
            // that it does not need one. Upstream resolves the first track's embedded
            // picture the same way.
            ArtworkView(
                url: album.coverUrl,
                data: nil,
                side: 34,
                remoteId: album.coverUrl == nil ? album.id : nil
            )
            .clipShape(.rect(cornerRadius: 5, style: .continuous))
            VStack(alignment: .leading, spacing: 1) {
                Text(album.name ?? String(localized: "Unknown album"))
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Text("\(album.songs.count) tracks")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 3)
        .textCase(nil)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(album.name ?? String(localized: "Unknown album")), \(album.songs.count) tracks")
    }
}

// MARK: - Sync conflicts

/// Metadata shown to the listener and rechecked before removing a download.
struct WebDavConflict: Identifiable, Hashable {
    /// Remote track id + local path: the two provenances that make it a clash.
    let id: String
    let title: String
    let artist: String
    let localAlbum: String
    let remoteArtist: String
    let remoteAlbum: String?
    let remoteID: String
    let localPath: String
    let localSize: Int64?
    let localModified: Date?
    let localFileNumber: UInt64?
    let exactMetadata: Bool
}

/// A possible match can be reviewed individually. Batch deletion requires a
/// one-to-one match with complete, equal titles, artist credits and albums.
enum WebDavConflictDetector {
    private static let missingArtists: Set<String> = [
        "", "unknown", "unknown artist", "unknown artists", "不明", "不明なアーティスト", "アーティスト不明"
    ]
    private static let missingAlbums: Set<String> = [
        "", "unknown", "unknown album", "不明", "不明なアルバム", "アルバム不明"
    ]
    private static let missingTitles: Set<String> = [
        "", "unknown", "unknown song", "unknown title", "unknown track", "不明", "不明な曲", "不明なタイトル"
    ]

    static func conflicts(
        remote: [Song], local: [DownloadedTrack], shareRoot: String = "",
        attributes: (String) -> [FileAttributeKey: Any]? = { try? FileManager.default.attributesOfItem(atPath: $0) }
    ) -> [WebDavConflict] {
        guard !local.isEmpty else { return [] }
        let byTitle = Dictionary(grouping: remote) { normalize($0.title) }
        var out: [WebDavConflict] = []
        for item in local {
            let localTitle = normalize(item.title)
            guard !missingTitles.contains(localTitle) else { continue }
            let localArtist = normalize(item.artist)
            guard !missingArtists.contains(localArtist), let songs = byTitle[localTitle] else { continue }
            let album = normalize(item.album)
            let hasAlbum = !missingAlbums.contains(album)
            let candidates = songs.filter { song in
                guard artistsAgree(localArtist, normalize(song.artist)) else { return false }
                let remoteAlbum = normalizedAlbum(song, shareRoot: shareRoot)
                return !hasAlbum || missingAlbums.contains(remoteAlbum) || remoteAlbum == album
            }
            // Never select the first of several possible recordings.
            guard candidates.count == 1, let match = candidates.first else { continue }
            let metadata = attributes(item.path)
            if let type = metadata?[.type] as? FileAttributeType, type != .typeRegular { continue }
            let size = (metadata?[.size] as? NSNumber)?.int64Value
            let modified = metadata?[.modificationDate] as? Date
            let exact = hasAlbum && normalizedAlbum(match, shareRoot: shareRoot) == album &&
                sameLabel(item.album, match.albumName ?? "") && sameLabel(item.title, match.title) &&
                sameLabel(item.artist, match.artist) && localArtist != "various artists"
            out.append(WebDavConflict(
                id: "\(match.videoId)|\(item.path)",
                title: item.title,
                artist: item.artist,
                localAlbum: item.album,
                remoteArtist: match.artist,
                remoteAlbum: match.albumName,
                remoteID: match.videoId,
                localPath: item.path,
                localSize: size,
                localModified: modified,
                localFileNumber: (metadata?[.systemFileNumber] as? NSNumber)?.uint64Value,
                exactMetadata: exact
            ))
        }
        return out.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    static func canDeleteTogether(_ conflicts: [WebDavConflict]) -> Bool {
        !conflicts.isEmpty && conflicts.allSatisfy {
            $0.exactMetadata && ($0.localSize ?? 0) > 0 && $0.localModified != nil
        } && Set(conflicts.map(\.remoteID)).count == conflicts.count &&
            Set(conflicts.map(\.localPath)).count == conflicts.count
    }

    static func deletionTargets(
        _ conflict: WebDavConflict, rest: [WebDavConflict], current: [WebDavConflict], batch: Bool
    ) -> [WebDavConflict] {
        let targets = batch ? [conflict] + rest : [conflict]
        let existing = Set(current)
        guard targets.allSatisfy(existing.contains) else { return [] }
        guard batch else { return targets }
        let ids = Set(targets.map(\.remoteID))
        guard canDeleteTogether(targets),
              current.filter({ ids.contains($0.remoteID) }).count == targets.count else { return [] }
        return targets
    }

    private static func normalizedAlbum(_ song: Song, shareRoot: String) -> String {
        // A file uploaded directly to the configured share only inherits that
        // share's folder name. It supplies no independent album information.
        if song.videoId.hasPrefix("webdav:"), let root = URL(string: shareRoot), !shareRoot.isEmpty,
           let file = URL(string: String(song.videoId.dropFirst("webdav:".count))),
           file.deletingLastPathComponent().path == root.path { return "" }
        return normalize(song.albumName ?? "")
    }

    private static func sameLabel(_ a: String, _ b: String) -> Bool {
        a.trimmingCharacters(in: .whitespacesAndNewlines)
            .caseInsensitiveCompare(b.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame
    }

    /// A busy file can remain queued for deletion. Only a confirmed absence of a
    /// previously readable file counts as a completed deletion.
    static func removalCompleted(_ conflict: WebDavConflict) -> Bool {
        guard conflict.localSize != nil else { return false }
        do {
            _ = try FileManager.default.attributesOfItem(atPath: conflict.localPath)
            return false
        } catch let error as CocoaError {
            return error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile
        } catch {
            return false
        }
    }

    static func normalize(_ raw: String) -> String {
        raw.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private static func artistsAgree(_ local: String, _ remote: String) -> Bool {
        guard !missingArtists.contains(local), !missingArtists.contains(remote) else { return false }
        if local == remote { return true }
        // Only an explicit guest credit can extend a name for manual review.
        return [" feat ", " ft ", " featuring "].contains {
            remote.hasPrefix(local + $0) || local.hasPrefix(remote + $0)
        }
    }
}

/// Upstream `WebDavConflictAlert`, in a native sheet.
///
/// Keep Both is the emphasised, non-destructive answer — the copies live in
/// different libraries and coexisting is a state that needs no work. Keep
/// Remote deletes the local file for real and refreshes Downloads; Skip leaves
/// this one undecided and moves on. With several clashes queued, Apply to All
/// carries the same answer through the rest.
struct WebDavConflictAlert: View {
    let conflict: WebDavConflict
    let rest: [WebDavConflict]
    /// The next conflict to show, or nil to close.
    let onDone: (WebDavConflict?) -> Void

    @Environment(ToastCenter.self) private var toast
    @State private var applyToAll = false

    private var batchSelected: Bool { applyToAll && !rest.isEmpty }
    private var needsIndividualReview: Bool {
        batchSelected && !WebDavConflictDetector.canDeleteTogether([conflict] + rest)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                reviewContent
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(20)
            }
            .navigationTitle("Sync Conflict")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
        }
        #if os(macOS)
        .frame(minWidth: 380, minHeight: 400)
        #endif
    }

    private var reviewContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("“\(conflict.title)” is in two places")
                .font(.headline)
            Text("This download and a track on your WebDAV share name the same song.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Group {
                HStack {
                    Text("On this device").foregroundStyle(.secondary)
                    Spacer()
                    Text(localDetail).monospacedDigit()
                }
                HStack {
                    Text("On the share").foregroundStyle(.secondary)
                    Spacer()
                    Text(remoteDetail)
                }
            }
            .font(.subheadline)
            if !rest.isEmpty {
                Toggle("Apply to all \(rest.count + 1) conflicts", isOn: $applyToAll)
                    .font(.subheadline)
                if needsIndividualReview {
                    Text("Review these downloads individually before deleting local copies.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            Button("Keep Both") {
                toast.show("Kept both copies of “\(conflict.title)”")
                advance(deletingLocal: false, applyEverywhere: batchSelected)
            }
            .buttonStyle(.borderedProminent)
            .frame(maxWidth: .infinity)
            Button("Keep Remote — Delete Local Copy", role: .destructive) {
                advance(deletingLocal: true, applyEverywhere: batchSelected)
            }
            .disabled(needsIndividualReview)
            .buttonStyle(.bordered)
            .frame(maxWidth: .infinity)
            Button("Skip", role: .cancel) {
                advance(deletingLocal: false, applyEverywhere: batchSelected)
            }
            .frame(maxWidth: .infinity)
        }
    }

    private var localDetail: String {
        var parts = [conflict.artist, conflict.localAlbum].filter { !$0.isEmpty }
        if let size = conflict.localSize {
            parts.append(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
        }
        if let modified = conflict.localModified {
            parts.append(modified.formatted(date: .abbreviated, time: .omitted))
        }
        return parts.isEmpty ? "Downloaded file" : parts.joined(separator: " · ")
    }

    private var remoteDetail: String {
        [conflict.remoteArtist, conflict.remoteAlbum ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// Resolve this conflict and, when asked, the rest behind it.
    ///
    /// The downloads store owns deletion, including playback leases and sidecars.
    private func advance(deletingLocal: Bool, applyEverywhere: Bool) {
        if deletingLocal {
            let downloads = DownloadStore.shared
            let share = WebDavStore.shared
            let current = WebDavConflictDetector.conflicts(
                remote: share.albums.flatMap(\.songs), local: downloads.items, shareRoot: share.url
            )
            let targets = WebDavConflictDetector.deletionTargets(
                conflict, rest: rest, current: current, batch: applyEverywhere
            )
            guard !targets.isEmpty else {
                toast.show("Review these downloads individually before deleting local copies.", kind: .info)
                onDone(nil)
                return
            }
            downloads.delete(Set(targets.map(\.localPath)))
            if targets.allSatisfy(WebDavConflictDetector.removalCompleted) {
                toast.show(targets.count == 1
                    ? "Deleted the local copy of “\(conflict.title)”"
                    : "Deleted \(targets.count) local copies")
            } else {
                toast.show("Some local copies are still on this device. Check Downloads.", kind: .info)
            }
        }
        if applyEverywhere {
            onDone(nil)
        } else {
            onDone(rest.first)
        }
    }
}
