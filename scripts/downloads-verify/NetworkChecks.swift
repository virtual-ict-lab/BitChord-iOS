import Foundation
import CryptoKit
import BitChordShared

final class ProgressSamples: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [(Int64, Int64?)] = []
    func record(_ bytes: Int64, _ total: Int64?) { lock.withLock { values.append((bytes, total)) } }
    var last: (Int64, Int64?)? { lock.withLock { values.last } }
}

struct JournalBackend: DownloadBackend {
    let transport: FileDownloadTransport
    var restoreDelay: Duration = .zero
    func resolve(_ entry: QueueEntry, quality: String) async throws -> String { fatalError("Completed background transfer resolved again") }
    func transfer(id: String, url: String, headers: [String: String], progress: @escaping DownloadProgressHandler) async throws -> String { fatalError("Completed background transfer downloaded twice") }
    func restoreTransfer(id: String, progress: @escaping DownloadProgressHandler) async throws -> String? {
        if restoreDelay > .zero { try await Task.sleep(for: restoreDelay) }
        return try await transport.restore(id: id, progress: progress)
    }
    func hasCompletedTransfer(id: String) -> Bool { transport.hasCompleted(id: id) }
    func cancel(id: String) { transport.cancel(id: id) }
    func finish(id: String) { transport.finish(id: id) }
}

private final class StreamDone: StreamDownloadBridgeDownloadCallback {
    let handler: (String?, String?) -> Void
    init(_ handler: @escaping (String?, String?) -> Void) { self.handler = handler }
    func onResult(path: String?, message: String?) { handler(path, message) }
}
private final class StreamProgress: StreamDownloadBridgeProgressCallback {
    let handler: (Int64, Int64) -> Void
    init(_ handler: @escaping (Int64, Int64) -> Void) { self.handler = handler }
    func onProgress(received: Int64, total: Int64) { handler(received, total) }
}

