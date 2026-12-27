import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Observation

typealias YouTubeSong = String
typealias FeedShelf = String

@MainActor final class InnertubeFeed {
    static let shared = InnertubeFeed()
    var songs: [CheckedContinuation<[YouTubeSong], Error>] = []
    var shelves: [CheckedContinuation<[FeedShelf], Error>] = []
    func librarySongs() async throws -> [YouTubeSong] {
        try await withCheckedThrowingContinuation { songs.append($0) }
    }
    func library(force: Bool = false) async throws -> [FeedShelf] {
        try await withCheckedThrowingContinuation { shelves.append($0) }
    }
}

@MainActor final class InnertubeSearch {
    static let shared = InnertubeSearch()
    struct Hit { var id: String }
    struct Page { var hits: [Hit]; var continuation: String? }
    var pages: [CheckedContinuation<Page, Error>] = []
    var firstPages: [CheckedContinuation<Page, Error>] = []
    func searchPage(_ term: String, scope: String) async throws -> Page {
        try await withCheckedThrowingContinuation { firstPages.append($0) }
    }
    func searchContinuation(_ token: String, scope: String) async throws -> Page {
        try await withCheckedThrowingContinuation { pages.append($0) }
    }
}

@MainActor final class AuthController {
    var signedIn = true
    var sessionEpoch = 0
    static var expired = 0
    static func reportIfSessionExpired(_ error: Error) { expired += 1 }
}
@MainActor enum JioSaavn {
    static var isEnabled = false
    static var queries: [String] = []
    static func search(_ term: String) async -> [InnertubeSearch.Hit] {
        queries.append(term)
        return []
    }
}

// The production check around direct search, playback, and download requests
// runs here against an in-memory transport. It never opens a network connection.
@MainActor enum JioPermissionProbe {
    @MainActor final class SourceResolverBridge {
        static let shared = SourceResolverBridge()
        func jioSaavnEnabled() -> Bool { JioSaavn.isEnabled }
    }
    @MainActor final class GuardedHTTP {
        static let shared = GuardedHTTP()
        var calls = 0
        var revoke = false
        struct Response { let data = Data([1]) }
        func document(for request: URLRequest, maxBytes: Int) async throws -> Response {
            calls += 1
            if revoke { JioSaavn.isEnabled = false }
            return Response()
        }
    }
    static func verify() async {
        let media = "https://cdn.invalid:8443/audio.mp4?revision=fixture%2F&part=1"
        StateChecks.check(mediaURL(media) == media && mediaURL("HTTPS://[::1]/clip") != nil,
                          "HTTPS media retains its signed query and supports IPv6 hosts")
        StateChecks.check(artworkURL("http://images.invalid/150x150.jpg") == "https://images.invalid/500x500.jpg",
                          "legacy artwork is upgraded before HTTPS validation")
        let invalid = ["file:///private/sample", "data:text/plain,sample", "//cdn.invalid/clip", "https:///clip",
                       "https://@cdn.invalid/a", "https://user:example@cdn.invalid/a", "https://%65xample.invalid/a",
                       "https://cdn.invalid:0/a", "https://cdn.invalid:65536/a", "https://cdn.invalid:/a",
                       "https://cdn.invalid/a b", "https://cdn.invalid/a\nb", "https://cdn.invalid/a\\b"]
        StateChecks.check(invalid.allSatisfy { mediaURL($0) == nil && artworkURL($0) == nil },
                          "JioSaavn artwork and streams reject invalid hosts, credentials and malformed addresses")
        StateChecks.check(mediaURL("http://cdn.invalid/audio.mp4") == nil && artworkURL("http://user@images.invalid/a") == nil,
                          "plain HTTP media and credentialed artwork cannot reach the player")
        let request = URLRequest(url: URL(string: "https://fixture.invalid/")!)
        let transport = GuardedHTTP.shared
        JioSaavn.isEnabled = false
        let refused = await document(for: request)
        StateChecks.check(refused == nil && transport.calls == 0, "direct JioSaavn requests stay offline while disabled")
        JioSaavn.isEnabled = true
        let allowed = await document(for: request)
        StateChecks.check(allowed == Data([1]) && transport.calls == 1, "enabled JioSaavn can read a response")
        transport.revoke = true
        let late = await document(for: request)
        let retry = await document(for: request)
        StateChecks.check(late == nil && retry == nil && transport.calls == 2, "opt-out discards late media responses and prevents retries")
    }
}

@MainActor final class SearchProbe {
    var auth = SidebarProbe.Auth()
    enum Source { case library, youtube, addons }
    enum Scope: String { case songs }
    var searchSource = Source.library
    var librarySongs: [YouTubeSong] = []
    var libraryShelves: [FeedShelf] = []
    var libraryEpoch: Int?
    var libraryRequest = UUID()
    var libraryLoading = false
    var libraryError: String?
    var requestToken = 0
    var searchGeneration: Int64?
    var searchEpoch: Int?
    var committedScope: Scope?
    var query = "same"
    var attempted = false
    var suggestions: [String] = []
    var typeaheadHits: [String] = []
    var addonHits: [String] = []
    var searchError: String?
    var addonError: String?
    var searchingAddons = false
    var searchTask: Task<Void, Never>?
    func cancelSuggestions() {}
    func performAddonSearch(_ term: String) async {}
    var searchedTerm = "same"
    var scope = Scope.songs
    var searchContinuationToken: String?
    var loadingMore = false
    var searching = false
    var hits: [InnertubeSearch.Hit] = []
    var lastLoad: Task<Void, Never>?
}
