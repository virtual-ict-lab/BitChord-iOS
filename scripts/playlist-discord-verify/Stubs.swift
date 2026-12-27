import Foundation

@MainActor enum Keychain {
    static var available = true
    static var value: String? = "offline-sign-in"
    static var reads = 0
    static func read(_ key: String) -> (value: String?, available: Bool) {
        precondition(key == "discord_token")
        reads += 1
        return (available ? value : nil, available)
    }
}

// Only external transport, Kotlin settings/bridge and account/cache boundaries
// are replaced. State transitions and the mutation callback are production code.
// Hold the real one-shot timer so tests can fire it against a deterministic clock.
final class RunLoop {
    static let main = RunLoop()
    var lastTimer: Timer?
    func add(_ timer: Timer, forMode mode: Foundation.RunLoop.Mode) { lastTimer = timer }
}
protocol URLSessionWebSocketDelegate {}
final class URLSessionTask {}
struct URLRequest {}
struct HTTPURLResponse {}
final class URLSessionConfiguration {
    static var ephemeral: URLSessionConfiguration { URLSessionConfiguration() }
    var httpCookieStorage: Any?
    var urlCredentialStorage: Any?
    var urlCache: Any?
}
final class URLSession {
    typealias Configuration = URLSessionConfiguration
    static var sockets: [URLSessionWebSocketTask] = []
    init(configuration: Configuration, delegate: URLSessionWebSocketDelegate, delegateQueue: OperationQueue) {}
    func webSocketTask(with url: URL) -> URLSessionWebSocketTask {
        let socket = URLSessionWebSocketTask()
        Self.sockets.append(socket)
        return socket
    }
    func finishTasksAndInvalidate() {}
}
final class URLSessionWebSocketTask {
    enum Message { case string(String), data(Data) }
    enum CloseCode: Int { case invalid = 0, goingAway = 1001, authenticationFailed = 4004 }
    var closeCode: CloseCode = .invalid
    var sent: [String] = []
    var sendError: Error?
    var delayedSends: [((Error?) -> Void)] = []
    var delaySends = false
    var maximumMessageSize = 1024 * 1024
    private var receiveLimit = 1024 * 1024
    var receiver: ((Result<Message, Error>) -> Void)?
    func resume() { receiveLimit = maximumMessageSize }
    func cancel(with code: CloseCode, reason: Data?) { closeCode = code }
    func receive(completionHandler: @escaping (Result<Message, Error>) -> Void) { receiver = completionHandler }
    func send(_ message: Message, completionHandler: @escaping (Error?) -> Void) {
        if case .string(let value) = message { sent.append(value) }
        if delaySends { delayedSends.append(completionHandler) }
        else { completionHandler(sendError) }
    }
    func deliver(_ text: String) { deliverMessage(.string(text), bytes: text.utf8.count) }
    func deliver(_ data: Data) { deliverMessage(.data(data), bytes: data.count) }
    private func deliverMessage(_ message: Message, bytes: Int) {
        if bytes > receiveLimit {
            receiver?(.failure(NSError(domain: NSPOSIXErrorDomain, code: 40)))
        } else {
            receiver?(.success(message))
        }
    }
}
final class PlatformSettings {
    static let shared = PlatformSettings()
    var enabled = true
    func getBoolean(key: String, default fallback: Bool) -> Bool { enabled }
    func getString(key: String, default fallback: String) -> String { fallback }
    func getFloat(key: String, default fallback: Float) -> Float { fallback }
}
enum PlaybackState { case stopped, playing, paused, buffering }
protocol DiscordBridgeArtworkCallback {
    func onResult(asset: String?, retrySeconds: Double)
}
final class DiscordBridge {
    static let shared = DiscordBridge()
    private var granted = false
    func isAllowed() -> Bool { granted && PlatformSettings.shared.enabled }
    func beginSession() { granted = true }
    func endSession() { granted = false }
    var artworkRequests: [(String, DiscordBridgeArtworkCallback)] = []
    func resolveArtwork(token: String, url: String, callback: DiscordBridgeArtworkCallback) {
        artworkRequests.append((url, callback))
    }
    func artworkCandidates(catalogueUrl: String?, thumbnailUrl: String?, videoId: String?) -> [String] {
        let fallback = videoId.flatMap { $0.count == 11 ? "https://i.ytimg.com/vi/\($0)/hqdefault.jpg" : nil }
        var seen = Set<String>()
        return [catalogueUrl, thumbnailUrl, fallback].compactMap { $0 }.filter {
            $0.hasPrefix("https://") && seen.insert($0).inserted
        }
    }
    func presencePayload(title: String, artist: String, album: String?, positionMs: Int64,
                         durationMs: Int64, speed: Float, videoId: String?) -> String {
        let activity: [String: Any] = ["name": title, "state": artist,
                                      "timestamps": ["start": 100000 - positionMs, "end": 100000 - positionMs + durationMs]]
        let object: [String: Any] = ["op": 3, "d": ["since": 100000, "activities": [activity]]]
        return String(data: try! JSONSerialization.data(withJSONObject: object), encoding: .utf8)!
    }
    func identifyPayload(token: String) -> String { "{\"op\":2}" }
    func heartbeatPayload(seq: Int64) -> String { "{\"op\":1}" }
}
final class DebugLog {
    static let shared = DebugLog()
    func w(message: String) {}
}
final class PlaybackDebugLog {
    static let shared = PlaybackDebugLog()
    var messages: [String] = []
    func record(_ message: String) { messages.append(message) }
}
struct PageContext { let generation: Int64; let partition: String }
@MainActor enum PageSession {
    static var epoch: Int64 = 1
    static var partition = "bitchord-test-" + UUID().uuidString
    static func generation() -> Int64 { epoch }
    static func capture() -> PageContext { PageContext(generation: epoch, partition: partition) }
}
actor PageRequestCoordinator {
    static let shared = PageRequestCoordinator()
    func invalidate(partition: String) {}
}
@MainActor final class DownloadStore {
    static let shared = DownloadStore()
    var videoIDs: [String: String] = [:]
    func selectedYouTubeVideoId(for path: String) -> String? { videoIDs[path] }
}
@MainActor final class NetworkQuality {
    static let shared = NetworkQuality()
    var connected = true
}
protocol LibraryActionsBridgePlaylistAddCallback {
    func onResult(ok: Bool, message: String?, rejected: Bool)
}
protocol LibraryActionsBridgeDoneCallback { func onResult(ok: Bool, message: String?) }
final class LibraryActionsBridge {
    static let shared = LibraryActionsBridge()
    var ok = true
    var message: String?
    var pending: LibraryActionsBridgeDoneCallback?
    var delayed = false
    var additions: [String] = []
    var destinations: [String] = []
    var responses: [String: (Bool, String?)] = [:]
    var rejectedDestinations = Set<String>()
    func addToPlaylist(playlistId: String, videoId: String, callback: LibraryActionsBridgePlaylistAddCallback) {
        additions.append(videoId)
        destinations.append(playlistId)
        let response = responses[playlistId] ?? (ok, message)
        callback.onResult(ok: response.0, message: response.1, rejected: rejectedDestinations.contains(playlistId))
    }
    func removeFromPlaylist(playlistId: String, setVideoId: String, videoId: String,
                            callback: LibraryActionsBridgeDoneCallback) {
        if delayed { pending = callback }
        else { callback.onResult(ok: ok, message: message) }
    }
}
extension Notification.Name {
    static let libraryPlaylistsChanged = Notification.Name("bitchord.libraryPlaylistsChanged")
}
#if os(Linux)
extension String { init(localized key: String) { self = key } }
#endif
struct FeedShelf: Codable {}
struct ArtistSubscriptionPayload: Codable {}
@MainActor final class ContextFixture {
    var consumedContextTokens = Set<String>()
    var owns = false
    var playbackContextEntries: [QueueEntry] = []
    var playbackContextContinuation: String?
    func ownsPlaybackContextWindow(_ id: String) -> Bool { owns }
}
@MainActor final class InnertubeDetail {
    static let shared = InnertubeDetail()
    var members: [String: Set<String>] = [:]
    var reads: [String] = []
    func playlistMembers(browseId: String) async throws -> Set<String> {
        reads.append(browseId)
        guard let result = members[browseId] else { throw URLError(.notConnectedToInternet) }
        return result
    }
    var nextPage: DetailPageModel!
    var pageRequests: [String] = []
    var beforePageReply: (() -> Void)?
    func more(token: String) async throws -> DetailPageModel {
        pageRequests.append(token)
        beforePageReply?()
        return nextPage
    }
}
