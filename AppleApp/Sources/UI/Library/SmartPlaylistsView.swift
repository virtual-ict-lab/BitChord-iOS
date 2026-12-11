import SwiftUI
import UniformTypeIdentifiers

struct SmartPlaylistsLink: View {
    var body: some View {
        PushLink {
            SmartPlaylistsView()
        } label: {
            Label("Smart Playlists", systemImage: "line.3.horizontal.decrease.circle")
        }
    }
}

private struct SmartPlaylistsView: View {
    private let store = SmartPlaylistStore.shared
    @State private var draft: SmartPlaylist?

    var body: some View {
        List {
            Button("New Smart Playlist", systemImage: "plus") { draft = SmartPlaylist() }
            Button("Live versions of frequently played songs", systemImage: "music.mic") {
                var list = SmartPlaylist()
                list.name = String(localized: "Frequently played live")
                list.source = .live
                list.minimumPlays = 5
                draft = list
            }
            PushLink {
                ListeningHistoryImportView()
            } label: {
                Label("Import listening history", systemImage: "square.and.arrow.down")
            }
            ForEach(store.lists) { list in
                PushLink {
                    SmartPlaylistDetail(id: list.id)
                } label: {
                    Text(verbatim: list.name)
                }
                .contextMenu {
                    Button("Edit") { draft = list }
                    Button("Delete Playlist", role: .destructive) { store.remove(list) }
                }
            }
            .onDelete { indices in
                for list in indices.map({ store.lists[$0] }) { store.remove(list) }
            }
        }
        .navigationTitle("Smart Playlists")
        .sheet(item: $draft) { SmartPlaylistEditor(draft: $0) }
    }
}

private struct SmartPlaylistEditor: View {
    @State var draft: SmartPlaylist
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                TextField("Playlist name", text: $draft.name)
                Picker("Choose songs from", selection: $draft.source) {
                    Text("On This Device").tag(SmartPlaylist.Source.device)
                    Text("Liked Music").tag(SmartPlaylist.Source.favorites)
                    Text("Live versions from listening history").tag(SmartPlaylist.Source.live)
                }
                if draft.source == .favorites {
                    Toggle("Available offline only", isOn: $draft.offlineOnly)
                }
                Picker("Last listened", selection: $draft.recency) {
                    Text("Any time").tag(SmartPlaylist.Recency.any)
                    Text("Within the last").tag(SmartPlaylist.Recency.within)
                    Text("Not in the last").tag(SmartPlaylist.Recency.outside)
                }
                if draft.recency != .any {
                    Stepper("\(draft.days) days", value: $draft.days, in: 1...365)
                }
                Stepper("Minimum plays: \(draft.minimumPlays)", value: $draft.minimumPlays, in: 0...100)
            }
            .formStyle(.grouped)
            .navigationTitle("Smart Playlist")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        draft.name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
                        SmartPlaylistStore.shared.save(draft)
                        dismiss()
                    }
                    .disabled(draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 380, minHeight: 350)
        #endif
    }
}

private struct SmartPlaylistDetail: View {
    let id: UUID
    @Environment(PlaybackController.self) private var controller
    @Environment(AuthController.self) private var auth
    @Environment(\.scenePhase) private var phase
    @State private var history: [String: ListeningStore.Track] = [:]
    @State private var favorites: [QueueEntry] = []
    @State private var loadedGeneration: Int64?
    @State private var idsOnly = false
    @State private var loadError: String?
    @State private var draft: SmartPlaylist?
    @State private var reload = UUID()

    var body: some View {
        Group {
            if let list = SmartPlaylistStore.shared.lists.first(where: { $0.id == id }) {
                Group {
                    if list.source == .live {
                        LivePlaylistView(rule: list, history: history).id(auth.sessionEpoch)
                    } else {
                        TimelineView(.periodic(from: .now, by: 60)) { clock in
                            let songs = entries(list, now: clock.date)
                            List {
                                if list.source == .favorites && !auth.signedIn {
                                    Button("Sign In") { auth.loginPresented = true }
                                } else if list.source == .favorites, let loadError, songs.isEmpty {
                                    Text(loadError)
                                    Button("Retry") { reload = UUID() }
                                } else if list.source == .favorites && loadedGeneration != PageSession.generation() {
                                    ProgressView()
                                } else if songs.isEmpty {
                                    Text("No songs match these conditions.")
                                }
                                ForEach(Array(songs.enumerated()), id: \.element.id) { index, entry in
                                    SongRow(entry: entry, play: {
                                        controller.play(songs, at: index, context: list.name, contextID: "smart:\(id)")
                                    }, playNext: { controller.playNext(entry) }, addToQueue: { controller.addToQueue(entry) })
                                }
                            }
                        }
                    }
                }
                .navigationTitle(list.name)
                .toolbar { Button("Edit") { draft = list } }
                .task(id: "\(list.source.rawValue)-\(list.offlineOnly)-\(auth.sessionEpoch)-\(reload)") {
                    await loadFavorites(for: list)
                }
            }
        }
        .sheet(item: $draft) { SmartPlaylistEditor(draft: $0) }
        .onAppear {
            history = ListeningStore.shared.smartPlaylistHistory()
            DownloadStore.shared.refresh()
        }
        .onReceive(NotificationCenter.default.publisher(for: ListeningStore.smartHistoryChanged)) { event in
            if let track = event.object as? ListeningStore.Track { history[track.id] = track }
            else { history = ListeningStore.shared.smartPlaylistHistory() }
        }
        .onReceive(NotificationCenter.default.publisher(for: LibraryActions.favoritesChanged)) { _ in reload = UUID() }
        .onChange(of: phase) { _, phase in
            if phase == .active { reload = UUID() }
        }
    }

