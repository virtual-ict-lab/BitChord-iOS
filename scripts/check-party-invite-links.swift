// From the repository root: cat AppleApp/Sources/UI/PartyInvitePage.swift scripts/check-party-invite-links.swift | swift -
import Foundation

let base = "https://invite.example/party/"
let page = PartyInvitePage(base)!
for invalid in ["", "$(BITCHORD_PARTY_INVITE_PAGE_URL)", "http://invite.example", "https://u:p@invite.example",
                "https://invite.example:0", "https://invite.example:65536",
                "https://invite.example/?code=ABC123", "https://invite.example/#"] {
    precondition(PartyInvitePage(invalid) == nil, invalid)
}

for server in ["http://[2001:db8::1]:8000/party/A+B", "https://jam.example/音楽/R&B", "https://jam.example/%E9%9F%B3"] {
    let shared = page.shareURL(code: "abc123", server: server)!.absoluteString
    precondition(shared.hasPrefix(base + "#code=ABC123&server=") && !shared.contains("+"), shared)
    let direct = page.appLink(from: shared) { $0 == server }!
    let url = URLComponents(string: direct)!
    precondition(url.scheme == "bitchord" && url.host == "party" && url.path == "/ABC123")
    precondition(url.queryItems == [URLQueryItem(name: "server", value: server)], direct)
}

let codeOnly = page.shareURL(code: "AbC123", server: nil)!
precondition(page.appLink(from: codeOnly.absoluteString) { _ in false } == "bitchord://party/ABC123")
for invalid in [
    "https://invite.example.evil/party/#code=ABC123", "https://other.example/party/#code=ABC123",
    "https://user@invite.example/party/#code=ABC123", "https://invite.example:444/party/#code=ABC123",
    "https://invite.example/other/#code=ABC123", "https://invite.example/party/?code=ABC123",
    base + "#code=ABC123&code=DEF456", base + "#code=ABC123&server=&server=",
    base + "#code=ABC123&C%6fde=DEF456", base + "#code=ABC123&server=https://jam.example&SERVER=https://other.example",
    base + "#code=ABC123&server=https://jam.example:65536",
    base + "#code=ＡＢＣ１２３", base + "#code=ABC123&server=https://jam.example/A+B",
    base + "#code=ABC123&server=javascript:alert(1)", base + "#code=ABC123&server=https://u:p@jam.example",
    base + "#code=ABC123&server=https://jam.example/../b", base + "#code=ABC123&server=https://jam.example/%252e%252e/b",
    base + "#code=ABC123&server=https://jam.example/%FF", base + "#code=ABC123&server=https://jam.example/%2",
] {
    precondition(page.appLink(from: invalid) { _ in true } == nil, invalid)
}
precondition(page.appLink(from: base + "#code=ABC123&server=https://jam.example") { _ in false } == nil)
for invalidPath in ["%", "%2", "%GG", "%FF"] {
    precondition(page.shareURL(code: "ABC123", server: "https://jam.example/music/" + invalidPath) == nil,
                 "Invalid server escape was accepted: " + invalidPath)
}
print("Party invite configuration, round trips and invalid link checks passed")
