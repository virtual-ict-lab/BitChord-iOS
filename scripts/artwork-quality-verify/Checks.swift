import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(ImageIO)
import ImageIO
import UniformTypeIdentifiers
import CoreGraphics
#endif

enum DiskCache {
    static func cachesSubfolder(_ name: String) -> URL { FileManager.default.temporaryDirectory.appendingPathComponent(name) }
    static func isDirectory(_ url: URL) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType) == .typeDirectory
    }
    static func isRegularFile(_ url: URL) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType) == .typeRegular
    }
    static func removeFile(_ url: URL) {
        guard (try? FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType) == .typeRegular else { return }
        try? FileManager.default.removeItem(at: url)
    }
    static func touch(_ url: URL) {}
    static func allowLockedPlayback(_ url: URL) {}
    static func trimFolder(_ directory: URL, limitBytes: Int64) {}
}
struct GuardedHTTP {
    static let shared = Self()
    func data(for request: URLRequest) async throws -> Data { fatalError("unexpected network") }
}
struct LocalArtwork {
    static let shared = Self()
    static func isReference(_ url: String) -> Bool { false }
    static func sizedReference(_ url: String, pixels: Int) -> String { url }
    func data(for url: String) async -> Data? { nil }
}

private func image(_ pixels: Int, height: Int? = nil) -> Data {
    let height = height ?? pixels
    #if canImport(ImageIO)
    let context = CGContext(data: nil, width: pixels, height: height, bitsPerComponent: 8,
        bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    context.setFillColor(CGColor(gray: 0.5, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: pixels, height: height))
    let bytes = NSMutableData()
    let target = CGImageDestinationCreateWithData(bytes, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(target, context.makeImage()!, nil)
    precondition(CGImageDestinationFinalize(target))
    return bytes as Data
    #else
    return Data("\(pixels)x\(height)".utf8)
    #endif
}

private actor CDN {
    var urls = [String]()
    var limit = 1200, failure = false
    var missingSizes = Set<Int>()
    var blocked = [Int: CheckedContinuation<Void, Never>]()
    var heldSizes = Set<Int>()
    func hold(_ size: Int) { heldSizes.insert(size) }
    func release(_ size: Int) { heldSizes.remove(size); blocked.removeValue(forKey: size)?.resume() }
    func setLimit(_ size: Int) { limit = size }
    func setFailure(_ value: Bool) { failure = value }
    func setMissing(_ size: Int) { missingSizes.insert(size) }
    func get(_ url: String) async -> Data? {
        urls.append(url)
        let size = SharedArtwork.pixelHint(url) ?? 300
        if heldSizes.contains(size) { await withCheckedContinuation { blocked[size] = $0 } }
        return failure || missingSizes.contains(size) ? nil : image(min(limit, size))
    }
}

@main struct Checks {
    static func main() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        let audio = root.appendingPathComponent("audio"), cache = root.appendingPathComponent("cache")
        try FileManager.default.createDirectory(at: audio, withIntermediateDirectories: true)
        let store = OfflineArtworkStore(audioDirectories: [audio], imageDirectory: cache)
        let original = "https://lh3.googleusercontent.com/A=w88-h88-l90-rj"
        let disk = audio.appendingPathComponent("track.m4a")
        try Data("track".utf8).write(to: disk)
        func check(_ pass: Bool, _ description: String) { precondition(pass, description); print("PASS", description) }
        func size(_ data: Data?) -> Int { data.flatMap(OfflineArtworkStore.pixels) ?? 0 }
        let cdn = CDN()
        let requests = ArtworkRequests(store: store) { url, _ in await cdn.get(url) }
        let small = await requests.data(url: original, headers: [:], minimumPixels: 88)
        check(size(small) == 88, "a library row fetches its small rendition")
        await store.retain(data: small!, url: original, headers: [:], audioPath: disk.path)
        let full = await requests.data(url: original, headers: [:], minimumPixels: 1200)
        check(size(full) == 1200, "a saved 88px preview upgrades when opening full-size artwork")
        _ = await requests.data(url: original, headers: [:], minimumPixels: 256)
        _ = await requests.data(url: original, headers: [:], minimumPixels: 1200)
        check(await cdn.urls.count == 2, "list and repeated player reuse the two initially requested sizes")
        check(size(await store.cachedData(url: original, headers: [:])) == 1200, "a tiny owner cannot shadow larger disk bytes")
        let stale = await store.cache(data: image(88), url: original, headers: [:])
        check(size(stale) == 1200, "late thumbnails cannot replace a larger verified image")
        await store.retain(data: full!, url: original, headers: [:], audioPath: disk.path)
        check(size(await store.data(audioPath: disk.path)) == 1200, "the downloaded track keeps the upgrade beside the audio")

        let portraitDir = root.appendingPathComponent("profile-images")
        let portraits = OfflineArtworkStore(audioDirectories: [], imageDirectory: portraitDir, diskLimit: 4 * 1024 * 1024)
        let portraitURL = "https://example.invalid/profile"
        _ = await portraits.cache(data: image(192), url: portraitURL, headers: [:])
        let inFlight = "https://lh3.googleusercontent.com/clearing=s256"
        await cdn.hold(256)
        let pending = Task { await requests.data(url: inFlight, headers: [:], minimumPixels: 256) }
        while await cdn.blocked[256] == nil { await Task.yield() }
        await store.clearTransientImages()
        await cdn.release(256)
        _ = await pending.value
        check(await store.cachedData(url: inFlight, headers: [:]) == nil, "late request cannot recreate a cleared raw image")
        check(size(await store.data(audioPath: disk.path)) == 1200, "clearing preserves the downloaded audio's cover")
        let restoredPortraits = OfflineArtworkStore(audioDirectories: [], imageDirectory: portraitDir)
        check(size(await restoredPortraits.cachedData(url: portraitURL, headers: [:])) == 192,
              "clearing album art preserves a profile portrait across a cold offline launch")

        let limited = "https://lh3.googleusercontent.com/native=s88"
        await cdn.setLimit(300)
        let limitedResult = await requests.data(url: limited, headers: [:], minimumPixels: 1200)
        check(size(limitedResult) == 300, "a natively small source remains usable")
        let cold = OfflineArtworkStore(audioDirectories: [audio], imageDirectory: cache)
        let offline = CDN()
        await offline.setFailure(true)
        let coldRequests = ArtworkRequests(store: cold) { url, _ in await offline.get(url) }
        check(size(await coldRequests.data(url: limited, headers: [:], minimumPixels: 1200)) == 300,
              "a cold launch restores a source-limited rendition")
        check(await offline.urls.isEmpty, "source-limited images are not repeatedly requested after relaunch")
        check(await cold.cachedData(url: limited, headers: ["Authorization": "other"]) == nil,
              "another credential set cannot reuse private imagery or its quality evidence")
        let oldURL = "https://lh3.googleusercontent.com/build32=s88"
        let oldKey = "v2-" + OfflineArtworkStore.legacyKey(url: oldURL, headers: [:])
        try image(88).write(to: cache.appendingPathComponent("cover-" + oldKey))
        check(size(await cold.cachedData(url: oldURL, headers: [:])) == 88, "exact build 32 sN caches survive a cold offline launch")
        let untrusted = "https://example.test/path/w88-h88/resource"
        await cold.cache(data: image(88), url: untrusted, headers: [:])
        check(await cold.cachedData(url: untrusted.replacingOccurrences(of: "88", with: "256"), headers: [:]) == nil,
              "opaque URLs with different dimension-like path components remain distinct")

        let square = "https://lh3.googleusercontent.com/crop=w384-h384-p-rj"
        let wide = "https://lh3.googleusercontent.com/crop=w384-h216-p-rj"
        let oldCropKey = "v2-" + OfflineArtworkStore.legacyKey(url: square, headers: [:])
        let oldCropFile = cache.appendingPathComponent("cover-" + oldCropKey)
        try image(384).write(to: oldCropFile)
        check(size(await cold.cachedData(url: square, headers: [:])) == 384,
              "square build 32 disk artwork is available for a square crop offline")
        check(await cold.cachedData(url: wide, headers: [:]) == nil,
              "a cached square rendition cannot satisfy a wide crop with the same longest edge")
        let wideFetch = CDN()
        let cropRequests = ArtworkRequests(store: cold) { url, _ in
            _ = await wideFetch.get(url)
            return image(384, height: 216)
        }
        let downloadedWide = await cropRequests.data(url: wide, headers: [:], minimumPixels: 384)
        check(downloadedWide.flatMap { OfflineArtworkStore.pixels($0, matchingCrop: wide) } == 384,
              "the missing rectangular crop is fetched at its real aspect")
        check(await wideFetch.urls.count == 1, "the correct crop needs one additional request")
        try image(384, height: 216).write(to: oldCropFile)
        check(await cold.cachedData(url: square, headers: [:]) == nil, "a wide build 32 disk image cannot satisfy square artwork")
        try FileManager.default.removeItem(at: oldCropFile)
        try FileManager.default.removeItem(at: cache.appendingPathComponent("cover-" + OfflineArtworkStore.key(url: wide, headers: [:])))
        let legacyOwner = audio.appendingPathComponent("build32-crop.m4a")
        try Data("build32 audio".utf8).write(to: legacyOwner)
        await cold.retain(data: image(384, height: 216), url: wide, headers: [:], audioPath: legacyOwner.path)
        let record = legacyOwner.appendingPathExtension("artwork.json")
        var savedRecord = try JSONSerialization.jsonObject(with: Data(contentsOf: record)) as! [String: Any]
        savedRecord["key"] = oldCropKey
        try JSONSerialization.data(withJSONObject: savedRecord).write(to: record)
        let afterRelaunch = OfflineArtworkStore(audioDirectories: [audio], imageDirectory: cache)
        check(await afterRelaunch.cachedData(url: square, headers: [:]) == nil,
              "a wide audio-owned legacy sidecar also cannot satisfy square artwork")
        check(size(await afterRelaunch.cachedData(url: wide, headers: [:])) == 384,
              "verified audio-owned artwork with matching crop survives the upgrade offline")

        let transient = "https://yt3.ggpht.com/transient=s88"
        await cold.cache(data: image(88), url: transient, headers: [:])
        let miss = await coldRequests.data(url: transient, headers: [:], minimumPixels: 1200)
        check(size(miss) == 88, "a failed upgrade preserves the working preview")
        _ = await coldRequests.data(url: transient, headers: [:], minimumPixels: 1200)
        check(await offline.urls.count == 1, "repeated opens while the server fails do not resend")
        await offline.setFailure(false)
        let repaired = await coldRequests.data(url: transient, headers: [:], minimumPixels: 1200, retryAfterNetworkChange: true)
        check(size(repaired) == 1200, "network recovery can retry immediately")

        let race = "https://lh3.googleusercontent.com/race=w88-h88"
        await cdn.setLimit(1200)
        await cdn.hold(88)
        let list = Task { await requests.data(url: race, headers: [:], minimumPixels: 88) }
        for _ in 0..<1000 {
            if await cdn.blocked[88] != nil { break }
            try await Task.sleep(for: .milliseconds(2))
        }
        check(await cdn.blocked[88] != nil, "small request is outstanding")
        async let firstLarge = requests.data(url: race, headers: [:], minimumPixels: 1200)
        async let secondLarge = requests.data(url: race, headers: [:], minimumPixels: 1200)
        let results = await [firstLarge, secondLarge]
        await cdn.release(88)
        let listResult = await list.value
        check(results.allSatisfy { size($0) == 1200 } && size(listResult) == 1200,
              "concurrent full-size views and late small completion keep full resolution")
        check(await cdn.urls.filter { $0.contains("/race=") }.count == 2, "one wire request per needed size during overlap")

        let onlyOriginal = "https://lh3.googleusercontent.com/no-full-size=s88"
        await cdn.setMissing(1200)
        let preview = await requests.data(url: onlyOriginal, headers: [:], minimumPixels: 1200)
        check(size(preview) == 88, "a missing large variant falls back to the supplied catalogue URL")
        _ = await requests.data(url: onlyOriginal, headers: [:], minimumPixels: 1200)
        check(await cdn.urls.filter { $0.contains("/no-full-size=") }.count == 2,
              "the preview fallback is reused without an immediate retry")
        try await checkArtworkPaths(root: root, audio: audio, store: store, original: original)
    }

    static func checkArtworkPaths(root: URL, audio: URL, store: OfflineArtworkStore, original: String) async throws {
        let files = FileManager.default
        let unrelated = root.appendingPathComponent("other")
        let alias = root.appendingPathComponent("linked-images")
        try files.createDirectory(at: unrelated, withIntermediateDirectories: true)
        try files.createSymbolicLink(at: alias, withDestinationURL: unrelated)
        let document = unrelated.appendingPathComponent("cover-personal")
        try Data("unrelated".utf8).write(to: document)
        let linked = OfflineArtworkStore(audioDirectories: [], imageDirectory: alias)
        _ = await linked.cache(data: image(88), url: original, headers: [:])
        let contents = try files.contentsOfDirectory(atPath: unrelated.path)
        await linked.clearTransientImages()
        precondition(contents == ["cover-personal"] && files.fileExists(atPath: document.path))
        print("PASS clearing and storing artwork leave a linked cache directory untouched")

        let song = unrelated.appendingPathComponent("song.wav")
        let songLink = audio.appendingPathComponent("song-link.wav")
        try Data("audio".utf8).write(to: song)
        try files.createSymbolicLink(at: songLink, withDestinationURL: song)
        for path in [songLink.path, alias.appendingPathComponent("song.wav").path] {
            let saved = await store.retain(data: image(88), url: original, headers: [:], audioPath: path)
            precondition(saved == nil && !files.fileExists(atPath: OfflineArtworkStore.coverURL(audioPath: path).path))
        }
        print("PASS a link cannot acquire new cover sidecars for unrelated audio")

        let owner = audio.appendingPathComponent("blocked.wav")
        try Data("owned".utf8).write(to: owner)
        let cover = OfflineArtworkStore.coverURL(audioPath: owner.path)
        let previous = Data("previous".utf8)
        try previous.write(to: cover)
        try files.createDirectory(at: owner.appendingPathExtension("artwork.json"), withIntermediateDirectories: false)
        let saved = await store.retain(data: image(88), url: original, headers: [:], audioPath: owner.path)
        let preserved = try Data(contentsOf: cover)
        precondition(saved == nil && preserved == previous)
        print("PASS an unusable metadata path preserves the previous cover")
    }
}
