import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct FriendsAccount: Codable, Equatable {
    let id: String
    let nickname: String
    let code: String
}

struct FriendTrack: Codable, Identifiable, Hashable {
    let id: String
    let title: String
    let artist: String
    let thumbnailURL: String?
    enum CodingKeys: String, CodingKey { case id, title, artist, thumbnailURL = "thumbnail_url" }

    init?(id: String, title: String, artist: String, thumbnailURL: String?) {
        guard id.utf8.count == 11, FriendsAPI.safeSegment(id) else { return nil }
        let trimmed = Self.label(title, limit: 200)
        guard !trimmed.isEmpty else { return nil }
        self.id = id
        self.title = trimmed
        self.artist = Self.label(artist, limit: 160)
        self.thumbnailURL = Self.publicCover(thumbnailURL)
    }
    init?(_ entry: QueueEntry) {
        guard !entry.isLocal, entry.source.isEmpty || entry.source == "yt:" + entry.id else { return nil }
        self.init(id: entry.id, title: entry.title, artist: entry.artist, thumbnailURL: entry.presenceArtworkURL)
    }
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let id = try fields.decode(String.self, forKey: .id)
        guard let safe = try Self(id: id, title: fields.decode(String.self, forKey: .title),
                                  artist: fields.decode(String.self, forKey: .artist),
                                  thumbnailURL: fields.decodeIfPresent(String.self, forKey: .thumbnailURL)) else {
            throw FriendsError.invalidResponse
        }
        self = safe
    }
    private static func label(_ value: String, limit: Int) -> String {
        let clean = value.components(separatedBy: .controlCharacters).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return String(clean.unicodeScalars.prefix(limit))
    }
    private static func publicCover(_ raw: String?) -> String? {
        guard let raw, raw.utf8.count <= 1024,
              raw.range(of: #"\Ahttps://(?:i[0-9]*\.ytimg\.com|(?:lh|yt)[0-9]+\.(?:googleusercontent\.com|ggpht\.com))/[A-Za-z0-9_/.%=+~,:-]+\z"#,
                        options: .regularExpression) != nil else { return nil }
        return raw
    }
    func queueEntry() -> QueueEntry { .youtube(videoId: id, title: title, artist: artist, thumbnailUrl: thumbnailURL) }
}

struct FriendProfile: Decodable, Identifiable {
    let id: String
    let nickname: String
    let nowPlaying: FriendTrack?
    let presenceExpiresIn: Int?
    enum CodingKeys: String, CodingKey { case id, nickname, nowPlaying = "now_playing", presenceExpiresIn = "presence_expires_in" }
}
struct FriendRequest: Decodable, Identifiable { let id: String; let nickname: String }
struct FriendPartyInvite: Decodable, Identifiable {
    let id: String
    let fromID: String
    let fromName: String
    let link: String
    let expiresIn: Int?
    enum CodingKeys: String, CodingKey { case id, fromID = "from_id", fromName = "from_name", link, expiresIn = "expires_in" }
}
struct FriendMix: Decodable, Identifiable {
    let id: String
    let title: String
    let fromName: String
    let tracks: [FriendTrack]
    enum CodingKeys: String, CodingKey { case id, title, fromName = "from_name", tracks }
}
struct FriendsSnapshot: Decodable {
    let id: String
    let nickname: String
    let code: String
    let friends: [FriendProfile]
    let requests: [FriendRequest]
    let invites: [FriendPartyInvite]
    let mixes: [FriendMix]
    let nextMixesBefore: Int64?
    enum CodingKeys: String, CodingKey { case id, nickname, code, friends, requests, invites, mixes, nextMixesBefore = "next_mixes_before" }
    var account: FriendsAccount { .init(id: id, nickname: nickname, code: code) }
}
struct FriendsCredential: Codable {
    let id: String
    let nickname: String
    let code: String
    let token: String
    var account: FriendsAccount { .init(id: id, nickname: nickname, code: code) }
}
enum FriendsError: LocalizedError {
    case endpoint, disconnected, busy, invalidResponse, input, keychain, offline
    case server(Int, String)
    var errorDescription: String? {
        switch self {
        case .endpoint: return String(localized: "Enter a valid HTTPS Friends server address.")
        case .disconnected: return String(localized: "Connect to Friends first.")
        case .busy: return String(localized: "Another Friends action is in progress.")
        case .input: return String(localized: "Check the Friends details you entered.")
        case .keychain: return String(localized: "Unlock your device and try again to access your Friends account.")
        case .offline: return String(localized: "Connect to the internet to use Friends.")
        case .invalidResponse: return String(localized: "The Friends server returned an unexpected response.")
        case let .server(status, code):
            switch code {
            case "unauthorized": return String(localized: "This Friends account is no longer recognized by the server.")
            case "code_not_found": return String(localized: "No account was found for that friend code.")
            case "self_request": return String(localized: "This is your own friend code.")
            case "not_friends": return String(localized: "This person is no longer on your friends list.")
            case "taste_required": return String(localized: "Both friends need to share at least one recent song to create a mix.")
            case "request_not_found": return String(localized: "This friend request is no longer available.")
            case "mix_removed": return String(localized: "This shared mix has been removed.")
            case "friend_limit", "request_limit": return String(localized: "The Friends account has reached its limit for friends or requests.")
            case "mix_rate_limit", "rate_limited": return String(localized: "The Friends server is busy. Try again later.")
            default: return String(format: String(localized: "Friends server error (%lld): %@"), Int64(status), code)
            }
        }
    }
}

