import AVFoundation
import Foundation
import UniformTypeIdentifiers

/// Feeds the picture player a googlevideo rendition in bounded byte ranges.
///
/// AVFoundation asks the CDN for open-ended ranges (`bytes=N-`), which
/// googlevideo slows to playback speed: a 1080p picture took about 20 s to
/// become ready, and once playing it ran short of frames and held one still
/// while its clock went on. Bounded 1 MiB ranges arrive at line rate (the
/// engine's `fetch_loop` and the aligner fetch the same way). The asset is
/// opened under a private scheme so every request comes here instead.
final class ChunkedVideoLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    static let scheme = "bitchord-chunked"
    /// The playlist `VideoSegmentIndex` builds, served from here.
    static let hlsScheme = "bitchord-hls"
    static let playlistURL = URL(string: "\(hlsScheme)://picture/playlist.m3u8")!
    private static let chunkBytes: Int64 = 1 << 20
    private static let parallel: Int64 = 4

    let queue = DispatchQueue(label: "app.bitchord.video-loader")
    private let source: URL
    private let headers: [String: String]
    private let lock = NSLock()
    private let entityTag = VideoRangeDelivery.EntityTag()
    private var totalLength: Int64?
    /// Touched only on `queue`, where AVFoundation calls the delegate.
    private var tasks: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var invalidated = false

    init(source: URL, headers: [String: String]) {
        self.source = source
        self.headers = headers
    }

    deinit {
        tasks.values.forEach { $0.cancel() }
    }

    /// An active serve() retains this loader. Do not wait for deinit to
    /// interrupt it when a surface closes or the next item takes over.
    func cancelAll() {
        queue.async { [self] in
            invalidated = true
            tasks.values.forEach { $0.cancel() }
            tasks.removeAll()
        }
    }

    /// The source's URL under the private scheme, for `AVURLAsset`.
    var assetURL: URL? {
        var components = URLComponents(url: source, resolvingAgainstBaseURL: false)
        components?.scheme = Self.scheme
        return components?.url
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        guard !invalidated else { return false }
        let id = ObjectIdentifier(loadingRequest)
        let request = UncheckedRequest(value: loadingRequest)
        tasks[id] = Task { [weak self] in
            await self?.serve(request.value)
            self?.queue.async { [weak self] in self?.tasks[id] = nil }
        }
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, didCancel loadingRequest: AVAssetResourceLoadingRequest) {
        tasks.removeValue(forKey: ObjectIdentifier(loadingRequest))?.cancel()
    }

    private func serve(_ request: AVAssetResourceLoadingRequest) async {
        if request.request.url?.scheme == Self.hlsScheme {
            await servePlaylist(request)
            return
        }
        do {
            let total = try await length()
            try Task.checkCancellation()
            if let info = request.contentInformationRequest {
                info.contentType = UTType.mpeg4Movie.identifier
                info.contentLength = total
                info.isByteRangeAccessSupported = true
            }
            if let data = request.dataRequest {
                let started = Date()
                let first = data.currentOffset
                var offset = first
                let end: Int64
                if data.requestsAllDataToEndOfResource {
                    end = total
                } else {
                    guard let requestedEnd = VideoSegmentIndex.rangeEnd(start: data.requestedOffset, count: Int64(data.requestedLength))
                    else { throw URLError(.badServerResponse) }
                    end = min(total, requestedEnd)
                }
                // Logged on the way out, cancelled or not: how fast the picture fills is
                // the one number that says why it took long to show.
                defer {
                    if offset - first >= Self.chunkBytes {
                        PlaybackDebugLog.shared.record(String(
                            format: "video load: %.1f MB from %.1f MB in %.1fs (of %.1f MB)",
                            Double(offset - first) / 1_048_576, Double(first) / 1_048_576,
                            Date().timeIntervalSince(started), Double(total) / 1_048_576
                        ))
                    }
                }
                // A few ranges in flight at once, answered in order: one range
                // at a time leaves most of the line idle between round trips.
                try await VideoRangeDelivery.stream(from: offset, to: end,
                    chunkBytes: Self.chunkBytes, parallel: Int(Self.parallel),
                    fetch: { try await self.get(from: $0, through: $1, expectedTotal: total).bytes },
                    receive: { bytes in
                        data.respond(with: bytes)
                        offset += Int64(bytes.count)
                    })
            }
            if !Task.isCancelled { request.finishLoading() }
        } catch is CancellationError {
            // AVFoundation cancelled it; nothing to answer.
        } catch {
            if !Task.isCancelled { request.finishLoading(with: error) }
        }
    }

    /// The head of the file, read until its segment index is complete, as
    /// an HLS playlist whose segments AVFoundation fetches itself: each is a
    /// bounded range, which googlevideo serves at line rate.
    private func servePlaylist(_ request: AVAssetResourceLoadingRequest) async {
        let started = Date()
        do {
            let index = try await VideoIndexCache.shared.index(source: source, headers: headers)
            try Task.checkCancellation()
            // Each segment repeats the signed URL, which can be much larger
            // than its twelve-byte sidx entry. Fall back to MP4 on excess.
            guard source.absoluteString.utf8.count + 128 <= (16 << 20) / (index.segments.count + 1)
            else { throw URLError(.dataLengthExceedsMaximum) }
            let playlist = Data(index.playlist(url: source.absoluteString).utf8)
            if let info = request.contentInformationRequest {
                info.contentType = "public.m3u-playlist"
                info.contentLength = Int64(playlist.count)
                info.isByteRangeAccessSupported = true
            }
            if let data = request.dataRequest {
                let end = data.requestsAllDataToEndOfResource ? Int64(playlist.count)
                    : VideoSegmentIndex.rangeEnd(start: data.requestedOffset, count: Int64(data.requestedLength))
                guard let end, data.currentOffset >= 0, data.currentOffset <= min(end, Int64(playlist.count))
                else { throw URLError(.badServerResponse) }
                let range = Int(data.currentOffset)..<min(Int(end), playlist.count)
                if !range.isEmpty { data.respond(with: playlist.subdata(in: range)) }
            }
            request.finishLoading()
            PlaybackDebugLog.shared.record(String(
                format: "video load: playlist of %d segments (init %d KB) in %.1fs",
                index.segments.count, Int(index.initEnd / 1024), Date().timeIntervalSince(started)
            ))
        } catch {
            PlaybackDebugLog.shared.record("video load: no playlist, code=\((error as NSError).code)")
            if !Task.isCancelled { request.finishLoading(with: error) }
        }
    }

    /// The rendition's size, from the first range's `Content-Range` total.
    private func length() async throws -> Int64 {
        if let known = lock.withLock({ totalLength }) { return known }
        let total = try await get(from: 0, through: 0, expectedTotal: nil).total
        return try lock.withLock {
            if let known = totalLength, known != total { throw URLError(.badServerResponse) }
            totalLength = total
            return total
        }
    }

    private func get(from start: Int64, through end: Int64, expectedTotal: Int64?) async throws -> (bytes: Data, total: Int64) {
        var request = URLRequest(url: source, timeoutInterval: 20)
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        request.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
        let count = Int(end - start + 1)
        let (data, response) = try await VideoRangeDelivery.fetch(request, limit: count)
        guard let http = response as? HTTPURLResponse, http.statusCode == 206, data.count == count,
              let range = VideoRangeDelivery.contentRange(http.value(forHTTPHeaderField: "Content-Range")),
              range.start == start, range.end == end, let total = range.total,
              expectedTotal == nil || expectedTotal == total else {
            throw URLError(.badServerResponse)
        }
        try entityTag.check(http)
        return (data, total)
    }
}

/// AVFoundation's loading requests are not marked Sendable; each is answered
/// by exactly one task.
private struct UncheckedRequest: @unchecked Sendable {
    let value: AVAssetResourceLoadingRequest
}
