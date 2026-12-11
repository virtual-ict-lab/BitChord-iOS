import Foundation
import Observation

@MainActor
private final class LiveCatalogue {
    typealias Scope = LivePlaylistSearch.Scope
    struct Key: Hashable {
        let song: LivePlaylistSong
        let scope: Scope
    }
    enum Failure: Error { case offline }
    var blocked: Set<Key> = []
    var response: [Key: Result<[QueueEntry], Failure>] = [:]
    var calls: [Key: Int] = [:]
    var waiting: [Key: [CheckedContinuation<Void, Never>]] = [:]
    var inFlight = 0
    var peakInFlight = 0

    func search(_ song: LivePlaylistSong, _ scope: Scope) async throws -> [QueueEntry] {
        let key = Key(song: song, scope: scope)
        calls[key, default: 0] += 1
        inFlight += 1
        peakInFlight = max(peakInFlight, inFlight)
        defer { inFlight -= 1 }
        if blocked.contains(key) {
            // An HTTP callback may still arrive after the view has cancelled its search.
            await withCheckedContinuation { waiting[key, default: []].append($0) }
        }
        return try (response[key] ?? .success([])).get()
    }

    func release(_ key: Key) {
        blocked.remove(key)
        for waiter in waiting.removeValue(forKey: key) ?? [] { waiter.resume() }
    }
}

@MainActor
private func eventually(_ predicate: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now.advanced(by: .seconds(2))
    while !predicate(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(2)) }
    return predicate()
}

private func performance(_ id: String, _ song: LivePlaylistSong) -> QueueEntry {
    .youtube(videoId: id, title: song.title + " (Live at Tokyo)", artist: song.artist)
}

