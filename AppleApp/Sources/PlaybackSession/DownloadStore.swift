import Foundation
import Observation
import CryptoKit
import BitChordShared

struct DownloadedTrack: Identifiable, Hashable {
    let path: String
    var title: String
    var artist: String
    var album: String
    var artwork: Data?
    var artworkURL: String? = nil
    var publicArtworkURL: String? = nil
    var id: String { path }
}

/// Durable intent and assets are separate: collections own requests, requests
/// resolve to renditions, and several requests may share one physical file.
@MainActor @Observable
final class DownloadStore {
    static let shared = DownloadStore()
    enum RequestResult: Equatable { case started, blockedByWifiOnly, alreadyExists, ignoredLocalTrack }
    struct Job: Identifiable, Codable {
        enum Status: String, Codable { case queued, running, done, failed }
        let id: String
        var runID: String
        var title: String
        var status: Status
        var message: String?
        var entry: QueueEntry
        var quality: String
        var attempts = 0
        var retryAt: Date? = nil
        var cancelled = false
        var resolved: ResolvedDownload? = nil
        var youtubeFallback: Bool? = nil
        var requiresNetwork: Bool? = nil
    }
    struct Owner: Identifiable, Codable {
        var id: String
        var browseId: String?
        var accountId: String
        var title: String
        var requests: [String]
    }
    struct Asset: Codable {
        var id: String
        var path: String
        var provider: String
        var recordingIdentity: String
        var codec: String
        var kbps: Int
        var lossless: Bool
        var youtubeVideoId: String?
        var bytes: Int64
        var sha256: String
        var entry: QueueEntry
        var managed: Bool
        var sampleRate: Int? = nil
        var bitDepth: Int? = nil
        var quality: String? = nil
        var entryKeys: Set<String>? = nil
        var recordingVerified: Bool? = nil
    }
    private struct Index: Codable {
        var version = 1
        var owners: [String: Owner] = [:]
        var assets: [String: Asset] = [:]
        var bindings: [String: String] = [:]
        var jobs: [Job] = []
        var migrated = false
        var pendingDeletes: Set<String>? = nil
    }
    private var index = Index()
    @ObservationIgnored private var historyOriginsByPath: [String: String]?
    private var restoreTask: Task<Void, Never>?
    private var restoreActions: [@MainActor () -> Void] = []
    private(set) var restoring = false
    private var refreshTask: Task<Void, Never>?
    private var refreshID = UUID()
    @ObservationIgnored private var coverChangesDuringScan: Set<String>?
    private(set) var items: [DownloadedTrack] = []
    private(set) var downloadedEntryKeys: Set<String> = []
    private(set) var ratingIDsByPath: [String: String] = [:]
    var jobs: [Job] = []
    private(set) var activities: [String: DownloadActivity] = [:]
    var onChange: (() -> Void)?
    private var tasks: [String: Task<Void, Never>] = [:]
    private var taskVersions: [String: UUID] = [:]
    @ObservationIgnored private var localImports: Set<UUID> = []
    private var transferring: Set<String> = []
    private var leasePaths: Set<String> = []
    private var timer: Timer?
    private var syncs: [String: UUID] = [:]
    private var writable = true
    private let backend: any DownloadBackend
    private let workersEnabled: Bool
    private var verified: [String: DiskCache.FileStamp] = [:]
    private var artworkBackfills: [String: Task<Void, Never>] = [:]
    var activeCount: Int { jobs.filter { $0.status == .queued || $0.status == .running }.count }
    var collections: [Owner] { index.owners.values.filter { $0.browseId != nil && $0.accountId == accountId }.sorted { $0.title < $1.title } }
    var folder: URL { directory.appendingPathComponent("audio", isDirectory: true) }
    private let directory: URL
    private let legacyDirectoryOverride: URL?
    private var indexURL: URL { directory.appendingPathComponent("index.json") }
    private var accountId: String { AccountStore.shared.activeAccount()?.accountId ?? "guest" }
    private var legacyFolder: URL {
        if let legacyDirectoryOverride { return legacyDirectoryOverride }
        let base = FileManager.default.urls(for: .musicDirectory, in: .userDomainMask).first
            ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("BitChord", isDirectory: true)
    }

    init(directory: URL? = nil, startWorker: Bool = true, legacyDirectory: URL? = nil, backend: (any DownloadBackend)? = nil) {
        self.backend = backend ?? BridgeDownloadBackend()
        self.workersEnabled = startWorker
        self.legacyDirectoryOverride = legacyDirectory
        self.directory = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("BitChord/Downloads", isDirectory: true)
        if startWorker {
            restoring = true; writable = false
            let root = self.directory
            let legacy = self.legacyFolder
            restoreTask = Task { [weak self] in
                let restored = await Task.detached(priority: .utility) { Self.readIndex(directory: root, legacyFolder: legacy) }.value
                guard let self else { return }
                switch restored {
                case .success(let restoredIndex):
                    self.index = restoredIndex
                    self.historyOriginsByPath = nil
                    self.jobs = restoredIndex.jobs.map { job in
                        var job = job
                        if job.status == .running { job.status = .queued }
                        return job
                    }
                    self.refreshDownloadedEntryKeys()
                    self.writable = true
                case .failure:
                    PlaybackDebugLog.shared.record("download index unavailable; downloads kept unchanged")
                }
                self.restoring = false
                let actions = self.restoreActions; self.restoreActions.removeAll()
                actions.forEach { $0() }
                self.refresh()
                self.startTimer()
                self.pump()
            }
            return
        }
        switch Self.readIndex(directory: self.directory, legacyFolder: legacyFolder, migrate: legacyDirectory != nil) {
        case .success(let restoredIndex):
            index = restoredIndex
            jobs = index.jobs.map { job in
                var job = job
                if job.status == .running { job.status = .queued }
                return job
            }
        case .failure:
            // A corrupt/newer index must not authorize deletion or overwrite.
            writable = false
            PlaybackDebugLog.shared.record("download index unavailable; downloads kept unchanged")
        }
        refreshDownloadedEntryKeys()
    }

