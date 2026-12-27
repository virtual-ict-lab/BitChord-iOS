import Foundation

/// An optional, separately hosted copy of web/party-invite. Keep all invite data in the fragment.
struct PartyInvitePage {
    static let configured = PartyInvitePage(Bundle.main.object(forInfoDictionaryKey: "BitChordPartyInvitePage") as? String)
    private let page: URLComponents

    init?(_ address: String?) {
        guard let address, let page = URLComponents(string: address),
              page.scheme?.lowercased() == "https", page.host?.isEmpty == false,
              (1...65535).contains(page.port ?? 443),
              page.user == nil, page.password == nil, page.query == nil, page.fragment == nil,
              page.url != nil else { return nil }
        self.page = page
    }

    func shareURL(code: String, server: String?) -> URL? {
        guard let fields = Self.inviteFields(code: code, server: server) else { return nil }
        var url = page
        url.percentEncodedFragment = "code=" + fields.code + (fields.server.map { "&server=" + $0 } ?? "")
        return url.url
    }

    func appLink(from candidate: String, serverIsValid: (String) -> Bool) -> String? {
        guard candidate.removingPercentEncoding != nil, let url = URLComponents(string: candidate),
              url.scheme?.lowercased() == "https",
              url.host?.lowercased() == page.host?.lowercased(),
              (url.port ?? 443) == (page.port ?? 443), url.percentEncodedPath == page.percentEncodedPath,
              url.user == nil, url.password == nil, url.query == nil,
              let fragment = url.percentEncodedFragment else { return nil }
        // URLSearchParams on the landing page treats literal '+' as space. Encoded %2B survives.
        let query = fragment.replacingOccurrences(of: "+", with: "%20")
        let items = URLComponents(string: "?" + query)?.queryItems ?? []
        let codes = items.filter { $0.name.lowercased() == "code" }
        let servers = items.filter { $0.name.lowercased() == "server" }
        guard codes.count == 1, let code = codes[0].value, servers.count <= 1 else { return nil }
        let server = servers.first?.value
        if !servers.isEmpty {
            guard let server, serverIsValid(server) else { return nil }
        }
        guard let fields = Self.inviteFields(code: code, server: server) else { return nil }
        return "bitchord://party/" + fields.code + (fields.server.map { "?server=" + $0 } ?? "")
    }

    private static func inviteFields(code: String, server: String?) -> (code: String, server: String?)? {
        guard code.utf8.count == 6, code.utf8.allSatisfy({
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0)
        }) else { return nil }
        let code = code.uppercased()
        guard let server else { return (code, nil) }
        guard server.removingPercentEncoding != nil,
              let base = URLComponents(string: server), let scheme = base.scheme?.lowercased(),
              scheme == "http" || scheme == "https", base.host?.isEmpty == false,
              (1...65535).contains(base.port ?? 443),
              base.user == nil, base.password == nil, base.query == nil, base.fragment == nil,
              server.rangeOfCharacter(from: .whitespacesAndNewlines) == nil, !server.contains("\\"),
              base.percentEncodedPath.split(separator: "/").allSatisfy({ segment in
                  guard let decoded = String(segment).removingPercentEncoding else { return false }
                  return decoded != "." && decoded != ".." && !decoded.contains("/") && !decoded.contains("\\")
                      && decoded.rangeOfCharacter(from: .controlCharacters) == nil
              }) else { return nil }
        // URLQueryItem permits +, / and ? in a value. Escape every non-unreserved byte so
        // Foundation, URLSearchParams and Kotlin all reconstruct the same absolute server.
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        guard let encoded = server.addingPercentEncoding(withAllowedCharacters: unreserved) else { return nil }
        return (code, encoded)
    }
}