@MainActor
func checkProgressiveLiveSearch() async {
    typealias Key = LiveCatalogue.Key
    let a = LivePlaylistSong(title: "Yellow", artist: "Coldplay")
    let b = LivePlaylistSong(title: "Clocks", artist: "Coldplay")
    let aSongs = Key(song: a, scope: .songs), aVideos = Key(song: a, scope: .videos)
    let bSongs = Key(song: b, scope: .songs), bVideos = Key(song: b, scope: .videos)
    let tokyo = performance("tokyo", a)
    let wembley = performance("wembley", a)
    let clocks = performance("clocks", b)
    let request = LivePlaylistSearchRequest(songs: [a, b], refresh: 0, retry: 0)
    let reordered = LivePlaylistSearchRequest(songs: [b, a], refresh: 0, retry: 0)
    check("changes in play-count rank alone keep the same live search request", request == reordered)
    let model = LivePlaylistSearch(), catalogue = LiveCatalogue()
    let saved = performance("saved-show", b)
    model.updateRows(songs: request.songs, preferred: [b.id: saved])
    let savedRow = model.rows.first
    check("a saved performance is already playable before the first lookup",
          model.rows.map(\.id) == [b.id] && savedRow?.entry?.id == saved.id)
    // Return the video first. The earlier song-scope lookup and both lookups for
    // the next song remain under test control; queue availability must not wait.
    catalogue.blocked = [aSongs, bSongs, bVideos]
    catalogue.response[aVideos] = .success([wembley, wembley])
    let partial = Task { await model.run(request) { try await catalogue.search($0, $1) } }
    let videoAppeared = await eventually { !model.options(for: a).isEmpty }
    check("first completed scope publishes its hit before the song or full request completes",
          videoAppeared && model.options(for: a).map(\.id) == ["wembley"] && model.completed == nil)
    check("late arrivals take their listening-history rank and keep the saved row in place",
          model.rows.map(\.id) == [a.id, b.id] && model.rows.last === savedRow)
    model.updateRows(songs: reordered.songs, preferred: [b.id: saved])
    check("a rank-only change reorders visible rows without replacing them",
          model.rows.map(\.id) == [b.id, a.id] && model.rows.first === savedRow)
    check("live video is marked as a video and must retain the exact performance",
          model.options(for: a).first?.isVideo == true && model.options(for: a).first?.requiresOriginalRecording == true)
    let studio = QueueEntry.youtube(videoId: "studio", title: a.title, artist: a.artist)
    let wrongArtist = QueueEntry.youtube(videoId: "tribute", title: tokyo.title, artist: "A tribute band")
    let cover = QueueEntry.youtube(videoId: "cover", title: a.title + " (Live karaoke)", artist: a.artist)
    catalogue.response[aSongs] = .success([studio, wrongArtist, cover, wembley, tokyo])
    catalogue.release(aSongs)
    let songsAppeared = await eventually { model.options(for: a).count >= 2 }
    check("new scope appends a distinct concert without moving or duplicating the first visible option",
          songsAppeared && model.options(for: a).map(\.id) == ["wembley", "tokyo"])
    check("a stalled second song does not hide the first song's playable results",
          model.options(for: b).isEmpty && model.completed == nil && model.options(for: a).allSatisfy { $0.requiresOriginalRecording == true })
    catalogue.response[bSongs] = .success([clocks])
    catalogue.release(bSongs)
    let otherAppeared = await eventually { model.options(for: b).first?.id == clocks.id }
    check("a second song can publish its first result while its video scope is still pending", otherAppeared && model.completed == nil)
    check("a newly found alternate preserves the chosen performance and both menu options",
          savedRow?.entry?.id == saved.id && savedRow?.performances.map(\.id) == [clocks.id, saved.id])
    catalogue.response[bVideos] = .failure(.offline)
    catalogue.release(bVideos)
    await partial.value
    check("one failed scope leaves successful results available and requests a retry",
          model.hasFailures && model.completed == request && model.options(for: b).map(\.id) == ["clocks"])
    check("live catalogue lookups are bounded while multiple songs are pending", catalogue.peakInFlight <= 3)

    let before = catalogue.calls
    let retry = LivePlaylistSearchRequest(songs: request.songs, refresh: 0, retry: 1)
    catalogue.response[bVideos] = .success([clocks, performance("paris", b)])
    await model.run(retry) { try await catalogue.search($0, $1) }
    check("retry requests just the failed scope and keeps completed song and video lookups",
          catalogue.calls == before.merging([bVideos: 1], uniquingKeysWith: +))
    check("successful retry clears failure and merges only new video IDs",
          !model.hasFailures && model.completed == retry && model.options(for: b).map(\.id) == ["clocks", "paris"])

    let refresh = LivePlaylistSearchRequest(songs: [a], refresh: 1, retry: 0)
    model.updateRows(songs: refresh.songs, preferred: [:])
    let newer = LiveCatalogue()
    newer.blocked = [aSongs, aVideos]
    let refreshTask = Task { await model.run(refresh) { try await newer.search($0, $1) } }
    let began = await eventually { newer.waiting.count == 2 }
    check("manual refresh retains visible choices while removing songs excluded by the latest conditions",
          began && model.options(for: a).map(\.id) == ["wembley", "tokyo"] && model.options(for: b).isEmpty)
    newer.response[aSongs] = .failure(.offline)
    newer.response[aVideos] = .success([])
    newer.release(aSongs)
    newer.release(aVideos)
    await refreshTask.value
    check("failed refresh preserves its previous scope and successful empty scope expires its old results",
          model.hasFailures && model.options(for: a).map(\.id) == ["wembley", "tokyo"])
    let lastCalls = newer.calls
    let recover = LivePlaylistSearchRequest(songs: [a], refresh: 1, retry: 1)
    newer.response[aSongs] = .success([performance("new", a)])
    await model.run(recover) { try await newer.search($0, $1) }
    check("an empty successful scope is reused and retry replaces the previous failed scope's outdated choices",
          !model.hasFailures && newer.calls == lastCalls.merging([aSongs: 1], uniquingKeysWith: +)
              && model.options(for: a).map(\.id) == ["new"])

    // A cancelled client can still deliver a late HTTP result. A newer query must
    // finish without waiting for it and its state must survive that late result.
    let old = LiveCatalogue()
    old.blocked = [aSongs, aVideos]
    old.response[aSongs] = .success([performance("stale", a)])
    old.response[aVideos] = .failure(.offline)
    let oldRequest = LivePlaylistSearchRequest(songs: [a], refresh: 2, retry: 0)
    let oldTask = Task { await model.run(oldRequest) { try await old.search($0, $1) } }
    check("old generation started", await eventually { old.waiting.count == 2 })
    let replacement = LivePlaylistSearchRequest(songs: [a], refresh: 3, retry: 0)
    let current = LiveCatalogue()
    current.response[aSongs] = .success([performance("current", a)])
    await model.run(replacement) { try await current.search($0, $1) }
    old.release(aSongs)
    old.release(aVideos)
    await oldTask.value
    check("superseded late success and failure cannot change current rows, completion or retry state",
          model.completed == replacement && !model.hasFailures && model.options(for: a).map(\.id) == ["current"])

    let cancelledRequest = LivePlaylistSearchRequest(songs: [a], refresh: 4, retry: 0)
    let cancelled = LiveCatalogue()
    cancelled.blocked = [aSongs, aVideos]
    cancelled.response[aSongs] = .success([performance("cancelled", a)])
    let cancelledTask = Task { await model.run(cancelledRequest) { try await cancelled.search($0, $1) } }
    check("request to cancel started", await eventually { cancelled.waiting.count == 2 })
    cancelledTask.cancel()
    cancelled.release(aSongs)
    cancelled.release(aVideos)
    await cancelledTask.value
    check("cancel without replacement ignores late callbacks and keeps previously published choices",
          model.completed != cancelledRequest && !model.hasFailures && model.options(for: a).map(\.id) == ["current"])
    let sparse = LivePlaylistSearch()
    let seeds = (0..<500).map { LivePlaylistSong(title: "Track \($0)", artist: "Artist") }
    let pinned = performance("saved", seeds[499])
    sparse.updateRows(songs: seeds, preferred: [seeds[499].id: pinned])
    let listChange = Progress(totalUnitCount: 1)
    withObservationTracking { _ = sparse.rows.count } onChange: { listChange.completedUnitCount = 1 }
    await sparse.run(.init(songs: seeds, refresh: 0, retry: 0)) { _, _ in [] }
    check("1,000 empty catalogue responses advance progress without invalidating the displayed rows",
          sparse.finishedSongCount == 500 && sparse.rows.first?.entry?.id == pinned.id && listChange.completedUnitCount == 0)
    await checkLiveSearchCapacityAcrossGenerations()
    await checkLiveQueueAfterLeaving(switchQueue: false)
    await checkLiveQueueAfterLeaving(switchQueue: true)
}

