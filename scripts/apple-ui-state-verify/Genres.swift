import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum DiskCache {
    static func cachesSubfolder(_ name: String) -> URL {
        URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
    }
}

final class PlatformSettings {
    static let shared = PlatformSettings()
    var enabled = true
    var key: String?
    var spotifyCookie: String?
    var bands = ""
    var balance: Float = 0
    var tone: Int32 = 0
    func getString(key: String, default fallback: String) -> String { key == "equalizer_bands" ? bands : fallback }
    func getFloat(key: String, default fallback: Float) -> Float { key == "equalizer_balance" ? balance : fallback }
    func getInt(key: String, default fallback: Int32) -> Int32 { key == "equalizer_tone_x" ? tone : fallback }
    func getSecret(key: String) -> String? {
        switch key {
        case "lastfm_api_key": return self.key
        case "spotify_spdc_token": return spotifyCookie
        default: return nil
        }
    }
    func getBoolean(key: String, default fallback: Bool) -> Bool { key == "replay_genres" && enabled }
}

actor GuardedHTTP {
    static let shared = GuardedHTTP()
    enum Reply { case offline, success, cancelled, disabled }
    private var reply = Reply.offline
    private(set) var requests = 0
    func setReply(_ reply: Reply) { self.reply = reply }
    func data(for request: URLRequest) throws -> Data {
        let parts = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
        precondition(parts.scheme == "https" && parts.host == "ws.audioscrobbler.com")
        precondition(parts.queryItems?.first { $0.name == "api_key" }?.value == "fixture")
        requests += 1
        switch reply {
        case .offline: throw URLError(.notConnectedToInternet)
        case .success: break
        case .cancelled: withUnsafeCurrentTask { $0?.cancel() }
        case .disabled: PlatformSettings.shared.enabled = false
        }
        return Data(#"{"toptags":{"tag":[{"name":"rock"}]}}"#.utf8)
    }
}
