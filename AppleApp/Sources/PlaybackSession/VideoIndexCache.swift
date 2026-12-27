import Foundation
import CryptoKit

/// A small cache of MP4 segment indexes, not video frames or entire movies.
/// Shares startup probes between next-track preparation and the resource loader.
actor VideoIndexCache {
    static let shared = VideoIndexCache()
    typealias Fetch = @Sendable (URLRequest) async throws -> (Data, URLResponse)
    private struct Entry { let index: VideoSegmentIndex; let saved: Date }
    private struct Flight {
        let id: UUID
        let task: Task<Void, Never>
        var waiters: [UUID: CheckedContinuation<VideoSegmentIndex, Error>]
    }
    private var entries: [String: Entry] = [:]
    private var flights: [String: Flight] = [:]
    private let fetch: Fetch

    init(fetch: @escaping Fetch = { try await VideoRangeDelivery.fetch($0, limit: 1 << 20) }) { self.fetch = fetch }

    func index(source: URL, headers: [String: String]) async throws -> VideoSegmentIndex {
        try Task.checkCancellation()
        guard VideoRangeDelivery.allowsSource(source) else { throw URLError(.badURL) }
        let identity = source.absoluteString + headers.sorted { $0.key < $1.key }
            .map { "\u{0}\($0.key):\($0.value)" }.joined()
        let key = SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
        if let hit = entries[key], Date().timeIntervalSince(hit.saved) < 120 { return hit.index }
        let waiter = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if flights[key] != nil {
                    flights[key]?.waiters[waiter] = continuation
                    return
                }
                guard flights.count < 4 else {
                    continuation.resume(throwing: URLError(.resourceUnavailable))
                    return
                }
                let id = UUID()
                let task = Task {
                    let result: Result<VideoSegmentIndex, Error>
                    do { result = .success(try await load(source: source, headers: headers)) }
                    catch { result = .failure(error) }
                    finish(key: key, id: id, result: result)
                }
                flights[key] = Flight(id: id, task: task, waiters: [waiter: continuation])
            }
        } onCancel: {
            Task { await self.cancel(key: key, waiter: waiter) }
        }
    }

    private func cancel(key: String, waiter: UUID) {
        guard let continuation = flights[key]?.waiters.removeValue(forKey: waiter) else { return }
        if flights[key]?.waiters.isEmpty == true { flights.removeValue(forKey: key)?.task.cancel() }
        continuation.resume(throwing: CancellationError())
    }

    private func finish(key: String, id: UUID, result: Result<VideoSegmentIndex, Error>) {
        guard let flight = flights[key], flight.id == id else { return }
        flights[key] = nil
        if case .success(let index) = result {
            entries = entries.filter { Date().timeIntervalSince($0.value.saved) < 120 }
            if entries.count >= 4, let oldest = entries.min(by: { $0.value.saved < $1.value.saved })?.key { entries[oldest] = nil }
            entries[key] = Entry(index: index, saved: Date())
        }
        for continuation in flight.waiters.values { continuation.resume(with: result) }
    }

    private func load(source: URL, headers: [String: String]) async throws -> VideoSegmentIndex {
        for count in [65_536, 1_048_576] {
            try Task.checkCancellation()
            var request = URLRequest(url: source, timeoutInterval: 15)
            headers.forEach { request.setValue($0.value, forHTTPHeaderField: $0.key) }
            request.setValue("bytes=0-\(count - 1)", forHTTPHeaderField: "Range")
            let (bytes, response) = try await fetch(request)
            try Task.checkCancellation()
            guard let http = response as? HTTPURLResponse, !bytes.isEmpty else { throw URLError(.badServerResponse) }
            let total: Int64?
            switch http.statusCode {
            case 206:
                guard bytes.count <= count,
                      let range = VideoRangeDelivery.contentRange(http.value(forHTTPHeaderField: "Content-Range")),
                      range.start == 0, range.end == Int64(bytes.count - 1)
                else { throw URLError(.badServerResponse) }
                total = range.total
            case 200 where bytes.count <= 1_048_576 && VideoRangeDelivery.isCompleteBody(http, count: bytes.count):
                total = Int64(bytes.count)
            default:
                throw URLError(.badServerResponse)
            }
            if let index = VideoSegmentIndex.parse(head: bytes) {
                if let total, let last = index.segments.last, last.offset + last.size > total {
                    throw URLError(.badServerResponse)
                }
                return index
            }
            if total == Int64(bytes.count) { break }
        }
        throw URLError(.cannotParseResponse)
    }
}
