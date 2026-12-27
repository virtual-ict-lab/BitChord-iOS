import Foundation
import CryptoKit
import ImageIO
import UniformTypeIdentifiers
import BitChordShared

/// One bounded cover beside each saved audio file. A URL/credential digest
/// joins display sizes; the audio file, rather than the image LRU, owns retention.
actor OfflineArtworkStore {
    static let shared = OfflineArtworkStore()
    nonisolated static let didSaveCover = Notification.Name("BitChord.savedCoverDidChange")
    private let audioDirectories: [URL]
    private let imageDirectory: URL
    private let diskLimit: Int64
    private(set) var cacheGeneration: UInt64 = 0
    private var owners: [String: Set<String>]?
    private var lastTrim = Date.distantPast
    private struct Record: Codable { var key: String; var sha256: String; var pixels: Int }
    private struct Rendition: Codable { var requested: Int; var received: Int }

    init(audioDirectories: [URL]? = nil, imageDirectory: URL? = nil, diskLimit: Int64 = 128 * 1024 * 1024) {
        self.diskLimit = diskLimit
        let files = FileManager.default
        self.audioDirectories = audioDirectories ?? [
            files.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("BitChord/audio"),
            files.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("BitChord/Downloads/audio")
        ]
        self.imageDirectory = imageDirectory ?? DiskCache.cachesSubfolder("images")
    }

    nonisolated static func key(url: String, headers: [String: String]) -> String {
        "v2-" + identity(SharedArtwork.canonicalURL(url), headers)
    }

    nonisolated static func legacyKey(url: String, headers: [String: String]) -> String {
        let canonical = url.replacingOccurrences(of: #"w\d+-h\d+"#, with: "w*-h*", options: .regularExpression)
        return identity(canonical, headers)
    }
    nonisolated private static func identity(_ canonical: String, _ headers: [String: String]) -> String {
        digest(canonical + "\u{0}" + headers.sorted { $0.key < $1.key }.map { $0.key + ":" + $0.value }.joined(separator: "\u{0}"))
    }
    nonisolated private static func digest(_ value: String) -> String { digest(Data(value.utf8)) }
    nonisolated private static func digest(_ value: Data) -> String { SHA256.hash(data: value).map { String(format: "%02x", $0) }.joined() }
    nonisolated static func coverURL(audioPath: String) -> URL { URL(fileURLWithPath: audioPath).appendingPathExtension("artwork") }
    nonisolated private static func recordURL(_ audioPath: String) -> URL { URL(fileURLWithPath: audioPath).appendingPathExtension("artwork.json") }
    nonisolated static func remove(audioPath: String) {
        guard DiskCache.isDirectory(coverURL(audioPath: audioPath).deletingLastPathComponent()) else { return }
        DiskCache.removeFile(coverURL(audioPath: audioPath))
        DiskCache.removeFile(recordURL(audioPath))
    }

    nonisolated private static func isAudioFile(_ path: String) -> Bool {
        let file = URL(fileURLWithPath: path, isDirectory: false)
        return DiskCache.isDirectory(file.deletingLastPathComponent()) && DiskCache.isRegularFile(file)
    }

    // Both sidecar destinations must be usable before replacing either one.
    nonisolated private static func canWriteFile(_ url: URL) -> Bool {
        var info = stat()
        if lstat(url.path, &info) != 0 { return errno == ENOENT }
        return info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) && info.st_nlink == 1
    }

    nonisolated private static func dimensions(_ data: Data) -> (width: Int, height: Int)? {
        guard data.count <= 8 * 1024 * 1024, let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? NSNumber,
              let height = properties[kCGImagePropertyPixelHeight] as? NSNumber,
              width.intValue > 0, height.intValue > 0 else { return nil }
        let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        return (5...8).contains(orientation) ? (height.intValue, width.intValue) : (width.intValue, height.intValue)
    }
    nonisolated static func pixels(_ data: Data) -> Int? { pixels(data, matchingCrop: nil) }
    nonisolated static func pixels(_ data: Data, matchingCrop url: String?) -> Int? {
        guard let size = dimensions(data) else { return nil }
        if let url, !SharedArtwork.matchesCrop(url, width: size.width, height: size.height) { return nil }
        return max(size.width, size.height)
    }
    nonisolated static func normalized(_ data: Data) -> Data? {
        guard let originalPixels = pixels(data), originalPixels > 0, let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: min(originalPixels, SharedArtwork.maximumPixels),
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else { return nil }
        let output = NSMutableData()
        let hasAlpha: Bool
        switch image.alphaInfo {
        case .first, .last, .premultipliedFirst, .premultipliedLast, .alphaOnly: hasAlpha = true
        default: hasAlpha = false
        }
        let format = hasAlpha ? UTType.png : UTType.jpeg
        guard let destination = CGImageDestinationCreateWithData(output, format.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        guard CGImageDestinationFinalize(destination), output.length <= 2 * 1024 * 1024 else { return nil }
        return output as Data
    }

    private func read(_ url: URL, limit: Int = 2 * 1024 * 1024) -> Data? {
        guard DiskCache.isDirectory(url.deletingLastPathComponent()),
              let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let bytes = attributes[.size] as? NSNumber,
              bytes.int64Value > 0, bytes.int64Value <= Int64(limit) else { return nil }
        return try? Data(contentsOf: url)
    }
    func image(_ data: Data) -> Data? { Self.normalized(data) }
    private func loadOwners() {
        guard owners == nil else { return }
        owners = [:]
        for directory in audioDirectories where DiskCache.isDirectory(directory) {
            let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
            for file in files where file.lastPathComponent.hasSuffix(".artwork.json") {
                let path = file.deletingPathExtension().deletingPathExtension().path
                if Self.isAudioFile(path), let data = read(file, limit: 4096),
                   let record = try? JSONDecoder().decode(Record.self, from: data) {
                    owners?[record.key, default: []].insert(path)
                }
            }
        }
    }
    func data(audioPath: String, matchingKey: String? = nil) -> Data? {
        guard Self.isAudioFile(audioPath),
              let metadata = read(Self.recordURL(audioPath), limit: 4096),
              let record = try? JSONDecoder().decode(Record.self, from: metadata),
              matchingKey == nil || record.key == matchingKey,
              let data = read(Self.coverURL(audioPath: audioPath)), Self.digest(data) == record.sha256 else { return nil }
        return data
    }
    func cachedData(url: String, headers: [String: String]) -> Data? {
        let requestedKey = Self.key(url: url, headers: headers)
        var keys = [requestedKey]
        // Build 32 merged square and rectangular variants under one key.
        // Consult that key only when the resource path is unambiguous, then
        // validate actual byte dimensions for both disk and audio-owned covers.
        if let oldURL = SharedArtwork.legacyCanonicalURL(url) {
            let oldKey = "v2-" + Self.identity(oldURL, headers)
            if oldKey != requestedKey { keys.append(oldKey) }
        }
        loadOwners()
        var best: Data?, bestPixels = 0
        for key in keys {
            let legacyCrop = key == requestedKey ? nil : url
            let canonical = imageDirectory.appendingPathComponent("cover-" + key)
            if let image = read(canonical), let pixels = Self.pixels(image, matchingCrop: legacyCrop), pixels > bestPixels {
                best = image; bestPixels = pixels; DiskCache.touch(canonical)
            }
            if bestPixels >= SharedArtwork.maximumPixels { return best }
            for path in owners?[key] ?? [] {
                guard let metadata = read(Self.recordURL(path), limit: 4096),
                      let record = try? JSONDecoder().decode(Record.self, from: metadata), record.key == key else {
                    owners?[key]?.remove(path); continue
                }
                guard record.pixels > bestPixels else { continue }
                if let image = data(audioPath: path, matchingKey: key),
                   let pixels = Self.pixels(image, matchingCrop: legacyCrop), pixels > bestPixels {
                    best = image; bestPixels = pixels
                    if pixels >= SharedArtwork.maximumPixels { return best }
                }
            }
        }
        return best
    }
    /// A small original may be the best the server has. Keep that evidence
    /// beside the cache so reopening a view or relaunching need not refetch it.
    func satisfies(_ data: Data, url: String, headers: [String: String], minimumPixels: Int) -> Bool {
        guard minimumPixels > 0 else { return true }
        guard let pixels = Self.pixels(data) else { return false }
        if pixels >= minimumPixels { return true }
        let file = imageDirectory.appendingPathComponent("rendition-" + Self.key(url: url, headers: headers))
        guard let bytes = read(file, limit: 512), let found = try? JSONDecoder().decode(Rendition.self, from: bytes) else { return false }
        return found.requested >= minimumPixels && pixels >= found.received
    }
    func clearTransientImages() {
        cacheGeneration &+= 1
        guard DiskCache.isDirectory(imageDirectory) else { return }
        let files = (try? FileManager.default.contentsOfDirectory(at: imageDirectory, includingPropertiesForKeys: nil)) ?? []
        for file in files where Self.isRawImageFile(file) { DiskCache.removeFile(file) }
    }

    nonisolated static func isRawImageFile(_ url: URL) -> Bool {
        url.lastPathComponent.hasPrefix("cover-") || url.lastPathComponent.hasPrefix("rendition-")
    }

    @discardableResult func cache(data: Data, url: String, headers: [String: String], requestedPixels: Int = 0, generation: UInt64? = nil) -> Data? {
        guard let image = Self.normalized(data), let pixels = Self.pixels(image) else { return nil }
        if let generation, generation != cacheGeneration { return image }
        try? FileManager.default.createDirectory(at: imageDirectory, withIntermediateDirectories: true)
        guard DiskCache.isDirectory(imageDirectory) else { return image }
        let key = Self.key(url: url, headers: headers)
        if requestedPixels > pixels {
            let file = imageDirectory.appendingPathComponent("rendition-" + key)
            let previous = read(file, limit: 512).flatMap { try? JSONDecoder().decode(Rendition.self, from: $0) }
            if requestedPixels >= (previous?.requested ?? 0), Self.canWriteFile(file),
               let record = try? JSONEncoder().encode(Rendition(requested: requestedPixels, received: pixels)),
               (try? record.write(to: file, options: .atomic)) != nil {
                DiskCache.allowLockedPlayback(file)
            }
        }
        let file = imageDirectory.appendingPathComponent("cover-" + key)
        if let saved = cachedData(url: url, headers: headers), (Self.pixels(saved) ?? 0) >= pixels { return saved }
        guard Self.canWriteFile(file), (try? image.write(to: file, options: .atomic)) != nil else { return image }
        DiskCache.allowLockedPlayback(file)
        if Date().timeIntervalSince(lastTrim) > 60 {
            lastTrim = Date(); DiskCache.trimFolder(imageDirectory, limitBytes: diskLimit)
        }
        return image
    }
    @discardableResult func retain(data: Data, url: String, headers: [String: String], audioPath: String) -> Data? {
        guard Self.isAudioFile(audioPath), let pixels = Self.pixels(data) else { return nil }
        let key = Self.key(url: url, headers: headers)
        if let metadata = read(Self.recordURL(audioPath), limit: 4096),
           let saved = try? JSONDecoder().decode(Record.self, from: metadata), saved.key == key,
           saved.pixels >= min(1200, pixels), let existing = self.data(audioPath: audioPath) { return existing }
        guard let image = Self.normalized(data) else { return nil }
        return write(image: image, key: key, audioPath: audioPath)
    }
    func copy(from sourcePath: String, to audioPath: String) -> Bool {
        guard Self.isAudioFile(audioPath),
              let metadata = read(Self.recordURL(sourcePath), limit: 4096),
              let record = try? JSONDecoder().decode(Record.self, from: metadata),
              let image = data(audioPath: sourcePath) else { return false }
        return write(image: image, key: record.key, audioPath: audioPath) != nil
    }
    private func write(image: Data, key: String, audioPath: String) -> Data? {
        guard Self.canWriteFile(Self.coverURL(audioPath: audioPath)), Self.canWriteFile(Self.recordURL(audioPath)) else { return nil }
        let record = Record(key: key, sha256: Self.digest(image), pixels: Self.pixels(image) ?? 0)
        if let previous = read(Self.recordURL(audioPath), limit: 4096),
           let saved = try? JSONDecoder().decode(Record.self, from: previous), saved.key == key,
           saved.pixels >= record.pixels, let existing = self.data(audioPath: audioPath) { return existing }
        do {
            try image.write(to: Self.coverURL(audioPath: audioPath), options: .atomic)
            try JSONEncoder().encode(record).write(to: Self.recordURL(audioPath), options: .atomic)
            DiskCache.allowLockedPlayback(Self.coverURL(audioPath: audioPath)); DiskCache.allowLockedPlayback(Self.recordURL(audioPath))
            guard Self.isAudioFile(audioPath) else { Self.remove(audioPath: audioPath); return nil }
            loadOwners(); owners?[key, default: []].insert(audioPath)
            NotificationCenter.default.post(name: Self.didSaveCover, object: audioPath)
            return image
        } catch { return nil }
    }
}

enum OfflineArtwork {
    static func data(for entry: QueueEntry, store: OfflineArtworkStore = .shared, allowNetwork: Bool = true,
                     minimumPixels: Int = SharedArtwork.maximumPixels) async -> Data? {
        guard let url = entry.publicArtworkURL ?? entry.thumbnailUrl else {
            guard let data = entry.artworkData else { return nil }
            return await store.image(data)
        }
        if LocalArtwork.isReference(url) { return await LocalArtwork.shared.data(for: url) }
        let headers = WebDavBridge.shared.playbackHeaders(fileUrl: url)
        let saved = await store.cachedData(url: url, headers: headers)
        guard allowNetwork, !Task.isCancelled else { return saved }
        let target = SharedArtwork.pixelHint(url) == nil ? 0 : minimumPixels
        if let saved, await store.satisfies(saved, url: url, headers: headers, minimumPixels: target) { return saved }
        return await ArtworkRequests.shared.data(url: url, headers: headers, minimumPixels: target) ?? saved
    }
    static func preserve(_ entry: QueueEntry, audioPath: String, store: OfflineArtworkStore = .shared, allowNetwork: Bool = true) async {
        if let url = entry.publicArtworkURL ?? entry.thumbnailUrl, LocalArtwork.isReference(url), let path = URL(string: url)?.path,
           await store.copy(from: path, to: audioPath) { return }
        guard FileManager.default.fileExists(atPath: audioPath), !Task.isCancelled,
              let data = await data(for: entry, store: store, allowNetwork: allowNetwork, minimumPixels: 544), !Task.isCancelled else { return }
        let url = entry.publicArtworkURL ?? entry.thumbnailUrl ?? "embedded:\(entry.source)|\(entry.id)"
        let headers = LocalArtwork.isReference(url) ? [:] : WebDavBridge.shared.playbackHeaders(fileUrl: url)
        await store.retain(data: data, url: url, headers: headers, audioPath: audioPath)
    }
}
