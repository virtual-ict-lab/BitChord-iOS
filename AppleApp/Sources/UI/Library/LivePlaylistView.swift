import SwiftUI

struct LivePlaylistView: View {
    let rule: SmartPlaylist
    let history: [String: ListeningStore.Track]
    @State private var imported: [ImportedListeningHistory.Counts] = []
    @State private var importRevision = 0
    @State private var historyError: String?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { clock in
            let songs = LivePlaylistSong.qualifying(rule, history: history, now: clock.date, imported: imported)
            LivePlaylistResults(rule: rule, songs: songs, historyError: historyError)
        }
        .onReceive(NotificationCenter.default.publisher(for: ImportedListeningHistory.changed)) { _ in importRevision += 1 }
        .task(id: importRevision) {
            do {
                let counts = try await ImportedListeningHistory.shared.counts()
                try Task.checkCancellation()
                imported = counts
                historyError = nil
            } catch { if !Task.isCancelled { historyError = error.localizedDescription } }
        }
    }
}

private struct LivePlaylistResults: View {
    let rule: SmartPlaylist
    let songs: [LivePlaylistSong]
    let historyError: String?
    @Environment(PlaybackController.self) private var controller
    @State private var search = LivePlaylistSearch()
    @State private var refresh = 0
    @State private var retry = 0

    var body: some View {
        let request = LivePlaylistSearchRequest(songs: songs, refresh: refresh, retry: retry)
        List {
            if let historyError { Text(historyError) }
            LivePlaylistStatus(request: request, search: search) { retry += 1 }
            LivePlaylistRows(search: search, play: { play($0, request: request) }, choose: choose)
        }
        .onChange(of: songs, initial: true) { _, _ in updateOrder() }
        .onChange(of: rule.preferredShows) { _, _ in updateOrder() }
        .onChange(of: request, initial: true) { _, request in start(request) }
        .onAppear { start(request) }
        .refreshable { refresh += 1 }
        .onDisappear { search.leave() }
    }

    private func updateOrder() {
        search.updateRows(songs: songs, preferred: rule.preferredShows ?? [:])
    }

    private func start(_ request: LivePlaylistSearchRequest) {
        search.start(request) { song, scope in
            let hits = try await InnertubeSearch.shared.search("\(song.artist) \(song.title) live", scope: scope.rawValue)
            return hits.filter(\.isTrack).map { hit in
                var entry = hit.asEntry()
                entry.isVideo = hit.isVideo == true
                return entry
            }
        }
    }

    private func play(_ row: LivePlaylistSearch.Row, request: LivePlaylistSearchRequest) {
        let rows = search.rows
        guard let index = rows.firstIndex(where: { $0.id == row.id }) else { return }
        let entries = rows.compactMap(\.entry)
        let contextID = "smart:\(rule.id)"
        if search.completed == request {
            search.endPlayback()
            controller.play(entries, at: index, context: rule.name, contextID: contextID, boundedContext: true, playlistRow: true)
        } else {
            let player = controller
            let generation = PageSession.generation()
            guard let token = player.playLiveSearch(entries, at: index, title: rule.name, contextID: contextID) else { return }
            search.follow(knownSongIDs: Set(rows.map(\.id)), active: {
                player.liveSearchQueue?.token == token && PageSession.generation() == generation
            }, append: { entry in player.appendLiveSearch([entry], token: token) },
               finish: { player.finishLiveSearch(token: token) })
        }
    }

    private func choose(_ entry: QueueEntry, for song: LivePlaylistSong) {
        guard var current = SmartPlaylistStore.shared.lists.first(where: { $0.id == rule.id }) else { return }
        var choices = current.preferredShows ?? [:]
        choices[song.id] = entry
        current.preferredShows = choices
        SmartPlaylistStore.shared.save(current)
    }
}

private struct LivePlaylistStatus: View {
    let request: LivePlaylistSearchRequest
    let search: LivePlaylistSearch
    let retry: () -> Void

    var body: some View {
        if request.songs.isEmpty {
            Text("No songs match these conditions.")
        } else if search.completed != request {
            HStack {
                ProgressView("Finding live recordings…")
                Spacer()
                Text(verbatim: "\(min(search.finishedSongCount, request.songs.count)) / \(request.songs.count)")
                    .monospacedDigit().foregroundStyle(.secondary)
            }
        } else if search.hasFailures {
            Button("Retry live search", action: retry)
        } else if search.rows.isEmpty {
            Text("No matching live recordings found.")
        }
    }
}

private struct LivePlaylistRows: View {
    let search: LivePlaylistSearch
    let play: (LivePlaylistSearch.Row) -> Void
    let choose: (QueueEntry, LivePlaylistSong) -> Void

    var body: some View {
        ForEach(search.rows) { row in
            LivePerformanceRow(row: row, play: { play(row) }, choose: { choose($0, row.song) })
        }
    }
}

private struct LivePerformanceRow: View {
    let row: LivePlaylistSearch.Row
    let play: () -> Void
    let choose: (QueueEntry) -> Void
    @Environment(PlaybackController.self) private var controller

    var body: some View {
        if let entry = row.entry {
            let options = row.performances
            VStack(alignment: .leading) {
                SongRow(entry: entry, play: play, playNext: { controller.playNext(entry) },
                        addToQueue: { controller.addToQueue(entry) })
                if options.count > 1 {
                    Menu {
                        ForEach(options) { option in
                            Button { choose(option) } label: {
                                if option.id == entry.id { Label(showLabel(option), systemImage: "checkmark") }
                                else { Text(verbatim: showLabel(option)) }
                            }
                        }
                    } label: {
                        Label("Choose performance", systemImage: "music.mic")
                        Text(verbatim: showLabel(entry))
                    }
                }
            }
        }
    }

    private func showLabel(_ entry: QueueEntry) -> String {
        [entry.title, entry.albumName, entry.durationText].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}