    func waitUntilReady() async { await restoreTask?.value }
    private func startTimer() {
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            Task { @MainActor in self.pump(); self.prune() }
        }
    }
    private func afterRestore(_ action: @escaping @MainActor () -> Void) -> Bool {
        guard restoring else { return false }
        restoreActions.append(action)
        return true
    }

    nonisolated private static let legacyExtensions = ["m4a", "mp3", "flac", "mp4", "aac", "opus", "ogg", "wav"]
    nonisolated private static let managedExtensions = legacyExtensions + ["webm", "m4v", "aiff"]
    nonisolated private static func isLegacyAudio(_ file: URL, in folder: URL) -> Bool {
        file.deletingLastPathComponent().path == folder.path && legacyExtensions.contains(file.pathExtension.lowercased())
            && DiskCache.isDirectory(folder) && DiskCache.isRegularFile(file)
    }
    nonisolated private static func readIndex(directory: URL, legacyFolder: URL, migrate: Bool = true) -> Result<Index, Error> {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            guard DiskCache.isDirectory(directory) else { throw CocoaError(.fileReadCorruptFile) }
            let audio = directory.appendingPathComponent("audio", isDirectory: true)
            try FileManager.default.createDirectory(at: audio, withIntermediateDirectories: true)
            guard DiskCache.isDirectory(audio) else { throw CocoaError(.fileReadCorruptFile) }
            DiskCache.allowLockedPlayback(directory)
            DiskCache.allowLockedPlayback(audio)
            let url = directory.appendingPathComponent("index.json")
            var index = Index()
            if FileManager.default.fileExists(atPath: url.path) {
                guard DiskCache.isRegularFile(url) else { throw CocoaError(.fileReadCorruptFile) }
                index = try JSONDecoder().decode(Index.self, from: Data(contentsOf: url))
            }
            guard index.version == 1, Set(index.jobs.map(\.id)).count == index.jobs.count,
                  Set(index.jobs.map(\.runID)).count == index.jobs.count,
                  index.jobs.allSatisfy({ $0.attempts >= 0 }) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            var changed = false
            // Paths in a restored index are hints only. Never read, chmod or
            // delete a former container's file, a link, or an unrelated path.
            for (id, asset) in index.assets {
                guard id == asset.id, asset.path.hasPrefix("/"), !asset.path.utf8.contains(0) else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                let saved = URL(fileURLWithPath: asset.path, isDirectory: false)
                if !asset.managed {
                    guard asset.provider == "legacy", id == "legacy:" + digest(asset.path),
                          isLegacyAudio(saved, in: legacyFolder) else { index.assets[id] = nil; continue }
                    continue
                }
                guard saved.deletingPathExtension().lastPathComponent == id,
                      managedExtensions.contains(saved.pathExtension.lowercased()) else { throw CocoaError(.fileReadCorruptFile) }
                let current = audio.appendingPathComponent(saved.lastPathComponent, isDirectory: false)
                guard DiskCache.isRegularFile(current) else { index.assets[id] = nil; continue }
                if asset.path != current.path {
                    guard hashFile(current.path) == asset.sha256 else { index.assets[id] = nil; continue }
                    var moved = asset; moved.path = current.path; index.assets[id] = moved; changed = true
                }
                DiskCache.allowLockedPlayback(current)
            }
            if migrate && !index.migrated {
                let files = (try? FileManager.default.contentsOfDirectory(at: legacyFolder, includingPropertiesForKeys: nil)) ?? []
                for file in files where isLegacyAudio(file, in: legacyFolder) {
                    guard let hash = hashFile(file.path) else { continue }
                    let metadata = readTrackMetadata(path: file.path)
                    let id = "legacy:" + digest(file.path)
                    let entry = QueueEntry(id: id, title: metadata?.title.downloadNonEmpty ?? file.deletingPathExtension().lastPathComponent,
                        artist: metadata?.artist.downloadNonEmpty ?? "Unknown artist", source: file.path,
                        albumName: metadata?.album, artworkData: nil, isLocal: true)
                    let bytes = ((try? FileManager.default.attributesOfItem(atPath: file.path)[.size]) as? NSNumber)?.int64Value ?? 0
                    index.assets[id] = Asset(id: id, path: file.path, provider: "legacy", recordingIdentity: id,
                        codec: file.pathExtension, kbps: 0, lossless: false, youtubeVideoId: nil, bytes: bytes,
                        sha256: hash, entry: entry, managed: false)
                    index.bindings[id] = id
                    index.owners[id] = Owner(id: id, browseId: nil, accountId: "", title: entry.title, requests: [id])
                }
                index.migrated = true
                changed = true
            }
            if changed {
                try JSONEncoder().encode(index).write(to: url, options: .atomic)
            }
            reclaimStaging(in: audio, index: index)
            return .success(index)
        } catch { return .failure(error) }
    }

    nonisolated private static func reclaimStaging(in audio: URL, index: Index) {
        let names = Set(index.assets.values.filter(\.managed).map {
            URL(fileURLWithPath: $0.path, isDirectory: false).lastPathComponent
        })
        DiskCache.reclaimStaging(in: audio, audioExtensions: managedExtensions, preserving: names)
    }

    nonisolated static func digest(_ text: String) -> String { SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined() }
    nonisolated static func hashFile(_ path: String) -> String? {
        guard let file = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? file.close() }
        var hash = SHA256()
        do {
            while true {
                let data = try file.read(upToCount: 65536) ?? Data()
                if data.isEmpty { break }; hash.update(data: data)
            }
            return hash.finalize().map { String(format: "%02x", $0) }.joined()
        } catch { return nil }
    }
    private func persist() {
        historyOriginsByPath = nil
        guard writable else { return }
        index.jobs = jobs
        refreshActivities()
        do { try JSONEncoder().encode(index).write(to: indexURL, options: .atomic) }
        catch { writable = false; PlaybackDebugLog.shared.record("download index save failed: \(error)") }
    }
    private func canonicalPath(_ path: String) -> String {
        guard path.hasPrefix("/") else { return path }
        return URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }
    private func requestId(_ entry: QueueEntry, quality: String) -> String { Self.digest(entry.source + "|" + entry.id + "|" + quality) }
    func isDownloaded(_ entry: QueueEntry) -> Bool {
        downloadedEntryKeys.contains(entryKey(entry))
    }
    private func entryKey(_ entry: QueueEntry) -> String { canonicalPath(entry.source) + "|" + entry.id }
    func activity(for entry: QueueEntry) -> DownloadActivity? { activities[entryKey(entry)] }
    func activity(for job: Job) -> DownloadActivity? { activity(for: job.entry) }
    private func refreshActivities() {
        let retained = Set(jobs.map { entryKey($0.entry) })
        for key in Array(activities.keys) where !retained.contains(key) { activities[key] = nil }
        for job in jobs {
            let key = entryKey(job.entry)
            let activity = activities[key] ?? DownloadActivity()
            if activities[key] == nil { activities[key] = activity }
            activity.detail = job.message
            switch job.status {
            case .queued:
                activity.phase = !NetworkQuality.shared.connected ? .waitingForNetwork
                    : (NetworkQuality.shared.metered && PlatformSettings.shared.getBoolean(key: "wifi_only_downloads", default: true) ? .waitingForWiFi : .queued)
            case .running:
                if !NetworkQuality.shared.connected { activity.phase = .waitingForNetwork }
                else if activity.phase != .transferring && activity.phase != .verifying { activity.phase = .resolving }
            case .done: activity.phase = .saved
            case .failed: activity.phase = job.cancelled ? .cancelled : .failed
            }
        }
    }
    /// A presence snapshot for rows; menus still validate the rendition with asset(for:).
    /// Keep request aliases on the asset because several songs can share one recording.
    private func refreshDownloadedEntryKeys() {
        for job in jobs {
            if let assetId = index.bindings[job.id], var asset = index.assets[assetId] {
                var keys = asset.entryKeys ?? []
                keys.insert(entryKey(job.entry))
                asset.entryKeys = keys
                index.assets[assetId] = asset
            }
        }
        var keys: Set<String> = []
        var ratingIDs: [String: String] = [:]
        var ambiguousPaths: Set<String> = []
        for asset in index.assets.values where DiskCache.isRegularFile(URL(fileURLWithPath: asset.path, isDirectory: false)) {
            keys.insert(entryKey(asset.entry))
            keys.formUnion(asset.entryKeys ?? [])
            let id = asset.entry.unambiguousRatingID(aliases: asset.entryKeys ?? [])
            if asset.managed, let id, ratingIDs[asset.path].map({ $0 == id }) ?? true {
                ratingIDs[asset.path] = id
            } else {
                ambiguousPaths.insert(asset.path)
            }
        }
        for path in ambiguousPaths { ratingIDs.removeValue(forKey: path) }
        if ratingIDs != ratingIDsByPath { ratingIDsByPath = ratingIDs }
        if keys != downloadedEntryKeys { downloadedEntryKeys = keys }
    }
    private func valid(_ asset: Asset) -> Bool {
        guard let stamp = DiskCache.FileStamp(asset.path), stamp.bytes == asset.bytes else { return false }
        if verified[asset.id] == stamp { return true }
        guard Self.hashFile(asset.path) == asset.sha256 else { return false }
        verified[asset.id] = stamp; return true
    }
    func refresh() {
        guard !restoring else { return }
        refreshDownloadedEntryKeys()
        let assets = Array(index.assets.values)
        // Repair older downloads from local image bytes first. Failed requests
        // never block audio publication, and subsequent playback can retry online.
        for asset in assets where asset.managed && artworkBackfills[asset.id] == nil && !FileManager.default.fileExists(atPath: OfflineArtworkStore.coverURL(audioPath: asset.path).path) {
            artworkBackfills[asset.id] = Task(priority: .utility) { [weak self] in
                await OfflineArtwork.preserve(asset.entry, audioPath: asset.path, allowNetwork: false)
                self?.artworkBackfills[asset.id] = nil
                if FileManager.default.fileExists(atPath: OfflineArtworkStore.coverURL(audioPath: asset.path).path) { self?.refresh() }
            }
        }
        let id = UUID(); refreshID = id
        coverChangesDuringScan = []
        refreshTask?.cancel()
        let work = Task.detached(priority: .utility) {
            assets.filter { DiskCache.isRegularFile(URL(fileURLWithPath: $0.path, isDirectory: false)) }.map { asset in
                return DownloadedTrack(path: asset.path, title: asset.entry.title, artist: asset.entry.artist,
                    album: asset.entry.albumName ?? "", artwork: nil, artworkURL: LocalArtwork.reference(path: asset.path),
                    publicArtworkURL: asset.entry.presenceArtworkURL)
            }.sorted { $0.title < $1.title }
        }
        refreshTask = Task {
            var scanned = await work.value
            guard refreshID == id, !Task.isCancelled else { return }
            if let changed = coverChangesDuringScan, !changed.isEmpty {
                for i in scanned.indices where changed.contains(scanned[i].path) {
                    scanned[i].artworkURL = LocalArtwork.reference(path: scanned[i].path)
                }
            }
            coverChangesDuringScan = nil
            items = scanned; onChange?()
        }
    }
    func updateArtworkReference(path: String) {
        coverChangesDuringScan?.insert(path)
        guard let i = items.firstIndex(where: { $0.path == path }) else { return }
        items[i].artworkURL = LocalArtwork.reference(path: path)
    }

    func waitForRefresh() async { await refreshTask?.value }
    func asset(for entry: QueueEntry, quality: String? = nil, onlyOriginal: Bool = false) -> Asset? {
        guard !index.assets.isEmpty else { return nil }
        // The three request IDs belong to the selection. Compute them once,
        // and only resolve filesystem aliases when playing a local path.
        let boundIDs = Set(["STANDARD", "HIGH", "LOSSLESS"].compactMap {
            index.bindings[requestId(entry, quality: $0)]
        })
        let localPath = entry.source.hasPrefix("/") ? canonicalPath(entry.source) : nil
        let candidates = index.assets.values.filter { asset in
            (!onlyOriginal || asset.youtubeVideoId == entry.videoId) && (
                (asset.entry.source == entry.source && asset.entry.id == entry.id) || boundIDs.contains(asset.id) ||
                asset.path == entry.source || (localPath != nil && canonicalPath(asset.path) == localPath)
            )
        }
        return candidates.sorted { ($0.lossless ? Int.max : $0.kbps) > ($1.lossless ? Int.max : $1.kbps) }.first {
            (quality != "LOSSLESS" || $0.lossless) && (quality != "HIGH" || $0.lossless || $0.kbps >= 128) && valid($0)
        }
    }
    func provenance(for path: String) -> String? { index.assets.values.first { canonicalPath($0.path) == canonicalPath(path) }?.youtubeVideoId }
    /// Older downloads retain their files, but automatic substitutions must
    /// establish audio identity before being reused for a YouTube selection.
    func playbackAsset(for entry: QueueEntry, onlyOriginal: Bool = false) async -> Asset? {
        guard var asset = asset(for: entry, onlyOriginal: onlyOriginal) else { return nil }
        if entry.source.hasPrefix("yt:"), asset.youtubeVideoId != entry.videoId, asset.recordingVerified != true {
            do { try await backend.verify(path: asset.path, entry: entry, provider: asset.provider) }
            catch { return nil }
            guard !Task.isCancelled, index.assets[asset.id]?.sha256 == asset.sha256 else { return nil }
            asset.recordingVerified = true; index.assets[asset.id] = asset; persist()
        }
        return asset
    }
    /// History belongs to the selected YouTube song, even when its saved audio
    /// came from a lossless substitute. Region analysis still uses `provenance`.
    func selectedYouTubeVideoId(for path: String) -> String? {
        if historyOriginsByPath == nil {
            var origins: [String: String] = [:]
            for asset in index.assets.values {
                let id = asset.entry.source.hasPrefix("yt:") ? asset.entry.videoId : asset.youtubeVideoId
                if let id { origins[asset.path] = id }
            }
            historyOriginsByPath = origins
        }
        return historyOriginsByPath?[path] ?? historyOriginsByPath?[canonicalPath(path)]
    }
    func retainPlayback(paths: Set<String>) { leasePaths = Set(paths.map(canonicalPath)); prune() }
    func progress(_ owner: Owner) -> String {
        let done = owner.requests.filter { id in index.bindings[id].flatMap { index.assets[$0] }.map(valid) ?? false }.count
        let failed = jobs.filter { owner.requests.contains($0.id) && $0.status == .failed }.count
        return "\(done) of \(owner.requests.count) saved" + (failed > 0 ? " · \(failed) failed" : "")
    }
    @discardableResult func download(_ entry: QueueEntry) -> RequestResult {
        if afterRestore({ _ = self.download(entry) }) { return .started }
        guard writable else { return .ignoredLocalTrack }
        guard !entry.isLocal else { return .ignoredLocalTrack }
        let quality = PlatformSettings.shared.getString(key: "download_quality", default: "LOSSLESS")
        let id = requestId(entry, quality: quality)
        index.owners["single:" + id] = Owner(id: "single:" + id, browseId: nil, accountId: "", title: entry.title, requests: [id])
        let result = enqueue(entry, quality: quality)
        persist(); pump(); return result
    }
    private func enqueue(_ entry: QueueEntry, quality: String) -> RequestResult {
        let id = requestId(entry, quality: quality)
        if var existing = asset(for: entry, quality: quality) {
            index.bindings[id] = existing.id
            var keys = existing.entryKeys ?? []
            keys.insert(entryKey(entry))
            existing.entryKeys = keys; index.assets[existing.id] = existing
            refreshDownloadedEntryKeys()
            return .alreadyExists
        }
        if jobs.contains(where: { $0.id == id && ($0.status == .queued || $0.status == .running) }) { return .alreadyExists }
        jobs.removeAll { $0.id == id }
        jobs.append(Job(id: id, runID: UUID().uuidString, title: entry.title, status: .queued, entry: entry, quality: quality))
        return .started
    }
    func hasCollection(_ browseId: String) -> Bool { index.owners[collectionId(browseId)] != nil }

    /// The saved entries of a downloaded collection, in the order the download
    /// recorded them. The offline stand-in for a page whose network copy has
    /// not arrived (upstream's `downloadedCopyOf`).
    func savedEntries(for browseId: String) -> [QueueEntry] {
        guard let owner = index.owners[collectionId(browseId)] else { return [] }
        return owner.requests.compactMap { request in
            index.bindings[request].flatMap { index.assets[$0]?.entry }
        }
    }

    /// The title the download recorded, for the offline page's header.
    func savedTitle(for browseId: String) -> String? {
        index.owners[collectionId(browseId)]?.title
    }
    private func collectionId(_ browseId: String) -> String { Self.digest(accountId + "|" + browseId) }
    func syncIfOwned(browseId: String) async {
        await waitUntilReady()
        if hasCollection(browseId) { _ = await downloadCollection(browseId: browseId) }
    }
    @discardableResult func downloadCollection(browseId: String) async -> RequestResult {
        let generation = PageSession.generation()
        await waitUntilReady()
        guard generation == PageSession.generation(), !Task.isCancelled else { return .ignoredLocalTrack }
        let ownerId = collectionId(browseId), scope = accountId
        guard writable, syncs[ownerId] == nil else { return .alreadyExists }
        let sync = UUID()
        syncs[ownerId] = sync
        defer { if syncs[ownerId] == sync { syncs[ownerId] = nil } }
        do {
            var page = try await InnertubeDetail.shared.browse(browseId: browseId, force: true)
            var seen: Set<String> = []
            while let token = page.continuation, !token.isEmpty {
                guard syncs[ownerId] == sync, generation == PageSession.generation(), !Task.isCancelled else { return .ignoredLocalTrack }
                guard seen.insert(token).inserted else { throw CocoaError(.fileReadCorruptFile) }
                let extra = try await InnertubeDetail.shared.more(token: token)
                page.songs += extra.songs; page.continuation = extra.continuation
            }
            guard writable, syncs[ownerId] == sync, !Task.isCancelled,
                  accountId == scope, generation == PageSession.generation() else { return .ignoredLocalTrack }
            let quality = PlatformSettings.shared.getString(key: "download_quality", default: "LOSSLESS")
            var requests: [String] = []
            for song in page.songs {
                let entry = song.asEntry(fallbackArt: page.thumbnailUrl), id = requestId(entry, quality: quality)
                requests.append(id); _ = enqueue(entry, quality: quality)
            }
            index.owners[ownerId] = Owner(id: ownerId, browseId: browseId, accountId: scope, title: page.title, requests: requests)
            persist(); prune(); pump()
            return .started
        } catch { PlaybackDebugLog.shared.record("collection refresh failed; previous membership retained: \(error)"); return .ignoredLocalTrack }
    }
    func removeOwner(_ id: String) {
        if afterRestore({ self.removeOwner(id) }) { return }
        syncs[id] = nil
        index.owners.removeValue(forKey: id)
        persist(); prune()
    }
    func retryOwner(_ owner: Owner) { for id in owner.requests { _ = retry(id) } }
    @discardableResult func retry(_ id: String) -> RequestResult {
        guard let i = jobs.firstIndex(where: { $0.id == id && $0.status == .failed }) else { return .alreadyExists }
        jobs[i].status = .queued; jobs[i].attempts = 0; jobs[i].retryAt = nil; jobs[i].cancelled = false
        jobs[i].message = nil
        persist(); pump(); return .started
    }
    func cancel(_ id: String, restartWorker: Bool = true) {
        guard let i = jobs.firstIndex(where: { $0.id == id && ($0.status == .running || $0.status == .queued) }) else { return }
        cancelJob(at: i)
        persist(); if restartWorker { pump() }
    }
    private func cancelJob(at i: Int) {
        let id = jobs[i].id
        if jobs[i].status == .running || jobs[i].resolved != nil { backend.cancel(id: jobs[i].runID) }
        tasks[id]?.cancel(); tasks.removeValue(forKey: id)
        taskVersions[id] = nil
        jobs[i].runID = UUID().uuidString; jobs[i].status = .failed; jobs[i].cancelled = true; jobs[i].message = "Cancelled"
        jobs[i].resolved = nil
    }
    func cancelAll() {
        if afterRestore({ self.cancelAll() }) { return }
        syncs.removeAll()
        var changed = false
        for i in jobs.indices where jobs[i].status == .queued || jobs[i].status == .running {
            cancelJob(at: i)
            changed = true
        }
        if changed { persist() }
    }
    func clearFinishedJobs() {
        if afterRestore({ self.clearFinishedJobs() }) { return }
        for job in jobs where job.status == .failed && job.resolved != nil { backend.finish(id: job.runID) }
        jobs.removeAll { $0.status == .done || $0.status == .failed }
        persist()
    }
    func delete(_ path: String) { delete([path]) }
    // Playback may follow aliases. Deletion must select the named directory
    // entry, never the target of a symlink that replaced it after indexing.
    private func deletionPath(_ path: String) -> String? {
        guard path.hasPrefix("/"), !path.utf8.contains(0) else { return nil }
        let file = URL(fileURLWithPath: path, isDirectory: false)
        return file.deletingLastPathComponent().standardizedFileURL
            .appendingPathComponent(file.lastPathComponent, isDirectory: false).path
    }
    func delete(_ paths: Set<String>) {
        guard !paths.isEmpty, !afterRestore({ self.delete(paths) }), writable else { return }
        let selected = Set(paths.compactMap(deletionPath))
        let ids = Set(index.assets.values.compactMap { asset in
            paths.contains(asset.path) || deletionPath(asset.path).map(selected.contains) == true ? asset.id : nil
        })
        guard !ids.isEmpty else { return }
        let requests = Set(index.bindings.filter { ids.contains($0.value) }.map(\.key))
        for key in Array(index.owners.keys) {
            guard let owner = index.owners[key], !requests.isDisjoint(with: owner.requests) else { continue }
            syncs[key] = nil
            index.owners[key]?.requests.removeAll { requests.contains($0) }
        }
        // Explicit deletion may remove a legacy/exported item, but not a file in use.
        index.pendingDeletes = (index.pendingDeletes ?? []).union(ids)
        persist(); prune()
    }
    func clearDownloads() {
        if afterRestore({ self.clearDownloads() }) { return }
        guard writable else { return }
        cancelAll(); index.owners = [:]; persist(); prune()
        if writable, DiskCache.isDirectory(directory) { Self.reclaimStaging(in: folder, index: index) }
    }
    private func prune() {
        guard writable else { return }
        let requests = Set(index.owners.values.flatMap(\.requests))
        let previousJobs = jobs.count, previousBindings = index.bindings.count
        for i in jobs.indices where !requests.contains(jobs[i].id) && jobs[i].status != .done {
            cancelJob(at: i)
        }
        jobs.removeAll { !requests.contains($0.id) }
        index.bindings = index.bindings.filter { requests.contains($0.key) }
        let assets = Set(index.bindings.values)
        var removedAsset = false
        for asset in Array(index.assets.values) where !assets.contains(asset.id) && !leasePaths.contains(canonicalPath(asset.path)) && !sourceHasPlaybackReaders(source: asset.path) {
            let file = URL(fileURLWithPath: asset.path, isDirectory: false)
            let privateFile = asset.managed && file.deletingLastPathComponent().path == folder.path
                && DiskCache.isDirectory(directory) && DiskCache.isDirectory(folder)
            let explicitLegacyDelete = !asset.managed && index.pendingDeletes?.contains(asset.id) == true
                && Self.isLegacyAudio(file, in: legacyFolder) && valid(asset)
            if privateFile || explicitLegacyDelete {
                do {
                    if DiskCache.isRegularFile(file) { try FileManager.default.removeItem(at: file) }
                    if privateFile {
                        artworkBackfills.removeValue(forKey: asset.id)?.cancel()
                        OfflineArtworkStore.remove(audioPath: asset.path)
                        DiskCache.removeFile(file.deletingPathExtension().appendingPathExtension("lrc"))
                    }
                } catch { PlaybackDebugLog.shared.record("private download deletion deferred: \(error)"); continue }
            }
            index.assets.removeValue(forKey: asset.id)
            verified[asset.id] = nil
            removedAsset = true
            index.pendingDeletes?.remove(asset.id)
        }
        if removedAsset { refresh() }
        if removedAsset || jobs.count != previousJobs || index.bindings.count != previousBindings { persist() }
    }
    func networkPolicyChanged() { pump() }
    static var networkAllowed: Bool {
        NetworkQuality.shared.connected && !(NetworkQuality.shared.metered
            && PlatformSettings.shared.getBoolean(key: "wifi_only_downloads", default: true))
    }
    private func pump() {
        guard writable, workersEnabled else { return }
        guard jobs.contains(where: { $0.status == .queued || $0.status == .running }) else { return }
        let networkAllowed = Self.networkAllowed
        if NetworkQuality.shared.connected && !networkAllowed {
            var changed = false
            for i in jobs.indices where jobs[i].status == .running {
                // An already completed transfer can be verified and tagged
                // entirely offline. Don't restart it on each metered timer tick.
                if let version = taskVersions[jobs[i].id], localImports.contains(version) { continue }
                backend.pause(id: jobs[i].runID)
                tasks.removeValue(forKey: jobs[i].id)?.cancel()
                taskVersions[jobs[i].id] = nil
                // Keep the transfer identity so URLSession resume data can be adopted.
                jobs[i].status = .queued; jobs[i].attempts = max(0, jobs[i].attempts - 1)
                changed = true
            }
            if changed { persist() }
        }
        refreshActivities()
        for id in jobs.filter({ $0.status == .queued && !$0.cancelled && ($0.retryAt ?? .distantPast) <= Date() }).map(\.id) {
            guard tasks.count < 2, let i = jobs.firstIndex(where: { $0.id == id }) else { break }
            guard networkAllowed || (jobs[i].resolved != nil && jobs[i].requiresNetwork != true
                && backend.hasCompletedTransfer(id: jobs[i].runID)) else { continue }
            jobs[i].status = .running; jobs[i].attempts = min(jobs[i].attempts, 2) + 1
            jobs[i].requiresNetwork = nil
            let job = jobs[i]; persist()
            guard writable else { return }
            let version = UUID(); taskVersions[id] = version
            if !networkAllowed { localImports.insert(version) }
            tasks[id] = Task { [weak self] in
                guard let self else { return }
                do { try await self.transfer(job, version: version) }
                catch {
                    if let i = self.jobs.firstIndex(where: { $0.id == id && $0.runID == job.runID && $0.status == .running }), !Task.isCancelled {
                        let failure = error as NSError
                        if Self.networkAllowed, job.entry.source.hasPrefix("yt:"), self.jobs[i].resolved?.provider.hasPrefix("source:") == true,
                           (failure.domain == "Download" || (failure.domain == NSURLErrorDomain && failure.code == URLError.cannotDecodeContentData.rawValue)) {
                            self.jobs[i].youtubeFallback = true
                        }
                        self.jobs[i].message = PlaybackDebugLog.sanitize(error.localizedDescription)
                        if !Self.networkAllowed {
                            self.jobs[i].requiresNetwork = true
                            self.jobs[i].status = .queued
                            self.jobs[i].attempts = max(0, self.jobs[i].attempts - 1)
                            self.jobs[i].retryAt = nil
                        } else {
                            self.jobs[i].status = self.jobs[i].attempts < 3 ? .queued : .failed
                            self.jobs[i].retryAt = Date().addingTimeInterval(pow(2, Double(self.jobs[i].attempts)) * 2)
                        }
                        PlaybackDebugLog.shared.record("download failed: \(error)", about: id)
                    }
                }
                self.localImports.remove(version)
                if self.taskVersions[id] == version { self.tasks.removeValue(forKey: id); self.taskVersions[id] = nil }
                self.persist(); self.refresh(); self.pump()
            }
        }
    }
    private func transfer(_ job: Job, version: UUID) async throws {
        let progress: DownloadProgressHandler = { [weak self] received, total in
            Task { @MainActor [weak self] in
                guard let self, self.taskVersions[job.id] == version,
                      self.jobs.contains(where: { $0.id == job.id && $0.runID == job.runID && $0.status == .running }) else { return }
                self.activity(for: job.entry)?.update(received: received, total: total)
            }
        }
        let restored = job.resolved != nil ? try await backend.restoreTransfer(id: job.runID, progress: progress) : nil
        try Task.checkCancellation()
        var hit: ResolvedDownload
        if restored != nil, let resolved = job.resolved {
            hit = resolved
        } else {
            guard Self.networkAllowed else { throw URLError(.notConnectedToInternet) }
            let payload = try await backend.resolve(job.entry, quality: job.quality, youtubeFallback: job.youtubeFallback == true)
            try Task.checkCancellation()
            hit = try JSONDecoder().decode(ResolvedDownload.self, from: Data(payload.utf8))
            if hit.provider.hasPrefix("custom:") { hit.provider = "custom:" + Self.digest(hit.provider) }
        }
        var cached: StreamFileCache.CompletedDownload?
        if restored == nil, hit.provider == "youtube" {
            cached = await StreamFileCache.shared.completedDownload(videoId: hit.recordingIdentity ?? job.entry.id, requireLossless: hit.lossless == true,
                minimumKbps: max(hit.kbps ?? 0, job.quality == "HIGH" ? 128 : 0), maximumKbps: job.quality == "STANDARD" ? 128 : Int.max)
        }
        if let cached {
            hit.codec = cached.codec; hit.kbps = cached.kbps
            hit.lossless = ["FLAC", "ALAC", "PCM", "WAV", "AIFF"].contains(cached.codec.uppercased())
        }
        let identity = hit.recordingIdentity ?? job.id
        let codec = hit.codec ?? hit.mimeType ?? "unknown"
        let assetId = Self.digest(hit.provider + "|" + identity + "|" + codec + "|\(hit.kbps ?? 0)|\(hit.sampleRate ?? 0)|\(hit.bitDepth ?? 0)|\(hit.lossless ?? false)")
        while transferring.contains(assetId) { try await Task.sleep(for: .milliseconds(100)) }
        try Task.checkCancellation()
        if var existing = index.assets[assetId], valid(existing) {
            if existing.recordingVerified != true {
                try await backend.verify(path: existing.path, entry: job.entry, provider: hit.provider)
                try Task.checkCancellation()
                guard var current = index.assets[assetId], current.sha256 == existing.sha256,
                      current.path == existing.path, valid(current) else { throw CocoaError(.fileReadNoSuchFile) }
                current.recordingVerified = true; index.assets[assetId] = current
                existing = current
            }
            finishJob(job, asset: existing); persist(); backend.finish(id: job.runID); return
        }
        transferring.insert(assetId); defer { transferring.remove(assetId) }
        if let i = jobs.firstIndex(where: { $0.id == job.id && $0.runID == job.runID }) {
            var metadata = hit; metadata.url = ""; metadata.headers = nil
            jobs[i].resolved = metadata; persist()
            guard writable else { throw CocoaError(.fileWriteUnknown) }
        }
        var stagingLease: FileHandle?
        defer { try? stagingLease?.close() }
        let path: String
        if let restored { path = restored }
        else if let cached {
            guard DiskCache.isDirectory(directory) else { throw CocoaError(.fileWriteUnknown) }
            stagingLease = try DiskCache.stagingLease(in: folder)
            let temporary = folder.appendingPathComponent(".incoming-" + UUID().uuidString)
                .appendingPathExtension(URL(fileURLWithPath: cached.path).pathExtension)
            try await StreamFileCache.shared.copyCompletedDownload(cached, to: temporary)
            path = temporary.path
        } else {
            guard Self.networkAllowed else { throw URLError(.notConnectedToInternet) }
            path = try await backend.transfer(id: job.runID, url: hit.url, headers: hit.headers ?? [:], progress: progress)
        }
        var retainDownloadedFile = false
        defer {
            if path != index.assets[assetId]?.path && !retainDownloadedFile && !(Task.isCancelled && backend.hasCompletedTransfer(id: job.runID)) { Self.discardTemporary(path) }
        }
        try Task.checkCancellation()
        guard jobs.contains(where: { $0.id == job.id && $0.runID == job.runID && $0.status == .running }) else { return }
        activity(for: job.entry)?.phase = .verifying
        do { try await backend.verify(path: path, entry: job.entry, provider: hit.provider) }
        catch {
            if !Self.networkAllowed { retainDownloadedFile = backend.hasCompletedTransfer(id: job.runID) }
            throw error
        }
        try Task.checkCancellation()
        let artwork = await backend.artwork(for: job.entry)
        try Task.checkCancellation()
        // Once the transport's file moves into staging there is no background
        // transfer to restore. A Wi-Fi change must not cancel local tagging.
        localImports.insert(version)
        guard writable, taskVersions[job.id] == version, DiskCache.isDirectory(directory),
              DiskCache.isDirectory(folder), DiskCache.isRegularFile(URL(fileURLWithPath: path, isDirectory: false))
        else { throw CocoaError(.fileWriteUnknown) }
        let ext = AudioDownloadContainer.fileExtension(at: path) ?? URL(fileURLWithPath: path).pathExtension.downloadNonEmpty ?? "m4a"
        guard Self.managedExtensions.contains(ext.lowercased()) else { throw URLError(.cannotDecodeContentData) }
        let destination = folder.appendingPathComponent(assetId).appendingPathExtension(ext)
        let staged = folder.appendingPathComponent(".incoming-" + UUID().uuidString).appendingPathExtension(ext)
        if stagingLease == nil { stagingLease = try DiskCache.stagingLease(in: folder) }
        try FileManager.default.moveItem(atPath: path, toPath: staged.path)
        defer { DiskCache.removeFile(staged) }
        DiskCache.allowLockedPlayback(staged)
        let hash = await Task.detached(priority: .utility) {
            _ = writeTrackTags(path: staged.path, title: job.entry.title, artist: job.entry.artist, album: job.entry.albumName ?? "", artwork: artwork.flatMap(OfflineArtworkStore.normalized) ?? Data())
            return Self.hashFile(staged.path)
        }.value
        try Task.checkCancellation()
        guard writable, taskVersions[job.id] == version,
              let hash, let bytes = (try FileManager.default.attributesOfItem(atPath: staged.path)[.size]) as? NSNumber,
              bytes.int64Value > 0 else { throw DownloadError("Incomplete asset") }
        try DiskCache.publishFile(staged, to: destination)
        try? stagingLease?.close()
        stagingLease = nil
        verified[assetId] = nil
        var savedEntry = job.entry; savedEntry.artworkData = nil
        let asset = Asset(id: assetId, path: destination.path, provider: hit.provider, recordingIdentity: identity, codec: codec,
                          kbps: hit.kbps ?? 0, lossless: hit.lossless ?? false, youtubeVideoId: hit.youtubeVideoId,
                          bytes: bytes.int64Value, sha256: hash, entry: savedEntry, managed: true, sampleRate: hit.sampleRate, bitDepth: hit.bitDepth, quality: job.quality, recordingVerified: true)
        index.assets[assetId] = asset; finishJob(job, asset: asset); persist()
        backend.finish(id: job.runID)
        if let artwork {
            let url = job.entry.publicArtworkURL ?? job.entry.thumbnailUrl ?? "embedded:\(job.entry.source)|\(job.entry.id)"
            let headers = LocalArtwork.isReference(url) ? [:] : WebDavBridge.shared.playbackHeaders(fileUrl: url)
            await OfflineArtworkStore.shared.retain(data: artwork, url: url, headers: headers, audioPath: destination.path)
            guard !Task.isCancelled, index.assets[assetId]?.sha256 == hash else { return }
        }
        if Self.networkAllowed {
            LyricsTagBridge.shared.embedSidecar(audioPath: destination.path, videoId: hit.youtubeVideoId ?? job.entry.id,
                title: job.entry.title, artist: job.entry.artist, durationMs: job.entry.durationMilliseconds ?? 0, album: job.entry.albumName,
                callback: EmbedSidecarAdapter { _, _ in })
        }
        if PlatformSettings.shared.getBoolean(key: "export_downloads", default: false) {
            try FileManager.default.createDirectory(at: legacyFolder, withIntermediateDirectories: true)
            let name = job.entry.title.replacingOccurrences(of: "/", with: "-")
            let exported = legacyFolder.appendingPathComponent("\(name)-\(assetId.prefix(12))").appendingPathExtension(ext)
            if !FileManager.default.fileExists(atPath: exported.path) { try FileManager.default.copyItem(at: destination, to: exported) }
        }
        PlaybackDebugLog.shared.record("download saved provider=\(hit.provider) codec=\(codec) bytes=\(bytes)", about: job.id)
    }
    private func finishJob(_ job: Job, asset: Asset) {
        guard let i = jobs.firstIndex(where: { $0.id == job.id && $0.runID == job.runID }) else { return }
        index.bindings[job.id] = asset.id; jobs[i].status = .done; jobs[i].message = nil
        refreshDownloadedEntryKeys()
    }
    nonisolated static func discardTemporary(_ path: String) {
        for suffix in ["", ".len", ".grow", ".complete", ".failed", ".playback-cancelled"] {
            DiskCache.removeFile(URL(fileURLWithPath: path + suffix, isDirectory: false))
        }
    }
    struct ResolvedDownload: Codable {
        var url: String; var provider: String; var recordingIdentity: String?; var codec: String?; var mimeType: String?
        var kbps: Int?; var sampleRate: Int?; var bitDepth: Int?; var lossless: Bool?; var youtubeVideoId: String?; var headers: [String: String]?
    }
    private struct DownloadError: LocalizedError { let message: String; init(_ message: String) { self.message = message }; var errorDescription: String? { message } }
}
private extension String { var downloadNonEmpty: String? { isEmpty ? nil : self } }
private final class EmbedSidecarAdapter: LyricsTagBridgeEmbedCallback {
    let handler: (String?, String?) -> Void
    init(_ handler: @escaping (String?, String?) -> Void) { self.handler = handler }
    func onResult(plain: String?, enhanced: String?) { handler(plain, enhanced) }
}