@MainActor
private func checkLiveQueueAfterLeaving(switchQueue: Bool) async {
    let model = LivePlaylistSearch(), catalogue = LiveCatalogue()
    let seeds = ["Yellow", "Clocks", "Sparks"].map { LivePlaylistSong(title: $0, artist: "Coldplay") }
    let request = LivePlaylistSearchRequest(songs: seeds, refresh: 0, retry: 0)
    let audio = seeds.map { LiveCatalogue.Key(song: $0, scope: .songs) }
    let videos = seeds.map { LiveCatalogue.Key(song: $0, scope: .videos) }
    catalogue.blocked = Set(videos + [audio[2]])
    for index in seeds.indices {
        catalogue.response[audio[index]] = .success([performance("audio-\(index)", seeds[index])])
        catalogue.response[videos[index]] = .success([performance("alternate-\(index)", seeds[index])])
    }
    model.updateRows(songs: seeds, preferred: [:])
    model.start(request) { try await catalogue.search($0, $1) }
    check("queue handoff fixture discovers the first two songs", await eventually { model.rows.count == 2 })
    var active = true
    var appended: [String] = []
    var finishes = 0
    // The UI began its queue with the first visible row. The second appeared
    // before this handoff; the third is still being searched.
    model.follow(knownSongIDs: [seeds[0].id], active: { active },
                 append: { appended.append($0.id) }, finish: { finishes += 1 })
    check("queue handoff immediately picks up a row discovered after the tapped snapshot",
          appended == ["audio-1"])
    model.start(request) { try await catalogue.search($0, $1) }
    model.leave()
    if switchQueue { active = false }
    catalogue.release(audio[2])
    for key in videos { catalogue.release(key) }
    check("leaving a followed search closes its queue handoff once",
          await eventually { finishes == 1 })
    if switchQueue {
        check("late results do not append to a different playing queue", appended == ["audio-1"])
    } else {
        check("a search started on screen finishes into the active queue after leaving",
              model.completed == request && finishes == 1 && appended.count == 2 && appended.first == "audio-1"
                  && ["audio-2", "alternate-2"].contains(appended[1]))
        check("handing playback the same in-flight search does not issue duplicate catalogue lookups",
              (audio + videos).allSatisfy { catalogue.calls[$0] == 1 })
    }
}