/// Each public deployment is its own identity authority, including installations under a path prefix.
struct FriendsAPI {
    let base: URL
    let token: String?
    let session: URLSession

    static func endpoint(_ raw: String) throws -> URL {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 2048,
              !trimmed.contains("\\"), !trimmed.contains("%"),
              !trimmed.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.union(.controlCharacters).contains($0) }),
              let schemeEnd = trimmed.range(of: "://"),
              var parts = URLComponents(string: trimmed), parts.scheme?.lowercased() == "https",
              let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.fragment == nil, parts.query == nil else { throw FriendsError.endpoint }
        let authority = trimmed[schemeEnd.upperBound...].prefix { $0 != "/" }
        let afterHost = authority.hasPrefix("[") ? authority.drop(while: { $0 != "]" }).dropFirst() : authority.drop(while: { $0 != ":" })
        if !afterHost.isEmpty {
            let digits = afterHost.dropFirst()
            guard afterHost.first == ":", (1...5).contains(digits.count), digits.utf8.allSatisfy({ (48...57).contains($0) }),
                  let port = Int(digits), (1...65535).contains(port) else { throw FriendsError.endpoint }
        }
        let components = parts.path.split(separator: "/")
        guard components.allSatisfy({ segment in
            segment != "." && segment != ".." && segment.utf8.allSatisfy { asciiID($0) || $0 == 46 || $0 == 126 }
        }) else { throw FriendsError.endpoint }
        parts.scheme = "https"
        parts.host = host.lowercased()
        if parts.port == 443 { parts.port = nil }
        parts.path = components.map { "/" + $0 }.joined()
        guard let url = parts.url else { throw FriendsError.endpoint }
        return url
    }
    private static func asciiID(_ b: UInt8) -> Bool {
        (48...57).contains(b) || (65...90).contains(b) || (97...122).contains(b) || b == 45 || b == 95
    }
    static func safeSegment(_ value: String) -> Bool {
        (1...128).contains(value.utf8.count) && value.utf8.allSatisfy(asciiID)
    }
    /// Match the server's Unicode code point limits, including combining marks.
    static func validLabel(_ value: String, limit: Int) -> Bool {
        let scalars = value.unicodeScalars
        return scalars.count <= limit &&
            !scalars.contains { $0.properties.generalCategory == .control } &&
            scalars.contains { !$0.properties.isWhitespace && $0.properties.generalCategory != .format }
    }

    private static let responseLimit = 4 * 1024 * 1024

    private func receive(_ request: URLRequest) async throws -> (Data, URLResponse) {
        #if canImport(FoundationNetworking)
        // The Linux test client has no URLSession.AsyncBytes.
        return try await session.data(for: request)
        #else
        let (stream, response) = try await session.bytes(for: request)
        guard response.url == request.url, response.expectedContentLength <= Int64(Self.responseLimit) else {
            stream.task.cancel()
            throw FriendsError.invalidResponse
        }
        var body = Data()
        for try await byte in stream {
            guard body.count < Self.responseLimit else {
                stream.task.cancel()
                throw FriendsError.invalidResponse
            }
            body.append(byte)
        }
        return (body, response)
        #endif
    }
    private func request(_ method: String, _ route: [String], body: Data? = nil, before: Int64? = nil) async throws -> Data {
        try Task.checkCancellation()
        guard !route.isEmpty, route.allSatisfy(Self.safeSegment) else { throw FriendsError.input }
        var url = route.reduce(base.appendingPathComponent("v1")) { $0.appendingPathComponent($1) }
        if let before {
            guard before > 0, route == ["me"], method == "GET" else { throw FriendsError.input }
            url.append(queryItems: [URLQueryItem(name: "mixes_before", value: String(before))])
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = 12
        req.httpBody = body
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if body != nil { req.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        if let token { req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        let (bytes, response) = try await receive(req)
        guard let http = response as? HTTPURLResponse, http.url == url, bytes.count <= Self.responseLimit else {
            throw FriendsError.invalidResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            // Expose a bounded server error identifier, never an HTML body or a reflected token.
            struct Failure: Decodable { let error: String }
            let code = (try? JSONDecoder().decode(Failure.self, from: bytes))?.error ?? ""
            throw FriendsError.server(http.statusCode, Self.safeSegment(code) && code != token ? code : "request_failed")
        }
        guard http.statusCode == 200 || (http.statusCode == 201 && method == "POST" && route == ["accounts"]) else {
            throw FriendsError.invalidResponse
        }
        return bytes
    }
    /// A proxy's success page must not erase a credential or acknowledge a withdrawal.
    func write(_ method: String, _ route: [String], body: Data? = nil) async throws {
        struct Receipt: Decodable { let ok: Bool }
        let receipt: Receipt = try await read(method, route, body: body)
        guard receipt.ok else { throw FriendsError.invalidResponse }
    }
    func read<T: Decodable>(_ method: String, _ route: [String], body: Data? = nil, before: Int64? = nil) async throws -> T {
        let data = try await request(method, route, body: body, before: before)
        do { return try JSONDecoder().decode(T.self, from: data) } catch { throw FriendsError.invalidResponse }
    }
}

final class FriendsTransport: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config, delegate: FriendsTransport(), delegateQueue: nil)
    }()
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
