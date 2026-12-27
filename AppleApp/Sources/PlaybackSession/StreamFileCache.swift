import CryptoKit
import Foundation
import BitChordShared

/// Disk LRU of completed stream files — Apple stand-in for upstream `AudioCache`
/// + `DynamicLruCacheEvictor`. Keyed by video id, ceiling from Settings
/// (512 MB–10 GB). Whole files rather than Media3 spans: the easy path on
/// Apple, and it never evicts a track's opening while keeping its tail.
actor StreamFileCache {
    static let shared = StreamFileCache()

    private let directory: URL?
    private var verifiedFiles: [String: (stamp: DiskCache.FileStamp, hash: String)] = [:]
    private var aliases: [String: [URL]]?
    private var verifiedSources: [String: (hash: String, mediaID: String)] = [:]
    private var rememberedEntries: [String: QueueEntry] = [:]
    private var artworkTasks: [String: (id: UUID, task: Task<Void, Never>)] = [:]
    private let artworkStore: OfflineArtworkStore
    init(directory: URL? = nil, artworkStore: OfflineArtworkStore = .shared) { self.directory = directory; self.artworkStore = artworkStore }

    private static let defaultLimit: Int64 = 512 * 1024 * 1024
    private static let extensions = ["m4a", "mp4", "webm", "m4v", "aac", "flac", "ogg", "opus", "mp3", "wav", "aiff"]

    struct Manifest: Codable {
        var version: Int = 1
        var codec: String
        var kbps: Int
        var quality: String
        var sourceIdentity: String
        var recordingIdentity: String
        var complete: Bool
        var bytes: Int64
        var sha256: String
        var youtubeVideoId: String? = nil
        var relativeLoudnessDb: Double? = nil
        var durationSeconds: Int? = nil
        var playbackMediaId: String? = nil
        var recordingVerified: Bool? = nil
        var entry: QueueEntry? = nil
    }
    private var inFlight: [String: (path: String, quality: String, kbps: Int, loudnessDb: Double?, youtubeVideoId: String?, durationSeconds: Int?)] = [:]
    nonisolated static var qualityIdentity: String {
        let wifi = PlatformSettings.shared.getString(key: "audio_quality_wifi", default: "LOSSLESS")
        let cellular = PlatformSettings.shared.getString(key: "audio_quality_cellular", default: "MEDIUM")
        let musicOnly = PlatformSettings.shared.getBoolean(key: "convert_video_to_audio", default: true)
            && PlatformSettings.shared.getBoolean(key: "prefer_music_only", default: false)
        return "\(wifi)|\(cellular)|\(musicOnly)"
    }
    private func manifestURL(_ path: String) -> URL { URL(fileURLWithPath: path).appendingPathExtension("json") }
    private static func readManifest(_ url: URL) -> Manifest? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let bytes = attributes[.size] as? NSNumber, bytes.int64Value > 0, bytes.int64Value <= 8 * 1024 * 1024,
              let data = try? Data(contentsOf: url), let manifest = try? JSONDecoder().decode(Manifest.self, from: data),
              manifest.version == 1 else { return nil }
        return manifest
    }
    private func hashFile(_ path: String) -> String? {
        guard let file = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? file.close() }
        var hash = SHA256()
        do { while true { let data = try file.read(upToCount: 65536) ?? Data(); if data.isEmpty { break }; hash.update(data: data) } } catch { return nil }

        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    var folder: URL {
        if let directory { try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true); return directory }
        return DiskCache.cachesSubfolder("audio")
    }

    private func verified(_ path: String, manifest: Manifest) -> Bool {
        guard manifest.version == 1, manifest.complete, manifest.bytes > 0,
              !FileManager.default.fileExists(atPath: path + ".failed"),
              !FileManager.default.fileExists(atPath: path + ".playback-cancelled"),
              let stamp = DiskCache.FileStamp(path), stamp.bytes == manifest.bytes else { return false }
        if let known = verifiedFiles[path], known.stamp == stamp, known.hash == manifest.sha256 { return true }
        guard hashFile(path) == manifest.sha256 else { verifiedFiles[path] = nil; return false }
        if verifiedFiles.count >= 256 { verifiedFiles.removeAll(keepingCapacity: true) }
        verifiedFiles[path] = (stamp, manifest.sha256)
        return true
    }

    /// Network ceilings limit fetched bytes, not files already on disk. Keep the
    /// music-video preference separate so a preference change still takes effect.
    nonisolated static func compatiblePlaybackIdentity(_ saved: String, _ current: String) -> Bool {
        let old = saved.split(separator: "|"), new = current.split(separator: "|")
        return old.count == 3 && new.count == 3 ? old[2] == new[2] : saved == current
    }

    private func aliasedFiles(for id: String) -> [URL] {
        if aliases == nil {
            aliases = [:]
            let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            for file in files where file.pathExtension == "json" && Self.extensions.contains(file.deletingPathExtension().pathExtension) {
                if let manifest = Self.readManifest(file), manifest.recordingVerified == true, let id = manifest.playbackMediaId {
                    aliases?[id, default: []].append(file.deletingPathExtension())
                }
            }
        }
        return aliases?[id] ?? []
    }

    func path(for videoId: String, maxKbps: Int = Int.max, requireLossless: Bool = false, allowGrowing: Bool = true, allowQualityFallback: Bool = false, onlyOriginal: Bool = false) -> String? {
        if allowGrowing, let active = inFlight[videoId],
           (active.quality == Self.qualityIdentity || (allowQualityFallback && Self.compatiblePlaybackIdentity(active.quality, Self.qualityIdentity))),
           FileManager.default.fileExists(atPath: active.path),
           !FileManager.default.fileExists(atPath: active.path + ".failed"),
           !FileManager.default.fileExists(atPath: active.path + ".playback-cancelled"),
           !requireLossless, active.kbps <= maxKbps,
           !onlyOriginal || active.youtubeVideoId == videoId { return active.path }
        let candidates = (onlyOriginal ? [] : aliasedFiles(for: videoId)) + cachedURLs(for: videoId)
        for dest in candidates {
        guard !FileManager.default.fileExists(atPath: dest.path + ".failed"),
              !FileManager.default.fileExists(atPath: dest.path + ".playback-cancelled"),
              let manifest = Self.readManifest(manifestURL(dest.path)),
              manifest.complete, manifest.codec != "unknown",
              manifest.recordingIdentity == videoId || (manifest.playbackMediaId == videoId && manifest.recordingVerified == true),
              !onlyOriginal || manifest.youtubeVideoId == videoId,
              (manifest.quality == Self.qualityIdentity || (allowQualityFallback && Self.compatiblePlaybackIdentity(manifest.quality, Self.qualityIdentity))),
              manifest.kbps <= maxKbps,
              !requireLossless || ["FLAC", "ALAC", "PCM", "WAV", "AIFF"].contains(manifest.codec.uppercased()),
              verified(dest.path, manifest: manifest) else { continue }
        // A legacy entry needs a fresh resolution: its quality and completion
        // cannot be established from a file extension. Keep its bytes for any
        // active reader while the new rendition is resolved.

        DiskCache.touch(manifestURL(dest.path))
        return dest.path
        }
        return nil
    }

    /// Downloads can adopt verified completed YouTube bytes, independent of
    /// streaming network ceilings. Substitute renditions need their own identity.
    func completedDownloadPath(videoId: String, requireLossless: Bool, minimumKbps: Int, maximumKbps: Int = Int.max) -> String? {
        completedDownload(videoId: videoId, requireLossless: requireLossless, minimumKbps: minimumKbps, maximumKbps: maximumKbps)?.path
    }

    struct CompletedDownload: Sendable {
        let path: String
        let codec: String
        let kbps: Int
        fileprivate let stamp: DiskCache.FileStamp
    }

    func completedDownload(videoId: String, requireLossless: Bool, minimumKbps: Int, maximumKbps: Int = Int.max) -> CompletedDownload? {
        for dest in cachedURLs(for: videoId) {
            guard let manifest = Self.readManifest(manifestURL(dest.path)),
                  manifest.complete, manifest.recordingIdentity == videoId,
                  manifest.youtubeVideoId == videoId, manifest.kbps >= minimumKbps, manifest.kbps <= maximumKbps,
                  !requireLossless || ["FLAC", "ALAC", "PCM", "WAV", "AIFF"].contains(manifest.codec.uppercased()),
                  verified(dest.path, manifest: manifest), let stamp = verifiedFiles[dest.path]?.stamp else { continue }
            return CompletedDownload(path: dest.path, codec: manifest.codec, kbps: manifest.kbps, stamp: stamp)
        }
        return nil
    }

    // A job may have waited for another rendition to finish. Copy on the
    // cache actor and never tag replacement bytes using a prior resolution.
    func copyCompletedDownload(_ cached: CompletedDownload, to temporary: URL) throws {
        guard DiskCache.FileStamp(cached.path) == cached.stamp,
              !FileManager.default.fileExists(atPath: cached.path + ".failed"),
              !FileManager.default.fileExists(atPath: cached.path + ".playback-cancelled") else { throw CocoaError(.fileReadCorruptFile) }
        try FileManager.default.copyItem(atPath: cached.path, toPath: temporary.path)
        guard DiskCache.FileStamp(cached.path) == cached.stamp,
              DiskCache.FileStamp(temporary.path)?.bytes == cached.stamp.bytes else {
            DiskCache.removeFile(temporary)
            throw CocoaError(.fileReadCorruptFile)
        }
    }

    private struct LoudnessCache: Codable {
        var sourceSHA256: String
        var measurementVersion: String
        var trackLufs: Double
        var truePeakDbtp: Double?
    }
    // The player also measures files in the user's library. Keep derived data
    // in the app cache so a similarly named personal file is never overwritten.
    private var measurementsFolder: URL { folder.appendingPathComponent("measurements", isDirectory: true) }
    private func measurementURL(_ path: String) -> URL {
        let source = URL(fileURLWithPath: path, isDirectory: false)
        if source.deletingLastPathComponent().path == folder.path {
            return source.appendingPathExtension("loudness.json")
        }
        return measurementsFolder.appendingPathComponent(DiskCache.hashName(path)).appendingPathExtension("json")
    }
    func measuredLoudness(at path: String) -> LoudnessMeasurement? {
        let url = measurementURL(path)
        guard DiskCache.isDirectory(url.deletingLastPathComponent()), DiskCache.isRegularFile(url),
              let data = try? Data(contentsOf: url), let entry = try? JSONDecoder().decode(LoudnessCache.self, from: data),
              entry.measurementVersion == "ebur128-0.1.10-stereo", entry.sourceSHA256 == hashFile(path) else { return nil }
        return LoudnessMeasurement(trackLufs: entry.trackLufs, albumLufs: nil, truePeakDbtp: entry.truePeakDbtp)
    }
    func storeMeasurement(_ measurement: LoudnessMeasurement, at path: String) {
        guard let hash = hashFile(path) else { return }
        let entry = LoudnessCache(sourceSHA256: hash, measurementVersion: "ebur128-0.1.10-stereo", trackLufs: measurement.trackLufs, truePeakDbtp: measurement.truePeakDbtp)
        guard let data = try? JSONEncoder().encode(entry) else { return }
        let url = measurementURL(path), directory = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard DiskCache.isDirectory(directory) else { return }
        try? data.write(to: url, options: .atomic)
        if directory.path == measurementsFolder.path { DiskCache.trimFolder(directory, limitBytes: 2 * 1024 * 1024) }
    }

    func metadata(at path: String) -> Manifest? {
        let file = manifestURL(path)
        if file.deletingLastPathComponent().path == folder.path, let manifest = Self.readManifest(file) {
            return manifest
        }
        if let entry = inFlight.first(where: { $0.value.path == path }) {
            return Manifest(codec: "unknown", kbps: entry.value.kbps, quality: entry.value.quality, sourceIdentity: "growing", recordingIdentity: entry.key, complete: false, bytes: 0, sha256: "", youtubeVideoId: entry.value.youtubeVideoId, relativeLoudnessDb: entry.value.loudnessDb, durationSeconds: entry.value.durationSeconds)
        }
        return nil
    }

    /// The download has its first bytes. Later resolves of the same track must
    /// join this file instead of starting a second fetch at the handoff.
    func noteGrowing(videoId: String, path: String, kbps: Int = 0, quality: String? = nil, relativeLoudnessDb: Double? = nil, youtubeVideoId: String? = nil, durationSeconds: Int? = nil) {
        guard !FileManager.default.fileExists(atPath: path + ".complete"),
              !FileManager.default.fileExists(atPath: path + ".failed"),
              !FileManager.default.fileExists(atPath: path + ".playback-cancelled") else { return }
        inFlight[videoId] = (path, quality ?? Self.qualityIdentity, kbps, relativeLoudnessDb, youtubeVideoId, durationSeconds)
    }

    /// The download failed before it finished. Drop the pointer so the next
    /// resolve fetches again. The bytes already handed to a player stay put.
    func dropGrowing(videoId: String, path: String? = nil) {
        if path == nil || inFlight[videoId]?.path == path { inFlight.removeValue(forKey: videoId) }
    }

    func store(_ videoId: String, path: String, sourceIdentity: String = "unknown", codec: String = "unknown", kbps: Int = 0, quality: String? = nil, relativeLoudnessDb: Double? = nil, youtubeVideoId: String? = nil, durationSeconds: Int? = nil) {
        defer { if inFlight[videoId]?.path == path { inFlight.removeValue(forKey: videoId) } }
        guard DiskCache.isRegularFile(URL(fileURLWithPath: path, isDirectory: false)),
              !FileManager.default.fileExists(atPath: path + ".failed"),
              !FileManager.default.fileExists(atPath: path + ".playback-cancelled"),
              !FileManager.default.fileExists(atPath: path + ".grow") || FileManager.default.fileExists(atPath: path + ".complete") else { return }
        let suppliedExtension = URL(fileURLWithPath: path).pathExtension.lowercased()
        let ext = Self.extensions.contains(suppliedExtension) ? suppliedExtension : (AudioDownloadContainer.fileExtension(at: path) ?? suppliedExtension)
        guard Self.extensions.contains(ext), DiskCache.isDirectory(folder) else { return }
        guard let dest = cachedURLs(for: videoId, extensions: [ext]).first else { return }
        let fm = FileManager.default
        if dest.path != path {
            let staged = folder.appendingPathComponent(".incoming-" + UUID().uuidString)
            do {
                let lease = try DiskCache.stagingLease(in: folder)
                defer { DiskCache.removeFile(staged); try? lease.close() }
                try fm.copyItem(atPath: path, toPath: staged.path)
                guard !fm.fileExists(atPath: path + ".failed"), !fm.fileExists(atPath: path + ".playback-cancelled") else { return }
                try DiskCache.publishFile(staged, to: dest)
            } catch { return }
            // Leave `path` in place: the decoder may still be reading that file.
        }
        DiskCache.allowLockedPlayback(dest)
        guard let bytes = (try? fm.attributesOfItem(atPath: dest.path)[.size]) as? NSNumber,
              let hash = hashFile(dest.path), bytes.int64Value > 0 else { return }
        let playbackMediaId = videoId.contains("#") ? String(videoId.prefix(while: { $0 != "#" })) : nil
        let cachedCodec = codec == "unknown" ? (AudioDownloadContainer.fileExtension(at: dest.path)?.uppercased() ?? codec) : codec
        let recordingVerified = playbackMediaId.map { $0.hasPrefix("src:") || $0.hasPrefix("saavn:") || (verifiedSources[videoId]?.hash == hash && verifiedSources[videoId]?.mediaID == $0) } ?? true
        let entry = rememberedEntries[playbackMediaId ?? videoId]
        let manifest = Manifest(codec: cachedCodec, kbps: kbps, quality: quality ?? Self.qualityIdentity, sourceIdentity: sourceIdentity, recordingIdentity: videoId, complete: true, bytes: bytes.int64Value, sha256: hash, youtubeVideoId: youtubeVideoId, relativeLoudnessDb: relativeLoudnessDb, durationSeconds: durationSeconds, playbackMediaId: playbackMediaId, recordingVerified: recordingVerified, entry: entry)
        guard let data = try? JSONEncoder().encode(manifest), (try? data.write(to: manifestURL(dest.path), options: .atomic)) != nil else { return }
        verifiedFiles[dest.path] = nil
        if let playbackMediaId { aliases?[playbackMediaId]?.removeAll { $0 == dest } }
        if let playbackMediaId, recordingVerified {
            _ = aliasedFiles(for: playbackMediaId)
            aliases?[playbackMediaId]?.removeAll { $0 == dest }
            aliases?[playbackMediaId, default: []].insert(dest, at: 0)
        }
        DiskCache.touch(manifestURL(dest.path))
        trim(keeping: videoId)
        if let entry { preserveArtwork(entry, path: dest.path, allowNetwork: true) }
    }

    /// Preserve names and covers even if listening history or the image LRU is cleared.
    func remember(_ entry: QueueEntry, allowNetwork: Bool = true) async {
        var metadata = entry; metadata.artworkData = nil
        if rememberedEntries.count >= 128, rememberedEntries[entry.id] == nil,
           let expired = rememberedEntries.keys.first(where: { id in !inFlight.keys.contains(where: { String($0.prefix(while: { $0 != "#" })) == id }) }) {
            rememberedEntries[expired] = nil
        }
        rememberedEntries[entry.id] = metadata
        let candidates = aliasedFiles(for: entry.id) + cachedURLs(for: entry.id)
        for file in Set(candidates) {
            guard var manifest = self.metadata(at: file.path), manifest.complete,
                  manifest.recordingIdentity == entry.id || (manifest.playbackMediaId == entry.id && manifest.recordingVerified == true),
                  FileManager.default.fileExists(atPath: file.path) else { continue }
            var saved = metadata
            if saved.publicArtworkURL == nil, let previous = manifest.entry, previous.id == entry.id {
                saved.publicArtworkURL = previous.publicArtworkURL
            }
            if let url = saved.thumbnailUrl, LocalArtwork.isReference(url),
               let original = manifest.entry?.thumbnailUrl, !LocalArtwork.isReference(original) {
                saved.thumbnailUrl = original
            }
            manifest.entry = saved
            rememberedEntries[entry.id] = saved
            if let encoded = try? JSONEncoder().encode(manifest) { try? encoded.write(to: manifestURL(file.path), options: .atomic) }
            preserveArtwork(saved, path: file.path, allowNetwork: allowNetwork)
        }
    }
    private func preserveArtwork(_ entry: QueueEntry, path: String, allowNetwork: Bool) {
        artworkTasks[path]?.task.cancel()
        let id = UUID(), store = artworkStore
        let task = Task(priority: .utility) { [weak self] in
            await OfflineArtwork.preserve(entry, audioPath: path, store: store, allowNetwork: allowNetwork)
            await self?.finishedArtwork(path: path, id: id)
        }
        artworkTasks[path] = (id, task)
    }
    private func finishedArtwork(path: String, id: UUID) {
        if artworkTasks[path]?.id == id { artworkTasks[path] = nil }
    }

    func markRecordingVerified(mediaID: String, cacheKey: String, sourcePath: String) {
        guard DiskCache.isRegularFile(URL(fileURLWithPath: sourcePath, isDirectory: false)),
              !FileManager.default.fileExists(atPath: sourcePath + ".failed"),
              !FileManager.default.fileExists(atPath: sourcePath + ".playback-cancelled"),
              let hash = hashFile(sourcePath) else { return }
        if verifiedSources.count >= 128 { verifiedSources.removeAll(keepingCapacity: true) }
        verifiedSources[cacheKey] = (hash, mediaID)
        for cached in cachedURLs(for: cacheKey) {
            guard var manifest = metadata(at: cached.path), manifest.recordingIdentity == cacheKey,
                  manifest.sha256 == hash, verified(cached.path, manifest: manifest) else { continue }
            manifest.recordingVerified = true; manifest.playbackMediaId = mediaID
            guard let data = try? JSONEncoder().encode(manifest), (try? data.write(to: manifestURL(cached.path), options: .atomic)) != nil else { return }
            _ = aliasedFiles(for: mediaID)
            aliases?[mediaID]?.removeAll { $0 == cached }
            aliases?[mediaID, default: []].insert(cached, at: 0)
            return
        }
    }

    func storeDuration(_ seconds: Int, at path: String) {
        guard seconds > 0, URL(fileURLWithPath: path, isDirectory: false).deletingLastPathComponent().path == folder.path,
              var manifest = metadata(at: path), manifest.complete else { return }
        manifest.durationSeconds = seconds
        if let data = try? JSONEncoder().encode(manifest) { try? data.write(to: manifestURL(path), options: .atomic) }
    }

    func clear() {
        artworkTasks.values.forEach { $0.task.cancel() }; artworkTasks.removeAll()
        rememberedEntries.removeAll()
        inFlight.removeAll()
        verifiedFiles.removeAll()
        aliases = nil
        verifiedSources.removeAll()
        guard DiskCache.isDirectory(folder) else { return }
        DiskCache.clearFolder(measurementsFolder)
        DiskCache.reclaimStaging(in: folder)
        DiskCache.clearFolder(folder)
    }

    // MARK: - What is on disk

    /// One cached track, as the Cached Songs list needs it.
    struct CachedEntry: Identifiable, Sendable {
        let videoId: String
        let audioPath: String
        let bytes: Int64
        let durationSeconds: Int?
        let codec: String
        let modified: Date
        var entry: QueueEntry? = nil
        var artworkReference: String? = nil

        var id: String { videoId }
    }

    /// Every finished track in the cache, newest first.
    ///
    /// The manifest is what says whether a file is a finished track or a
    /// half-written one, so a file without a readable manifest is not listed —
    /// it is not something the listener could play from the cache anyway.
    func entries() -> [CachedEntry] {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]
        )) ?? []
        var out: [CachedEntry] = []
        for manifestFile in urls where manifestFile.pathExtension == "json" && Self.extensions.contains(manifestFile.deletingPathExtension().pathExtension) {
            guard let manifest = Self.readManifest(manifestFile), manifest.complete, manifest.bytes > 0,
                  (!manifest.recordingIdentity.contains("#") && manifest.playbackMediaId == nil) || manifest.recordingVerified == true else { continue }
            let audio = manifestFile.deletingPathExtension()
            let values = try? audio.resourceValues(forKeys: Set(keys))
            guard DiskCache.isRegularFile(audio), Int64(values?.fileSize ?? 0) == manifest.bytes,
                  !FileManager.default.fileExists(atPath: audio.path + ".failed"),
                  !FileManager.default.fileExists(atPath: audio.path + ".playback-cancelled") else { continue }
            out.append(CachedEntry(
                videoId: manifest.playbackMediaId ?? manifest.recordingIdentity,
                audioPath: audio.path, bytes: Int64(values?.fileSize ?? 0),
                durationSeconds: manifest.durationSeconds,
                codec: manifest.codec,
                modified: values?.contentModificationDate ?? .distantPast,
                entry: manifest.entry,
                artworkReference: FileManager.default.fileExists(atPath: OfflineArtworkStore.coverURL(audioPath: audio.path).path) ? LocalArtwork.reference(path: audio.path) : nil
            ))
        }
        var seen: Set<String> = []
        return out.sorted { $0.modified > $1.modified }.filter { seen.insert($0.videoId).inserted }
    }

    /// Drops one track's cached audio and its manifest.
    func remove(_ videoId: String) {
        forget(videoId: videoId)
    }

    /// Drops everything cached for one track, and forgets where it was growing.
    ///
    /// The growing path has to go too, and not only the finished copy: a revert
    /// sends the track back to YouTube's own upload, and leaving the old file in
    /// `inFlight` means the next `path(for:)` finds it still there and hands
    /// back the exact copy the listener just rejected — so the revert appears to
    /// do nothing. Every extension is tried because the cached file's extension
    /// is whichever one the source offered, and the rejected copy is the one
    /// nobody remembers the extension of.
    func forget(videoId: String) {
        let growing = inFlight.removeValue(forKey: videoId)
        guard DiskCache.isDirectory(folder) else { return }
        let candidates = aliasedFiles(for: videoId) + cachedURLs(for: videoId)
        for file in Set(candidates) {
            if let manifest = Self.readManifest(manifestURL(file.path)),
               manifest.recordingIdentity != videoId && manifest.playbackMediaId != videoId { continue }
            artworkTasks.removeValue(forKey: file.path)?.task.cancel()
            verifiedFiles[file.path] = nil
            OfflineArtworkStore.remove(audioPath: file.path)
            DiskCache.removeFile(file)
            DiskCache.removeFile(manifestURL(file.path))
            DiskCache.removeFile(file.appendingPathExtension("loudness.json"))
        }
        aliases?[videoId] = nil
        if let growing, growing.path != folder.path {
            DiskCache.removeFile(URL(fileURLWithPath: growing.path, isDirectory: false))
        }
    }

    func trim(keeping videoId: String? = nil, limitBytes: Int64? = nil) {
        guard DiskCache.isDirectory(folder) else { return }
        let limit = limitBytes ?? PlatformSettings.shared.getLong(key: "audio_cache_limit_bytes", default: Self.defaultLimit)
        let files = FileManager.default
        let contents = (try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey])) ?? []
        let urls = contents.filter { !$0.lastPathComponent.hasPrefix(".incoming-") }
        if urls.count != contents.count { DiskCache.reclaimStaging(in: folder, contents: contents) }
        var total = urls.reduce(Int64(0)) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        let audio = urls.filter { Self.extensions.contains($0.pathExtension) }.sorted {
            ((try? manifestURL($0.path).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
                < ((try? manifestURL($1.path).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
        }
        for file in audio where total > limit {
            let manifest = metadata(at: file.path)
            guard videoId == nil || manifest?.recordingIdentity != videoId,
                  !sourceHasPlaybackReaders(source: file.path) else { continue }
            if let id = manifest?.playbackMediaId {
                aliases?[id]?.removeAll { $0 == file }
                if aliases?[id]?.isEmpty == true { aliases?[id] = nil }
            }
            artworkTasks.removeValue(forKey: file.path)?.task.cancel()
            for part in [file, manifestURL(file.path), file.appendingPathExtension("loudness.json"), OfflineArtworkStore.coverURL(audioPath: file.path), file.appendingPathExtension("artwork.json")] {
                let bytes = Int64((try? part.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                if DiskCache.isRegularFile(part), (try? files.removeItem(at: part)) != nil { total -= bytes }
            }
            verifiedFiles[file.path] = nil
        }
    }

    // Older caches collapsed ':' and '/' into '_'. Only reuse an old filename
    // if the manifest names this recording. New names also work on case-folding volumes.
    private func cachedURLs(for videoId: String, extensions: [String] = StreamFileCache.extensions) -> [URL] {
        let root = folder, stem = "media-" + DiskCache.hashName(videoId)
        let legacy = videoId.hasPrefix(".") || videoId.utf8.count > 210 || videoId.utf8.contains(0)
            ? nil : videoId.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
        return extensions.map { ext in
            let current = root.appendingPathComponent("\(stem).\(ext)", isDirectory: false)
            guard let legacy, !FileManager.default.fileExists(atPath: current.path) else { return current }
            let old = root.appendingPathComponent("\(legacy).\(ext)", isDirectory: false)
            guard FileManager.default.fileExists(atPath: old.path),
                  Self.readManifest(manifestURL(old.path))?.recordingIdentity == videoId else { return current }
            return old
        }
    }
}

/// Looping canvas clips, capped at 150 MB like upstream `CanvasCache`.
actor CanvasFileCache {
    static let shared = CanvasFileCache()
    private static let limit: Int64 = 150 * 1024 * 1024
    private struct InFlightDownload {
        let id: UUID
        var task: Task<Void, Never>?
        var waiters: [UUID: CheckedContinuation<URL, Never>]
    }
    private var inFlight: [URL: InFlightDownload] = [:]

    var folder: URL { DiskCache.cachesSubfolder("canvas") }

    func cachedFile(for remote: URL) async -> URL {
        if remote.isFileURL { return remote }
        let ext = remote.pathExtension.lowercased()
        // AVPlayer must see an HLS playlist as a network resource so it can
        // resolve and fetch its media segments. Do not snapshot the playlist
        // into a local file, where its relative segment URLs would break.
        if ["m3u", "m3u8"].contains(ext) { return remote }
        // Keep the container extension on disk; AVPlayer uses it when opening
        // the downloaded movie as a local asset.
        guard ["mp4", "m4v", "mov", "webm"].contains(ext) else { return remote }
        let dest = folder.appendingPathComponent("\(DiskCache.hashName(remote.absoluteString)).\(ext)")
        if DiskCache.isRegularFile(dest) {
            DiskCache.touch(dest)
            return dest
        }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(returning: remote)
                    return
                }
                registerWaiter(continuation, id: waiterID, remote: remote, destination: dest)
            }
        } onCancel: {
            Task { await self.cancelWaiter(for: remote, waiterID: waiterID) }
        }
    }

    private func registerWaiter(
        _ continuation: CheckedContinuation<URL, Never>,
        id waiterID: UUID,
        remote: URL,
        destination: URL
    ) {
        if var flight = inFlight[remote] {
            flight.waiters[waiterID] = continuation
            inFlight[remote] = flight
            return
        }

        let operationID = UUID()
        inFlight[remote] = InFlightDownload(id: operationID, task: nil, waiters: [waiterID: continuation])
        let task = Task { [weak self] in
            guard let self else { return }
            let result = await self.download(remote, to: destination)
            await self.finishDownload(for: remote, operationID: operationID, result: result)
        }
        if var flight = inFlight[remote], flight.id == operationID {
            flight.task = task
            inFlight[remote] = flight
        }
    }

    private func cancelWaiter(for remote: URL, waiterID: UUID) {
        guard var flight = inFlight[remote],
              let continuation = flight.waiters.removeValue(forKey: waiterID) else { return }
        continuation.resume(returning: remote)
        if flight.waiters.isEmpty {
            inFlight[remote] = nil
            flight.task?.cancel()
        } else {
            inFlight[remote] = flight
        }
    }

    private func finishDownload(for remote: URL, operationID: UUID, result: URL) {
        guard let flight = inFlight[remote], flight.id == operationID else { return }
        inFlight[remote] = nil
        for continuation in flight.waiters.values {
            continuation.resume(returning: result)
        }
    }

    private func download(_ remote: URL, to dest: URL) async -> URL {
        guard let (data, response) = try? await VideoRangeDelivery.fetch(CanvasMediaRequest.download(remote), limit: Int(Self.limit)),
              !Task.isCancelled, !data.isEmpty else { return remote }
        guard let http = response as? HTTPURLResponse else { return remote }
        guard VideoRangeDelivery.isCompleteBody(http, count: data.count) else {
            PlaybackDebugLog.shared.record("animated artwork download failed HTTP \(http.statusCode)")
            return remote
        }
        if let mimeType = response.mimeType?.lowercased(), mimeType.contains("mpegurl") {
            return remote
        }
        if let mimeType = response.mimeType?.lowercased(),
           mimeType.contains("text/") || mimeType.contains("json") { return remote }
        guard DiskCache.isDirectory(folder), (try? data.write(to: dest, options: .atomic)) != nil else { return remote }
        DiskCache.trimFolder(folder, limitBytes: Self.limit)
        return DiskCache.isRegularFile(dest) ? dest : remote
    }

    func invalidate(_ remote: URL) {
        cancelDownload(remote)
        let ext = remote.pathExtension.lowercased()
        let path = folder.appendingPathComponent("\(DiskCache.hashName(remote.absoluteString)).\(ext)")
        DiskCache.removeFile(path)
    }

    private func cancelDownload(_ remote: URL) {
        guard let flight = inFlight.removeValue(forKey: remote) else { return }
        flight.task?.cancel()
        for waiter in flight.waiters.values { waiter.resume(returning: remote) }
    }

    func clear() {
        for remote in Array(inFlight.keys) { cancelDownload(remote) }
        DiskCache.clearFolder(folder)
    }
}

enum DiskCache {
    // Replacing a file can preserve both its size and modification date. The
    // inode and change time also invalidate a previous digest after a rewrite.
    struct FileStamp: Equatable, Sendable {
        let bytes: Int64
        private let device: dev_t
        private let inode: ino_t
        private let seconds: Int
        private let nanoseconds: Int

        init?(_ path: String) {
            var info = stat()
            guard !path.utf8.contains(0), lstat(path, &info) == 0,
                  info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { return nil }
            bytes = Int64(info.st_size)
            device = info.st_dev
            inode = info.st_ino
            #if canImport(Darwin)
            let changed = info.st_ctimespec
            #else
            let changed = info.st_ctim
            #endif
            seconds = changed.tv_sec
            nanoseconds = changed.tv_nsec
        }
    }

    // attributesOfItem reports a symbolic link as a link, unlike fileExists.
    static func isRegularFile(_ url: URL) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType) == .typeRegular
    }
    static func isDirectory(_ url: URL) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType) == .typeDirectory
    }
    static func removeFile(_ url: URL) {
        if isRegularFile(url) { try? FileManager.default.removeItem(at: url) }
    }
    // A stable, empty lock file coordinates all writers in the private folder.
    // Tagging can replace the staged inode. Closing the lease or terminating
    // the process releases its lock regardless of which inode holds the audio.
    static func stagingLease(in folder: URL, cleanup: Bool = false) throws -> FileHandle {
        guard isDirectory(folder) else { throw CocoaError(.fileWriteUnknown) }
        let lockFile = folder.appendingPathComponent(".incoming-lease", isDirectory: false)
        let fd = open(lockFile.path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, mode_t(0o600))
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let lease = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              info.st_nlink == 1, info.st_size == 0 else { throw CocoaError(.fileWriteUnknown) }
        guard flock(fd, cleanup ? LOCK_EX | LOCK_NB : LOCK_SH) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return lease
    }
    static func reclaimStaging(in folder: URL, contents: [URL]? = nil, audioExtensions: [String]? = nil,
                               preserving indexed: Set<String> = []) {
        guard isDirectory(folder) else { return }
        let files = contents ?? (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        let candidates = files.filter { file in
            let name = file.lastPathComponent
            guard name.hasPrefix(".incoming-"), !indexed.contains(name) else { return false }
            let stem: String
            if let audioExtensions {
                guard audioExtensions.contains(file.pathExtension.lowercased()) else { return false }
                stem = file.deletingPathExtension().lastPathComponent
            } else { stem = name }
            let id = String(stem.dropFirst(".incoming-".count))
            return UUID(uuidString: id)?.uuidString == id
        }
        guard !candidates.isEmpty, let lease = try? stagingLease(in: folder, cleanup: true) else { return }
        defer { try? lease.close() }
        let directory = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { return }
        defer { _ = close(directory) }
        for file in candidates {
            let name = file.lastPathComponent
            var info = stat()
            guard fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), info.st_nlink == 1 else { continue }
            _ = unlinkat(directory, name, 0)
        }
    }
    /// Both paths are created in the same directory. A single rename keeps
    /// readers on their original inode and leaves the old file intact on error.
    static func publishFile(_ staged: URL, to destination: URL) throws {
        guard isRegularFile(staged), !destination.path.utf8.contains(0),
              staged.deletingLastPathComponent().path == destination.deletingLastPathComponent().path
        else { throw CocoaError(.fileWriteInvalidFileName) }
        guard rename(staged.path, destination.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
    static func allowLockedPlayback(_ url: URL) {
        #if os(iOS)
        try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: url.path)
        #endif
    }
    static func cachesSubfolder(_ name: String) -> URL {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("BitChord/\(name)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if name == "audio", isDirectory(dir) { allowLockedPlayback(dir) }
        return dir
    }

    static func hashName(_ raw: String) -> String {
        SHA256.hash(data: Data(raw.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func touch(_ url: URL) {
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
    }

    static func trimFolder(_ folder: URL, limitBytes: Int64, keepingPrefix: String? = nil) {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]
        )) ?? []
        struct Item { var url: URL; var date: Date; var size: Int64 }
        var items: [Item] = urls.compactMap { url in
            let values = try? url.resourceValues(forKeys: Set(keys))
            guard values?.isRegularFile == true else { return nil }
            return Item(
                url: url,
                date: values?.contentModificationDate ?? .distantPast,
                size: Int64(values?.fileSize ?? 0)
            )
        }
        var total = items.reduce(Int64(0)) { $0 + $1.size }
        guard total > limitBytes else { return }
        items.sort { $0.date < $1.date }
        for item in items {
            if total <= limitBytes { break }
            if let keepingPrefix, item.url.deletingPathExtension().lastPathComponent == keepingPrefix {
                continue
            }
            try? FileManager.default.removeItem(at: item.url)
            total -= item.size
        }
    }

    static func clearFolder(_ folder: URL) {
        guard isDirectory(folder) else { return }
        let urls = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        for url in urls where !url.lastPathComponent.hasPrefix(".incoming-") { removeFile(url) }
    }
}
