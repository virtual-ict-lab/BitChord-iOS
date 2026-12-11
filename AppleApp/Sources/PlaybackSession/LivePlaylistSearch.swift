import Foundation
import Observation

struct LivePlaylistSearchRequest: Equatable {
    let songs: [LivePlaylistSong]
    let refresh: Int
    let retry: Int
    let songIDs: Set<String>

    init(songs: [LivePlaylistSong], refresh: Int, retry: Int) {
        self.songs = songs
        self.refresh = refresh
        self.retry = retry
        songIDs = Set(songs.map(\.id))
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        // A play can change a song's rank while its search is still running.
        lhs.refresh == rhs.refresh && lhs.retry == rhs.retry && lhs.songIDs == rhs.songIDs
    }
}

@MainActor @Observable
final class LivePlaylistSearch {
    enum Scope: String, CaseIterable, Sendable { case songs = "SONGS", videos = "VIDEOS" }
    typealias Lookup = @MainActor @Sendable (LivePlaylistSong, Scope) async throws -> [QueueEntry]

    // The native search bridge can finish a request after SwiftUI cancels its task.
    // Share its three slots across refreshes and open playlist screens.
    private static let limit = 3
    private static var inUse = 0
    private static var waiters: [CheckedContinuation<Void, Never>] = []

    private struct Playback {
        var knownSongIDs: Set<String>
        let active: () -> Bool
        let append: (QueueEntry) -> Void
        let finish: () -> Void
    }
    @ObservationIgnored private var playback: Playback?
    @ObservationIgnored private var visible = true
    @ObservationIgnored private var scheduled: LivePlaylistSearchRequest?
    @ObservationIgnored private var worker: Task<Void, Never>?

    private struct Job: Hashable, Sendable {
        let song: LivePlaylistSong
        let scope: Scope
    }

    @Observable final class Row: Identifiable {
        let song: LivePlaylistSong
        var id: String { song.id }
        @ObservationIgnored private var pages: [Scope: [QueueEntry]] = [:]
        fileprivate var preferred: QueueEntry?
        private(set) var options: [QueueEntry] = []

        init(_ song: LivePlaylistSong) { self.song = song }
        var entry: QueueEntry? { preferred ?? options.first }
        var performances: [QueueEntry] {
            if let preferred, !options.contains(where: { $0.id == preferred.id }) { return options + [preferred] }
            return options
        }

        fileprivate func replace(_ scope: Scope, with entries: [QueueEntry]) {
            pages[scope] = entries
            var byID: [String: QueueEntry] = [:]
            var ids: [String] = []
            for scope in Scope.allCases {
                for entry in pages[scope] ?? [] where byID[entry.id] == nil {
                    byID[entry.id] = entry
                    ids.append(entry.id)
                }
            }
            // An arriving alternative must not move the first available recording
            // out from under the listener. A successful refresh can remove old hits.
            let previous = Set(options.map(\.id))
            options = options.compactMap { byID[$0.id] } + ids.filter { !previous.contains($0) }.compactMap { byID[$0] }
        }
    }

    @ObservationIgnored private var matches: [String: Row] = [:]
    @ObservationIgnored private var ranks: [String: Int] = [:]
    private(set) var rows: [Row] = []
    private var failures: Set<Job> = []
    @ObservationIgnored private var succeeded: Set<Job> = []
    @ObservationIgnored private var refreshVersion: Int?
    @ObservationIgnored private var generation = UUID()
    private(set) var completed: LivePlaylistSearchRequest?
    private(set) var finishedSongCount = 0
    var hasFailures: Bool { !failures.isEmpty }

    /// A search belongs to the open screen until the listener plays its results.
    /// The same task can then finish filling that queue after navigation.
    func start(_ request: LivePlaylistSearchRequest, search: @escaping Lookup) {
        visible = true
        if scheduled == request, worker != nil || completed == request { return }
        worker?.cancel()
        scheduled = request
        worker = Task {
            await run(request, search: search)
            guard !Task.isCancelled, scheduled == request else { return }
            worker = nil
            endPlayback()
        }
    }

    func leave() {
        visible = false
        if playback?.active() != true {
            worker?.cancel()
            worker = nil
            endPlayback()
        }
    }

    func follow(knownSongIDs: Set<String>, active: @escaping () -> Bool,
                append: @escaping (QueueEntry) -> Void, finish: @escaping () -> Void) {
        endPlayback()
        playback = Playback(knownSongIDs: knownSongIDs, active: active, append: append, finish: finish)
        // The native row may still be using the snapshot from before the last response.
        for row in rows where !knownSongIDs.contains(row.id) {
            if let entry = row.entry { offerToPlayback(songID: row.id, entry: entry) }
        }
        if let scheduled, completed == scheduled { endPlayback() }
    }

    fileprivate func offerToPlayback(songID: String, entry: QueueEntry) {
        guard let active = playback?.active else { return }
        guard active() else { endPlayback(); return }
        if playback?.knownSongIDs.insert(songID).inserted == true { playback?.append(entry) }
    }