    private func entries(_ rule: SmartPlaylist, now: Date) -> [QueueEntry] {
        let downloads = DownloadStore.shared
        var origins: [String: String] = [:]
        var local = LocalLibrary.shared.tracks.map(QueueEntry.from)
        var paths = Set(local.map(\.id))
        for track in downloads.items {
            origins[track.path] = downloads.selectedYouTubeVideoId(for: track.path)
            guard paths.insert(track.path).inserted else { continue }
            local.append(QueueEntry(id: track.path, title: track.title, artist: track.artist, source: track.path,
                                    thumbnailUrl: track.artworkURL, durationText: nil, albumName: track.album,
                                    artworkData: track.artwork, isLocal: true, publicArtworkURL: track.publicArtworkURL))
        }

        if rule.source == .favorites {
            guard auth.signedIn, loadedGeneration == PageSession.generation(), !idsOnly || rule.offlineOnly else { return [] }
        }
        return rule.entries(local: local, favorites: favorites, origins: origins, history: history, now: now)
    }

    private func loadFavorites(for rule: SmartPlaylist) async {
        let generation = PageSession.generation()
        if loadedGeneration != generation { favorites = []; loadedGeneration = nil }
        loadError = nil
        guard rule.source == .favorites, auth.signedIn else { return }
        // Keep only favorite IDs for offline matching, scoped to the active profile.
        let cacheKey = "smartPlaylistFavoriteIDs." + PageSession.capture().partition
        if rule.offlineOnly, loadedGeneration != generation,
           let ids = UserDefaults.standard.stringArray(forKey: cacheKey) {
            idsOnly = true
            favorites = ids.map { QueueEntry.youtube(videoId: $0, title: "", artist: "") }
            loadedGeneration = generation
        }
        do {
            var page = try await InnertubeDetail.shared.browse(browseId: "VLLM", force: true)
            var rows = page.songs.map { $0.asEntry() }
            var tokens: Set<String> = []
            while let token = page.continuation, !token.isEmpty {
                try Task.checkCancellation()
                guard PageSession.generation() == generation else { return }
                guard tokens.insert(token).inserted else { throw CocoaError(.fileReadCorruptFile) }
                page = try await InnertubeDetail.shared.more(token: token)
                rows.append(contentsOf: page.songs.map { $0.asEntry() })
            }
            guard !Task.isCancelled, PageSession.generation() == generation else { return }
            UserDefaults.standard.set(rows.map(\.id), forKey: cacheKey)
            idsOnly = false
            favorites = rows
            loadedGeneration = generation
        } catch {
            guard !Task.isCancelled, PageSession.generation() == generation else { return }
            loadError = error.localizedDescription
        }
    }
}

private struct ListeningHistoryImportView: View {
    @State private var choosing = false
    @State private var importing = false
    @State private var report: ImportedListeningHistory.Report?
    @State private var failure: String?

    var body: some View {
        List {
            Section("YouTube Music") {
                Text("In Google Takeout, export YouTube watch history as JSON. Unzip the archive and select the watch history JSON file.")
            }
            Section("Spotify") {
                Text("Request your extended streaming history from Spotify. Unzip the archive and select the audio history JSON files. Tracks played for at least 30 seconds count.")
            }
            Button("Choose history files") { choosing = true }
                .disabled(importing)
            if importing { ProgressView() }
            if let report {
                if report.recoveredArchive { Text("The previous import was damaged. A backup was saved. Select all your history files again to restore missing plays.") }
                Text("Added \(report.added) · Already imported \(report.duplicates) · Skipped \(report.skipped)")
            }
            if let failure { Text(verbatim: failure) }
        }
        .navigationTitle("Import listening history")
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.json], allowsMultipleSelection: true) { result in
            do {
                let urls = try result.get()
                importing = true
                report = nil
                failure = nil
                Task {
                    defer { importing = false }
                    do {
                        let summary = try await ImportedListeningHistory.shared.importFiles(urls)
                        report = summary
                        if summary.added > 0 { NotificationCenter.default.post(name: ImportedListeningHistory.changed, object: nil) }
                    } catch { failure = error.localizedDescription }
                }
            } catch let error as CocoaError where error.code == .userCancelled {
                return
            } catch { failure = error.localizedDescription }
        }
    }
}