@MainActor
private func checkLiveSearchCapacityAcrossGenerations() async {
    typealias Key = LiveCatalogue.Key
    let catalogue = LiveCatalogue(), model = LivePlaylistSearch()
    let songs = ["Old one", "Old two", "Cancelled", "Superseded", "Latest"].map { LivePlaylistSong(title: $0, artist: "Artist") }
    func keys(_ song: LivePlaylistSong) -> [Key] {
        LivePlaylistSearch.Scope.allCases.map { Key(song: song, scope: $0) }
    }
    let oldKeys = keys(songs[0]) + keys(songs[1])
    let skippedKeys = keys(songs[2]) + keys(songs[3])
    let latestKeys = keys(songs[4])
    catalogue.blocked = Set(oldKeys + skippedKeys + latestKeys)
    let old = LivePlaylistSearchRequest(songs: Array(songs.prefix(2)), refresh: 0, retry: 0)
    let oldestTask = Task { await model.run(old) { try await catalogue.search($0, $1) } }
    let saturated = await eventually { catalogue.inFlight == 3 }
    check("three real lookups remain in flight even when the catalogue ignores cancellation", saturated)

    var entered = 0
    func start(_ request: LivePlaylistSearchRequest) -> Task<Void, Never> {
        Task {
            entered += 1
            await model.run(request) { try await catalogue.search($0, $1) }
        }
    }
    let cancelled = start(.init(songs: [songs[2]], refresh: 1, retry: 0))
    _ = await eventually { entered == 1 }
    cancelled.cancel()
    let superseded = start(.init(songs: [songs[3]], refresh: 2, retry: 0))
    _ = await eventually { entered == 2 }
    let latest = LivePlaylistSearchRequest(songs: [songs[4]], refresh: 3, retry: 0)
    let wanted = start(latest)
    _ = await eventually { entered == 3 }

    // Return just one of the three old callbacks. The latest scopes must be
    // able to run sequentially in this one slot without reviving older queues.
    let runningOld = oldKeys.filter { catalogue.waiting[$0] != nil }
    if let one = runningOld.first { catalogue.release(one) }
    let firstStarted = await eventually { latestKeys.contains { catalogue.waiting[$0] != nil } }
    check("first freed slot runs the newest search while two old requests remain stalled", firstStarted)
    if let first = latestKeys.first(where: { catalogue.waiting[$0] != nil }) {
        catalogue.response[first] = .success([performance("latest-hit", songs[4])])
        catalogue.release(first)
    }
    let secondStarted = await eventually { latestKeys.allSatisfy { catalogue.calls[$0] == 1 } }
    check("latest second scope reuses that slot without exceeding the global limit", secondStarted && catalogue.peakInFlight == 3)

    // Release every gate even if an implementation under test used a stale job.
    for key in oldKeys + skippedKeys + latestKeys { catalogue.release(key) }
    await wanted.value
    await oldestTask.value
    await cancelled.value
    await superseded.value
    check("cancelled and superseded waiters never reach the catalogue when slots free up",
          skippedKeys.allSatisfy { catalogue.calls[$0] == nil } && oldKeys.compactMap { catalogue.calls[$0] }.reduce(0, +) == 3)
    check("latest generation alone can publish after all old callbacks drain", model.completed == latest
          && model.options(for: songs[4]).map(\.id) == ["latest-hit"] && !model.hasFailures)
}
