import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum VideoAudioDownloader {
    typealias Fetch = @Sendable (URLRequest) async throws -> (Data, URLResponse)
    private static let maximumBytes: Int64 = 256 * 1024 * 1024

    static func download(
        source: URL, headers: [String: String], to destination: URL,
        fetch: Fetch? = nil
    ) async throws {
        let chunk: Int64 = 1 << 20
        let entityTag = VideoRangeDelivery.EntityTag()
        @Sendable func request(_ start: Int64, _ end: Int64) async throws -> (Data, HTTPURLResponse) {
            try Task.checkCancellation()
            var request = URLRequest(url: source, timeoutInterval: 20)
            request.httpShouldHandleCookies = false
            headers.forEach { request.setValue($0.value, forHTTPHeaderField: $0.key) }
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            request.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
            let limit = Int(start == 0 ? maximumBytes : chunk)
            let (data, response): (Data, URLResponse)
            if let fetch { (data, response) = try await fetch(request) }
            else { (data, response) = try await VideoRangeDelivery.fetch(request, limit: limit) }
            guard data.count <= limit else { throw URLError(.dataLengthExceedsMaximum) }
            guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            if http.statusCode == 206 {
                guard let range = VideoRangeDelivery.contentRange(http.value(forHTTPHeaderField: "Content-Range")),
                      range.start == start, range.end <= end, range.end - start + 1 == Int64(data.count),
                      (range.total ?? (range.end + 1)) <= maximumBytes else { throw URLError(.badServerResponse) }
                try entityTag.check(http)
            }
            return (data, http)
        }
        // Cancelled and replacement requests may briefly overlap.
        let partial = destination.appendingPathExtension(UUID().uuidString + ".part")
        let files = FileManager.default
        guard files.createFile(atPath: partial.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        defer { try? files.removeItem(at: partial) }
        let file = try FileHandle(forWritingTo: partial)
        defer { try? file.close() }
        let (first, response) = try await request(0, chunk - 1)
        guard response.statusCode == 206 || VideoRangeDelivery.isCompleteBody(response, count: first.count)
        else { throw URLError(.badServerResponse) }
        try file.write(contentsOf: first)
        if response.statusCode == 206 {
            let total = VideoRangeDelivery.contentRange(response.value(forHTTPHeaderField: "Content-Range"))?.total
            if let total {
                guard total >= Int64(first.count), Int64(first.count) == min(total, chunk) else { throw URLError(.badServerResponse) }
                try await VideoRangeDelivery.stream(from: Int64(first.count), to: total, chunkBytes: chunk, parallel: 2,
                    fetch: { start, end in
                        let (bytes, http) = try await request(start, end)
                        guard http.statusCode == 206,
                              VideoRangeDelivery.contentRange(http.value(forHTTPHeaderField: "Content-Range"))?.total == total
                        else { throw URLError(.badServerResponse) }
                        return bytes
                    }, receive: { try file.write(contentsOf: $0) })
            } else {
                // Retain the sequential EOF fallback for servers without a
                // total size. Never concatenate a full-body 200 after a range.
                var offset = Int64(first.count)
                var knownTotal: Int64?
                var count = first.count
                while count == Int(chunk), knownTotal != offset {
                    guard offset < maximumBytes else { throw URLError(.dataLengthExceedsMaximum) }
                    let end = min(offset + chunk, knownTotal ?? maximumBytes)
                    let (bytes, http) = try await request(offset, end - 1)
                    let field = http.value(forHTTPHeaderField: "Content-Range")
                    if http.statusCode == 416, knownTotal == nil,
                       VideoRangeDelivery.confirmsEnd(field, at: offset) { break }
                    guard http.statusCode == 206, let range = VideoRangeDelivery.contentRange(field)
                    else { throw URLError(.badServerResponse) }
                    if let total = range.total {
                        guard knownTotal == nil || knownTotal == total else { throw URLError(.badServerResponse) }
                        knownTotal = total
                    }
                    if let knownTotal, range.end + 1 != min(end, knownTotal) { throw URLError(.badServerResponse) }
                    try file.write(contentsOf: bytes)
                    offset += Int64(bytes.count); count = bytes.count
                }
            }
        }
        try Task.checkCancellation()
        try file.close()
        guard rename(partial.path, destination.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}