enum NetworkChecks {
    @MainActor static func run(root: URL) async throws {
        func check(_ condition: Bool, _ text: String) { precondition(condition, text); print("PASS \(text)"); fflush(stdout) }
        let base = URL(string: ProcessInfo.processInfo.environment["BITCHORD_DOWNLOAD_TEST_BASE_URL"]!)!
        check(FileDownloadTransport.requiresRedirectControl(headers: ["Authorization": "fixture"]) &&
              FileDownloadTransport.requiresRedirectControl(headers: ["X-API-Key": "fixture"]) &&
              !FileDownloadTransport.requiresRedirectControl(headers: ["User-Agent": "fixture"]), "requests carrying credentials or custom headers use a session with redirect control")
        let signed = URL(string: "https://example.invalid/file?Access_Token=fixture")!
        let insecure = URL(string: "http://example.invalid/file?api%5Fkey=fixture")!
        check(FileDownloadTransport.requiresRedirectControl(url: signed, headers: [:])
              && FileDownloadTransport.permitsRequest(url: signed, headers: [:])
              && !FileDownloadTransport.permitsRequest(url: insecure, headers: [:])
              && !FileDownloadTransport.permitsRequest(url: URL(string: "http://example.invalid/")!, headers: ["Authorization": "fixture"]),
              "private download requests require a controlled session and secure transport on public hosts")
        let journal = root.appendingPathComponent("transfer-journal")
        let transport = FileDownloadTransport(directory: journal, configuration: .ephemeral)
        defer { transport.invalidate() }
        let progress = ProgressSamples()
        let path = try await transport.download(id: "full", url: base.appendingPathComponent("audio"), headers: ["X-Fixture": "preserved"], allowsCellular: true, progress: { progress.record($0, $1) })
        let expected = try Data(contentsOf: URL(fileURLWithPath: path))
        check(AudioDownloadContainer.fileExtension(at: path) == "wav" && expected.count > 500000, "ordinary 200 responses save complete audio with the actual container")
        check(progress.last?.0 == Int64(expected.count) && progress.last?.1 == Int64(expected.count), "native progress reaches the real expected byte length")
        // A rejected resume blob must be attempted at most once, even across
        // transport recreation. Seed the journal as a previous process would.
        func journalFile(_ id: String, _ ext: String) -> URL {
            let key = SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
            return journal.appendingPathComponent(key).appendingPathExtension(ext)
        }
        let wrongID = "mismatched-transfer"
        let wrongRecord = try JSONEncoder().encode(["filename": URL(fileURLWithPath: path).lastPathComponent])
        try wrongRecord.write(to: journalFile(wrongID, "json"))
        let wrong = try await transport.restore(id: wrongID, progress: { _, _ in })
        check(wrong == nil && !transport.hasCompleted(id: wrongID) && transport.hasCompleted(id: "full"),
              "a journal cannot reuse a different transfer's file")
        let shortID = "short-transfer"
        let shortFile = journalFile(shortID, "audio")
        try expected.prefix(128).write(to: shortFile)
        let shortRecord = try JSONSerialization.data(withJSONObject: ["filename": shortFile.lastPathComponent, "bytes": expected.count])
        try shortRecord.write(to: journalFile(shortID, "json"))
        check(!transport.hasCompleted(id: shortID), "journal recovery rejects a shortened audio file even with a valid header")
        try FileManager.default.removeItem(at: shortFile)
        try FileManager.default.createSymbolicLink(at: shortFile, withDestinationURL: URL(fileURLWithPath: path))
        check(!transport.hasCompleted(id: shortID), "journal recovery refuses symbolic links to completed files")
        let authenticated = journal.appendingPathComponent("authenticated")
        try FileManager.default.createDirectory(at: authenticated, withIntermediateDirectories: true)
        let oldResume = authenticated.appendingPathComponent(journalFile("private", "resume").lastPathComponent)
        try Data("previous resume blob".utf8).write(to: oldResume)
        let privateTransport = FileDownloadTransport(directory: authenticated, configuration: .ephemeral, persistResumeData: false, legacyTransfers: transport)
        defer { privateTransport.invalidate() }
        check(!FileManager.default.fileExists(atPath: oldResume.path), "authenticated transfers discard old resume blobs at startup")
        let priorPublicResume = journalFile("private", "resume")
        let unrelated = journalFile("unrelated", "resume")
        let unrelatedBytes = Data("another transfer".utf8)
        try unrelatedBytes.write(to: unrelated)
        try Data("previous public journal entry".utf8).write(to: priorPublicResume)
        let authorizedURL = base.appendingPathComponent("audio").appending(queryItems: [URLQueryItem(name: "token", value: "fixture")])
        _ = try await privateTransport.download(id: "private", url: authorizedURL, headers: [:], allowsCellular: true, progress: { _, _ in })
        let preserved = try Data(contentsOf: unrelated)
        check(!FileManager.default.fileExists(atPath: priorPublicResume.path) && preserved == unrelatedBytes && transport.hasCompleted(id: "full"),
              "authenticated retries purge only a matching idle legacy resume blob in the public journal")
        let resumeID = "invalid-resume"
        let resumeURL = base.appendingPathComponent("audio")
        var resumeRequest = URLRequest(url: resumeURL)
        resumeRequest.allowsCellularAccess = true
        let signature = FileDownloadTransport.requestDigest(resumeRequest)
        resumeRequest.allowsCellularAccess = false
        check(signature != FileDownloadTransport.requestDigest(resumeRequest), "a Wi-Fi-only retry cannot reuse a cellular-enabled resume request")
        let callbackSession = URLSession(configuration: .ephemeral)
        defer { callbackSession.invalidateAndCancel() }
        let callbackID = "late-resume"
        try signature.write(to: journalFile(callbackID, "request"), atomically: true, encoding: .utf8)
        func deliverResume(from url: URL) {
            // Produce a cancellation callback without starting a network request.
            var request = URLRequest(url: url)
            request.allowsCellularAccess = true
            let task = callbackSession.downloadTask(with: request)
            task.taskDescription = callbackID
            let error = NSError(domain: NSURLErrorDomain, code: URLError.cancelled.rawValue,
                                userInfo: ["NSURLSessionDownloadTaskResumeData": Data([1, 2, 3])])
            transport.urlSession(callbackSession, task: task, didCompleteWithError: error)
            task.cancel()
        }
        deliverResume(from: base.appendingPathComponent("previous"))
        check(!FileManager.default.fileExists(atPath: journalFile(callbackID, "resume").path),
              "a late cancellation cannot attach obsolete resume bytes to a newer request")
        deliverResume(from: resumeURL)
        check(FileManager.default.fileExists(atPath: journalFile(callbackID, "resume").path),
              "a matching cancellation still saves resume data")
        try signature.write(to: journalFile(resumeID, "request"), atomically: true, encoding: .utf8)
        try Data("not valid URLSession resume data".utf8).write(to: journalFile(resumeID, "resume"))
        do {
            _ = try await transport.download(id: resumeID, url: resumeURL, headers: [:], allowsCellular: true, progress: { _, _ in })
        } catch {
            // URLSession rejects malformed resume data; the next attempt must
            // start from the supplied URL instead of replaying this blob.
        }
        check(!FileManager.default.fileExists(atPath: journalFile(resumeID, "resume").path), "invalid resume data is consumed instead of poisoning every retry")
        let resumedTransport = FileDownloadTransport(directory: journal, configuration: .ephemeral)
        defer { resumedTransport.invalidate() }
        let recoveredResume = try await resumedTransport.download(id: resumeID, url: resumeURL, headers: [:], allowsCellular: true, progress: { _, _ in })
        check(try Data(contentsOf: URL(fileURLWithPath: recoveredResume)) == expected, "retry after invalid resume data succeeds after transport recreation")

        let changedID = "changed-resume-request"
        try "previous-request".write(to: journalFile(changedID, "request"), atomically: true, encoding: .utf8)
        try Data("stale resume data".utf8).write(to: journalFile(changedID, "resume"))
        let changed = try await transport.download(id: changedID, url: resumeURL, headers: [:], allowsCellular: true, progress: { _, _ in })
        check(try Data(contentsOf: URL(fileURLWithPath: changed)) == expected &&
              !FileManager.default.fileExists(atPath: journalFile(changedID, "resume").path), "a changed request discards stale resume data rather than relabeling it")

        let unknown = try await transport.download(id: "unknown", url: base.appendingPathComponent("unknown-length"), headers: [:], allowsCellular: true, progress: { _, _ in })
        check(try Data(contentsOf: URL(fileURLWithPath: unknown)) == expected, "a response without Content-Length saves the complete recording")
        do {
            _ = try await transport.download(id: "partial-identity", url: base.appendingPathComponent("partial-identity"),
                                             headers: [:], allowsCellular: true, progress: { _, _ in })
            preconditionFailure("A partial response was saved as a full recording")
        } catch { check(!transport.hasCompleted(id: "partial-identity"), "identity encoding cannot hide an incomplete Content-Range") }
        let redirected = try await transport.download(id: "redirect", url: base.appendingPathComponent("redirect"), headers: ["Authorization": "fixture-only"], allowsCellular: true, progress: { _, _ in })
        check(try Data(contentsOf: URL(fileURLWithPath: redirected)) == expected, "same-origin redirects retain a working download")
        do {
            _ = try await transport.download(id: "credential-boundary", url: base.appendingPathComponent("redirect-cross-origin"), headers: ["Authorization": "fixture-only"], allowsCellular: true, progress: { _, _ in })
            preconditionFailure("An authenticated redirect crossed origins")
        } catch { check(!transport.hasCompleted(id: "credential-boundary"), "authenticated cross-origin redirects are rejected") }
        do {
            _ = try await transport.download(id: "custom-credential-boundary", url: base.appendingPathComponent("redirect-cross-origin"), headers: ["X-API-Key": "fixture-only"], allowsCellular: true, progress: { _, _ in })
            preconditionFailure("A custom credential crossed origins")
        } catch { check(!transport.hasCompleted(id: "custom-credential-boundary"), "custom authentication headers cannot cross redirect origins") }
        do {
            _ = try await transport.download(id: "playlist", url: base.appendingPathComponent("playlist"), headers: [:], allowsCellular: true, progress: { _, _ in })
            preconditionFailure("A playlist was published as audio")
        } catch { check(!transport.hasCompleted(id: "playlist"), "playlist bodies cannot become successful audio downloads") }
        do {
            let recovered = try await transport.download(id: "drop", url: base.appendingPathComponent("drop"), headers: [:], allowsCellular: true, progress: { _, _ in })
            check(try Data(contentsOf: URL(fileURLWithPath: recovered)) == expected, "URLSession recovered the interrupted response without truncation")
        } catch { check(!transport.hasCompleted(id: "drop"), "dropped connections do not publish truncated audio") }
        let retried = try await transport.download(id: "drop", url: base.appendingPathComponent("drop"), headers: [:], allowsCellular: true, progress: { _, _ in })
        check(try Data(contentsOf: URL(fileURLWithPath: retried)) == expected, "retry after a dropped connection preserves exact recording bytes")
        let cancelling = Task { try await transport.download(id: "cancelled", url: base.appendingPathComponent("slow"), headers: [:], allowsCellular: true, progress: { _, _ in }) }
        try await Task.sleep(for: .milliseconds(100))
        transport.cancel(id: "cancelled"); cancelling.cancel()
        do { _ = try await cancelling.value; preconditionFailure("Cancelled transfer completed") } catch {}
        try await Task.sleep(for: .milliseconds(100))
        check(!transport.hasCompleted(id: "cancelled"), "cancellation settles the waiter without publishing an asset")

        let firstBytes = ProgressSamples()
        func direct(_ endpoint: String) async throws -> String {
            try await withCheckedThrowingContinuation { continuation in
                StreamDownloadBridge.shared.streamSourceRequest(requestId: endpoint, url: base.appendingPathComponent(endpoint).absoluteString, headers: [:],
                    ready: StreamDone { path, _ in
                        if let path { firstBytes.record(((try? FileManager.default.attributesOfItem(atPath: path)[.size]) as? NSNumber)?.int64Value ?? 0, Int64(expected.count)) }
                    }, done: StreamDone { path, message in
                        if let path { continuation.resume(returning: path) }
                        else { continuation.resume(throwing: NSError(domain: "Stream fixture", code: 1, userInfo: [NSLocalizedDescriptionKey: message ?? "Failed"])) }
                    })
            }
        }
        let streamed = try await direct("slow")
        check(try Data(contentsOf: URL(fileURLWithPath: streamed)) == expected && (firstBytes.last?.0 ?? Int64.max) < Int64(expected.count), "ordinary-source playback starts on a bounded opening while the same GET fills its cache")
        let resumed = try await direct("direct-drop")
        check(try Data(contentsOf: URL(fileURLWithPath: resumed)) == expected, "direct-source streaming resumes a dropped connection at the validated byte offset")
        let rangedProgress = ProgressSamples()
        let rangeURL = base.appendingPathComponent("ranges").absoluteString + "?clen=\(expected.count)"
        let ranged: String = try await withCheckedThrowingContinuation { continuation in
            StreamDownloadBridge.shared.downloadWithProgress(downloadId: "ranged-fixture", url: rangeURL, headers: [:],
                progress: StreamProgress { bytes, total in
                    rangedProgress.record(bytes, total)
                    if bytes == 128 * 1024 {
                        StreamDownloadBridge.shared.networkStatus(available: false)
                        Task { try? await Task.sleep(for: .milliseconds(150)); StreamDownloadBridge.shared.networkStatus(available: true) }
                    }
                }, callback: StreamDone { path, message in
                    if let path { continuation.resume(returning: path) }
                    else { continuation.resume(throwing: NSError(domain: "Range fixture", code: 1, userInfo: [NSLocalizedDescriptionKey: message ?? "Failed"])) }
                })
        }
        check(try Data(contentsOf: URL(fileURLWithPath: ranged)) == expected && rangedProgress.last?.0 == Int64(expected.count), "ranged audio survives an outage and a 503 without restarting or changing bytes")
        for temporary in [streamed, resumed, ranged] { for suffix in ["", ".len", ".grow", ".complete", ".failed"] { try? FileManager.default.removeItem(atPath: temporary + suffix) } }

        let cache = StreamFileCache(directory: root.appendingPathComponent("audio-cache"))
        do {
            let settings = PlatformSettings.shared
            let convert = settings.getBoolean(key: "convert_video_to_audio", default: true)
            let preferMusic = settings.getBoolean(key: "prefer_music_only", default: false)
            defer {
                settings.putBoolean(key: "convert_video_to_audio", value: convert)
                settings.putBoolean(key: "prefer_music_only", value: preferMusic)
            }
            settings.putBoolean(key: "prefer_music_only", value: true)
            settings.putBoolean(key: "convert_video_to_audio", value: true)
            let musicOnly = StreamFileCache.qualityIdentity
            settings.putBoolean(key: "convert_video_to_audio", value: false)
            check(!StreamFileCache.compatiblePlaybackIdentity(musicOnly, StreamFileCache.qualityIdentity),
                  "turning off video conversion also invalidates music-only cache variants")
        }
        let local = root.appendingPathComponent("local.wav")
        try expected.write(to: local)
        let personal = local.appendingPathExtension("loudness.json")
        let personalData = Data("user-supplied loudness metadata".utf8)
        try personalData.write(to: personal)
        await cache.storeMeasurement(LoudnessMeasurement(trackLufs: -12, albumLufs: nil, truePeakDbtp: nil), at: local.path)
        let savedMeasurement = await cache.measuredLoudness(at: local.path)
        check(try Data(contentsOf: personal) == personalData && savedMeasurement?.trackLufs == -12,
              "derived measurements never overwrite sidecars in the user's library")
        await cache.clear()
        let removedMeasurement = await cache.measuredLoudness(at: local.path)
        check(try Data(contentsOf: personal) == personalData && removedMeasurement == nil,
              "clearing the audio cache also clears private analysis data and preserves local files")
        let parts = StreamFileCache.qualityIdentity.split(separator: "|").map(String.init)
        let oldIdentity = (parts.first == "HIGH" ? "LOSSLESS" : "HIGH") + "|HIGH|" + (parts.last ?? "false")
        await cache.store("cached", path: path, codec: "PCM", kbps: 1411, quality: oldIdentity, youtubeVideoId: "cached")
        let strict = await cache.path(for: "cached", allowGrowing: false)
        let fallback = await cache.path(for: "cached", allowGrowing: false, allowQualityFallback: true)
        check(strict == nil && fallback != nil, "cache playback survives changed network quality settings")
        check(!StreamFileCache.compatiblePlaybackIdentity("HIGH|HIGH|false", "HIGH|HIGH|true"), "cache fallback still honors the music-only recording preference")
        let cachedURL = URL(fileURLWithPath: fallback!)
        var corrupt = expected; corrupt[100] ^= 1
        let fixed = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: fixed], ofItemAtPath: cachedURL.path)
        guard let selectedCache = await cache.completedDownload(videoId: "cached", requireLossless: true, minimumKbps: 128)
        else { preconditionFailure("A complete lossless cache entry must be reusable") }
        let adopted = root.appendingPathComponent("adopted.wav")
        try await cache.copyCompletedDownload(selectedCache, to: adopted)
        check(try Data(contentsOf: adopted) == expected, "a download adopts the verified cache bytes")
        try FileManager.default.removeItem(at: adopted)
        try corrupt.write(to: cachedURL, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: fixed], ofItemAtPath: cachedURL.path)
        do {
            try await cache.copyCompletedDownload(selectedCache, to: adopted)
            preconditionFailure("A waiting download adopted replacement bytes")
        } catch {
            check(!FileManager.default.fileExists(atPath: adopted.path), "a changed cache file cannot be imported after a download waits")
        }
        let invalid = await cache.path(for: "cached", allowGrowing: false, allowQualityFallback: true)
        check(invalid == nil, "same-size cache replacements with a preserved modification date fail integrity validation")
        try Data().write(to: URL(fileURLWithPath: path + ".failed"))
        await cache.store("failed", path: path, codec: "PCM")
        let failedCache = await cache.path(for: "failed", allowGrowing: false, allowQualityFallback: true)
        check(failedCache == nil, "failed streams cannot become completed cache entries")
        try FileManager.default.removeItem(atPath: path + ".failed")
        try Data().write(to: URL(fileURLWithPath: path + ".playback-cancelled"))
        await cache.store("cancelled", path: path, codec: "PCM")
        let cancelledCache = await cache.path(for: "cancelled", allowGrowing: false)
        check(cancelledCache == nil, "cancelled streams cannot become completed cache entries")
        try FileManager.default.removeItem(atPath: path + ".playback-cancelled")
        let growing = root.appendingPathComponent("newer-transfer.wav")
        try expected.write(to: growing)
        await cache.noteGrowing(videoId: "overlap", path: growing.path)
        await cache.store("overlap", path: path, codec: "PCM")
        let newer = await cache.path(for: "overlap")
        check(newer == growing.path, "a late completion cannot detach a newer growing stream for the same song")
        await cache.store("source:one", path: path, codec: "PCM")
        let firstPath = await cache.path(for: "source:one")
        let current = URL(fileURLWithPath: firstPath!)
        let legacy = current.deletingLastPathComponent().appendingPathComponent("source_one").appendingPathExtension(current.pathExtension)
        if current != legacy {
            try FileManager.default.moveItem(at: current, to: legacy)
            try FileManager.default.moveItem(at: current.appendingPathExtension("json"), to: legacy.appendingPathExtension("json"))
        }
        await cache.store("source_one", path: path, codec: "PCM")
        let prior = await cache.path(for: "source:one")
        let distinct = await cache.path(for: "source_one")
        check(prior == legacy.path && distinct != nil && prior != distinct, "two distinct recordings coexist with a legacy sanitized filename")
        await cache.remove("source_one")
        let otherRecording = await cache.path(for: "source:one")
        check(otherRecording != nil, "removing a similarly named recording preserves a distinct cache identity")
        let longID = String(repeating: "long", count: 120)
        await cache.store(longID, path: path, codec: "PCM")
        let longRecording = await cache.path(for: longID)
        check(longRecording != nil, "long provider identities use bounded cache filenames")
        await cache.store("selected-id", path: path, codec: "PCM", youtubeVideoId: "alternate-id")
        let listed = await cache.entries()
        check(listed.contains { $0.videoId == "selected-id" }, "cache management uses the same song id as lookup and removal")
        await cache.trim(limitBytes: 0)
        check(!FileManager.default.fileExists(atPath: cachedURL.path) && !FileManager.default.fileExists(atPath: cachedURL.path + ".json"), "cache eviction removes audio and its manifest together")
        await cache.store("logical-track#prepared-fixture", path: path, codec: "PCM")
        let unverifiedAlias = await cache.path(for: "logical-track", allowQualityFallback: true)
        check(unverifiedAlias == nil, "an unverified alternative cannot poison the song's playback cache")
        try Data().write(to: URL(fileURLWithPath: path + ".playback-cancelled"))
        await cache.markRecordingVerified(mediaID: "logical-track", cacheKey: "logical-track#prepared-fixture", sourcePath: path)
        try FileManager.default.removeItem(atPath: path + ".playback-cancelled")
        let cancelledAlias = await cache.path(for: "logical-track")
        check(cancelledAlias == nil, "a cancelled verification cannot promote a substitute recording")
        let earlier = root.appendingPathComponent("previous-rendition.m4a")
        try corrupt.write(to: earlier)
        await cache.store("logical-track#prepared-fixture", path: earlier.path, codec: "AAC")
        await cache.markRecordingVerified(mediaID: "logical-track", cacheKey: "logical-track#prepared-fixture", sourcePath: path)
        let alias = await cache.path(for: "logical-track", allowQualityFallback: true)
        let originalOnly = await cache.path(for: "logical-track", allowQualityFallback: true, onlyOriginal: true)
        check(alias != nil && originalOnly == nil, "preferred-source cache is reusable by song identity without pretending to be the original YouTube upload")
        let coldCache = StreamFileCache(directory: root.appendingPathComponent("audio-cache"))
        let coldAlias = await coldCache.path(for: "logical-track", allowQualityFallback: true)
        check(coldAlias != nil, "preferred-source cache survives process restart")
        let changedSource = root.appendingPathComponent("changed-source.wav")
        try corrupt.write(to: changedSource)
        await coldCache.store("logical-track#prepared-fixture", path: changedSource.path, codec: "PCM")
        let replacedAlias = await coldCache.path(for: "logical-track", allowQualityFallback: true)
        check(replacedAlias == nil, "overwriting a verified cache key cannot inherit trust for different audio bytes")
        check(try Data(contentsOf: URL(fileURLWithPath: coldAlias!)) == corrupt, "a replacement cache file contains the new bytes")
        await coldCache.remove("logical-track")
        let deletedAlias = await coldCache.path(for: "logical-track", allowQualityFallback: true)
        check(deletedAlias == nil, "removing a cached song removes its preferred rendition too")

        let restored = FileDownloadTransport(directory: journal, configuration: .ephemeral)
        defer { restored.invalidate() }
        let entry = QueueEntry.youtube(videoId: "background-restored", title: "Background fixture", artist: "Validation")
        let downloadRoot = root.appendingPathComponent("background-store")
        try FileManager.default.createDirectory(at: downloadRoot, withIntermediateDirectories: true)
        let quality = PlatformSettings.shared.getString(key: "download_quality", default: "LOSSLESS")
        let request = DownloadStore.digest(entry.source + "|" + entry.id + "|" + quality)
        var fixture = FixtureIndex()
        var job = DownloadStore.Job(id: request, runID: "full", title: entry.title, status: .running, entry: entry, quality: quality)
        job.resolved = .init(url: "", provider: "fixture", recordingIdentity: entry.id, codec: "PCM", kbps: 1411, lossless: true)
        fixture.jobs = [job]
        fixture.owners["single:" + request] = .init(id: "single:" + request, accountId: "", title: entry.title, requests: [request])
        try JSONEncoder().encode(fixture).write(to: downloadRoot.appendingPathComponent("index.json"))
        NetworkQuality.shared.connected = false
        let store = DownloadStore(directory: downloadRoot, backend: JournalBackend(transport: restored))
        await store.waitUntilReady()
        for _ in 0..<100 { if store.jobs.first?.status == .done { break }; try await Task.sleep(for: .milliseconds(20)) }
        await store.waitForRefresh()
        check(store.jobs.first?.status == .done && store.items.count == 1 && store.isDownloaded(entry), "relaunch imports background downloads into Downloads without internet or a second resolve")
        let movedRoot = root.appendingPathComponent("moved-container")
        try FileManager.default.copyItem(at: downloadRoot, to: movedRoot)
        let movedStore = DownloadStore(directory: movedRoot, backend: JournalBackend(transport: restored))
        await movedStore.waitUntilReady()
        let movedAsset = movedStore.asset(for: entry)
        check(movedAsset?.path.hasPrefix(movedRoot.path + "/audio/") == true, "saved downloads rebase safely when iOS changes the app container path")
        NetworkQuality.shared.connected = true
        _ = try await restored.download(id: "metered", url: base.appendingPathComponent("audio"), headers: [:],
                                       allowsCellular: false, progress: { _, _ in })
        let meteredRoot = root.appendingPathComponent("metered-store")
        try FileManager.default.createDirectory(at: meteredRoot, withIntermediateDirectories: true)
        fixture.jobs[0].runID = "metered"
        try JSONEncoder().encode(fixture).write(to: meteredRoot.appendingPathComponent("index.json"))
        let previousWifi = PlatformSettings.shared.getBoolean(key: "wifi_only_downloads", default: true)
        PlatformSettings.shared.putBoolean(key: "wifi_only_downloads", value: true)
        NetworkQuality.shared.metered = true
        defer {
            PlatformSettings.shared.putBoolean(key: "wifi_only_downloads", value: previousWifi)
            NetworkQuality.shared.metered = false
        }
        let metered = DownloadStore(directory: meteredRoot, backend: JournalBackend(transport: restored, restoreDelay: .milliseconds(120)))
        await metered.waitUntilReady()
        for _ in 0..<100 {
            if metered.isDownloaded(entry) { break }
            metered.networkPolicyChanged()
            try await Task.sleep(for: .milliseconds(10))
        }
        check(metered.isDownloaded(entry), "metered policy ticks let already downloaded bytes finish local verification")
    }
}
