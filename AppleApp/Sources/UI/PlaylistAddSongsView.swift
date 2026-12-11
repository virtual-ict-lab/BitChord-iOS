import SwiftUI
import BitChordShared

struct PlaylistAddSongsButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label("Add songs", systemImage: "plus")
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 8)
                .frame(minHeight: 32)
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule)
    }
}

struct PlaylistAddSongsView: View {
    let playlistTitle: String
    let members: [QueueEntry]
    let suggestions: [QueueEntry]
    var readMembers: (@MainActor () async throws -> Set<String>)? = nil
    var accountGeneration: Int64? = nil
    var receiptScope: String? = nil
    let add: @MainActor (QueueEntry) async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var songs: [QueueEntry] = []
    @State private var added: Set<String> = []
    @State private var saving: String?
    @State private var loading = true
    @State private var loadError: String?
    @State private var saveError: String?
    @State private var uncertainSong: QueueEntry?
    @State private var attempt = 0

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if loading {
                        ProgressView().frame(maxWidth: .infinity)
                    } else if songs.isEmpty {
                        if let loadError { Text(loadError).foregroundStyle(.secondary) }
                        else { Text("No recommendations available.").foregroundStyle(.secondary) }
                        Button("Retry") { attempt += 1 }
                    } else {
                        ForEach(songs) { song in
                            HStack(spacing: 12) {
                                ArtworkView(entry: song, side: 44)
                                    .clipShape(RoundedRectangle(cornerRadius: 5))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(song.title).lineLimit(1)
                                    Text(song.artist).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                                }
                                Spacer()
                                if saving == song.id {
                                    ProgressView().frame(width: 44, height: 44)
                                } else if added.contains(song.id) {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(Color.accentColor)
                                        .frame(width: 44, height: 44)
                                        .accessibilityLabel("Added")
                                } else {
                                    Button {
                                        guard saving == nil, !added.contains(song.id) else { return }
                                        saving = song.id
                                        Task { await save(song) }
                                    } label: {
                                        Image(systemName: "plus.circle").font(.title2)
                                            .frame(width: 44, height: 44)
                                    }
                                    .buttonStyle(.borderless)
                                    .disabled(saving != nil)
                                    .accessibilityLabel(Text("Add \(song.title)"))
                                }
                            }
                        }
                    }
                } header: {
                    Text("Recommended songs")
                }
            }
            .listStyle(.plain)
            .navigationTitle(playlistTitle)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.disabled(saving != nil)
                }
            }
        }
        .interactiveDismissDisabled(saving != nil)
        .task(id: attempt) { await load() }
        .alert("Couldn't add song", isPresented: Binding(
            get: { saveError != nil }, set: { if !$0 { saveError = nil } }
        )) {
            if let song = uncertainSong {
                Button("Check again") { saving = song.id; Task { await save(song) } }
                Button("Cancel", role: .cancel) {}
            } else {
                Button("OK") { saveError = nil }
            }
        } message: {
            Text(saveError ?? "")
        }
    }

    private func save(_ song: QueueEntry) async {
        defer { saving = nil }
        uncertainSong = nil
        saveError = nil
        let receipts = PlaylistAddReceipts.shared
        let key = receiptScope.map { $0 + "." + song.id }
        do {
            // Another device can edit the playlist while recommendations remain open.
            let verifiedMembers = try await readMembers?()
            if let accountGeneration, accountGeneration != PageSession.generation() { throw CancellationError() }
            if verifiedMembers?.contains(song.id) == true {
                if let key { receipts.reconciled(key) }
            } else if let key {
                if receipts.isWriting(key) {
                    throw PlaylistAddError(String(localized: "This song is being added."))
                }
                if !receipts.justAdded(key) {
                    if receipts.pending(key) != nil {
                        uncertainSong = song
                        throw PlaylistAddError(String(localized: "The song has not appeared yet. Check the playlist again later."))
                    }
                    receipts.begin(key)
                    var rejected = false
                    defer { receipts.end(key, rejected: rejected) }
                    do {
                        try await add(song)
                    } catch let error as PlaylistAddError {
                        rejected = error.rejected
                        if !rejected { uncertainSong = song }
                        throw error
                    }
                    receipts.confirm(key)
                }
            } else {
                try await add(song)
            }
            added.insert(song.id)
        } catch is CancellationError {
            return
        } catch {
            saveError = error.localizedDescription
        }
    }

    private func load() async {
        loading = true
        songs = []
        loadError = nil
        defer { if !Task.isCancelled { loading = false } }
        do {
            let verifiedMembers = try await readMembers?()
            try Task.checkCancellation()
            var excluded = (verifiedMembers ?? Set(members.compactMap(\.videoId))).union(added)
            if let receiptScope, let verifiedMembers {
                let receipts = PlaylistAddReceipts.shared
                receipts.reconcile(scope: receiptScope, members: verifiedMembers)
                excluded.formUnion(receipts.recentIDs(scope: receiptScope))
            }
            var choices = Self.candidates(suggestions, excluding: excluded)
            if choices.isEmpty, let seed = members.compactMap(\.videoId).last {
                let related = try await Self.related(to: seed)
                choices = Self.candidates(related, excluding: excluded)
            }
            if choices.isEmpty {
                try Task.checkCancellation()
                let feed = try await InnertubeFeed.shared.home()
                let tracks: [QueueEntry] = feed.shelves.flatMap(\.items).compactMap { card in
                    guard let videoID = card.videoId else { return nil }
                    return .youtube(videoId: videoID, title: card.title, artist: card.subtitle ?? "",
                                    thumbnailUrl: card.thumbnailUrl)
                }
                choices = Self.candidates(tracks, excluding: excluded)
            }
            guard !Task.isCancelled else { return }
            songs = choices
        } catch {
            guard !Task.isCancelled else { return }
            loadError = error.localizedDescription
        }
    }

    static func candidates(_ entries: [QueueEntry], excluding ids: Set<String>) -> [QueueEntry] {
        var seen = ids
        return entries.filter { song in
            guard let id = song.videoId, !id.isEmpty else { return false }
            return seen.insert(id).inserted
        }
    }

    private static func related(to seed: String) async throws -> [QueueEntry] {
        let json: String = try await withCheckedThrowingContinuation { continuation in
            AutoPlayBridge.shared.related(videoId: seed, callback: AutoPlayAdapter { json, message in
                if let json { continuation.resume(returning: json) }
                else { continuation.resume(throwing: PlaylistAddError(message)) }
            })
        }
        return try JSONDecoder().decode([DetailPageModel.SongPayload].self, from: Data(json.utf8))
            .map { $0.asEntry() }
    }
}

struct PlaylistAddError: LocalizedError {
    let errorDescription: String?
    let rejected: Bool

    init(_ message: String?, rejected: Bool = false) {
        self.rejected = rejected
        errorDescription = message ?? String(localized: "Couldn't load recommended songs.")
    }
}