    func endPlayback() {
        let finish = playback?.finish
        playback = nil
        finish?()
    }

    func options(for song: LivePlaylistSong) -> [QueueEntry] { matches[song.id]?.options ?? [] }

    /// History order and saved performances can change without starting another network search.
    func updateRows(songs: [LivePlaylistSong], preferred: [String: QueueEntry]) {
        ranks = Dictionary(uniqueKeysWithValues: songs.enumerated().map { ($0.element.id, $0.offset) })
        matches = matches.filter { ranks[$0.key] != nil }
        var ordered: [Row] = []
        for song in songs {
            let choice = preferred[song.id].flatMap { song.accepts($0) ? $0 : nil }
            guard choice != nil || matches[song.id] != nil else { continue }
            let row = matches[song.id] ?? Row(song)
            matches[song.id] = row
            let wasVisible = row.entry != nil
            if row.preferred != choice { row.preferred = choice }
            if let entry = row.entry {
                ordered.append(row)
                if !wasVisible { offerToPlayback(songID: song.id, entry: entry) }
            }
        }
        if !rows.elementsEqual(ordered, by: { $0 === $1 }) { rows = ordered }
    }

    private func publish(_ hits: [QueueEntry], for job: Job) {
        let id = job.song.id
        guard !hits.isEmpty || matches[id] != nil else { return }
        let row = matches[id] ?? Row(job.song)
        let wasVisible = row.entry != nil
        row.replace(job.scope, with: hits)
        matches[id] = row
        guard let rank = ranks[id] else { return }
        if let entry = row.entry { offerToPlayback(songID: id, entry: entry) }
        guard wasVisible != (row.entry != nil) else { return }
        // Only this song's position changes. An empty scope or another concert
        // of an already-visible song never invalidates the list of rows.
        var lower = rows.startIndex, upper = rows.endIndex
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if (ranks[rows[middle].id] ?? .max) < rank { lower = middle + 1 } else { upper = middle }
        }
        if row.entry != nil { rows.insert(row, at: lower) }
        else if lower < rows.count, rows[lower].id == id { rows.remove(at: lower) }
    }

    func run(_ request: LivePlaylistSearchRequest, search: @escaping Lookup) async {
        guard !Task.isCancelled else { return }
        let token = UUID()
        generation = token
        completed = nil
        if ranks.count != request.songIDs.count || !ranks.keys.allSatisfy(request.songIDs.contains) {
            updateRows(songs: request.songs, preferred: matches.compactMapValues(\.preferred))
        }
        if refreshVersion != request.refresh {
            succeeded.removeAll()
            refreshVersion = request.refresh
        } else {
            succeeded = succeeded.filter { request.songIDs.contains($0.song.id) }
        }
        failures.removeAll()
        var jobs: [Job] = []
        var remaining: [String: Int] = [:]
        for song in request.songs {
            for scope in Scope.allCases {
                let job = Job(song: song, scope: scope)
                if !succeeded.contains(job) {
                    jobs.append(job)
                    remaining[song.id, default: 0] += 1
                }
            }
        }
        finishedSongCount = request.songIDs.count - remaining.count
        var pending = jobs.makeIterator()
        await withTaskGroup(of: (Job, [QueueEntry]?).self) { group in
            func schedule(_ job: Job) {
                group.addTask { (job, await self.lookup(job, token: token, search: search)) }
            }
            // A slow video or a failed lookup must not stall the other song searches.
            for _ in 0..<Self.limit {
                if let job = pending.next() { schedule(job) }
            }
            while let (job, entries) = await group.next() {
                guard generation == token, !Task.isCancelled, visible || playback?.active() == true else {
                    group.cancelAll()
                    return
                }
                if let entries {
                    succeeded.insert(job)
                    let hits = entries.filter(job.song.accepts).map { hit in
                        var entry = hit
                        entry.requiresOriginalRecording = true
                        if job.scope == .videos { entry.isVideo = true }
                        return entry
                    }
                    publish(hits, for: job)
                } else {
                    failures.insert(job)
                }
                remaining[job.song.id, default: 1] -= 1
                if remaining[job.song.id] == 0 { finishedSongCount += 1 }
                if let next = pending.next() { schedule(next) }
            }
        }
        if generation == token, !Task.isCancelled, visible || playback?.active() == true { completed = request }
    }

    private func lookup(_ job: Job, token: UUID, search: Lookup) async -> [QueueEntry]? {
        guard generation == token, !Task.isCancelled, visible || playback?.active() == true else { return nil }
        if Self.inUse == Self.limit {
            await withCheckedContinuation { Self.waiters.append($0) }
        } else {
            Self.inUse += 1
        }
        defer {
            if Self.waiters.isEmpty { Self.inUse -= 1 }
            else { Self.waiters.removeFirst().resume() }
        }
        guard generation == token, !Task.isCancelled, visible || playback?.active() == true else { return nil }
        return try? await search(job.song, job.scope)
    }
}
