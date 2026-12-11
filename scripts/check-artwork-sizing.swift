// swiftc AppleApp/Sources/PlaybackSession/SharedArtwork.swift scripts/check-artwork-sizing.swift -o /tmp/artwork-sizing && /tmp/artwork-sizing
import Foundation

enum LocalArtwork {
    static func isReference(_ value: String) -> Bool { value.hasPrefix("bitchord-local-artwork:") }
    static func sizedReference(_ value: String, pixels: Int) -> String { "\(value)?pixels=\(pixels)" }
}

@main struct ArtworkSizingChecks {
    static func main() {
        let artist = "https://yt3.ggpht.com/artist=s88-c-k-c0x00ffffff-no-rj"
        let cover = "https://lh3.googleusercontent.com/album=w60-h60-l90-rj"
        let banner = "https://yt3.googleusercontent.com/artist=w480-h270-p-l90-rj"
        func expect(_ title: String, _ result: String?, _ value: String) {
            precondition(result == value, "\(title): \(result ?? "nil")")
            print("PASS: " + title)
        }
        expect("artist search row @2x", SharedArtwork.displayURL(artist, width: 44, height: 44, scale: 2),
               "https://yt3.ggpht.com/artist=s96-c-k-c0x00ffffff-no-rj")
        expect("same artist on a wide @3x phone", SharedArtwork.displayURL(artist, width: 390, height: 350, scale: 3),
               "https://yt3.ggpht.com/artist=s1200-c-k-c0x00ffffff-no-rj")
        expect("SE full player receives physical-pixel cover", SharedArtwork.displayURL(cover, width: 375, height: 375, scale: 2),
               "https://lh3.googleusercontent.com/album=w768-h768-l90-rj")
        expect("window resize within the same tier reuses the URL", SharedArtwork.displayURL(cover, width: 374, height: 374, scale: 2),
               SharedArtwork.displayURL(cover, width: 375, height: 375, scale: 2))
        expect("landscape artist fills both axes without forcing a square crop",
               SharedArtwork.displayURL(banner, width: 350, height: 240, scale: 2),
               "https://yt3.googleusercontent.com/artist=w960-h540-p-l90-rj")
        expect("non-hero color samples stay small", SharedArtwork.sized(cover, 120),
               "https://lh3.googleusercontent.com/album=w120-h120-l90-rj")
        for url in ["https://webdav.example/photo=w64-h64",
                    "https://lh3.googleusercontent.com.evil.test/photo=s88",
                    "https://lh3.googleusercontent.com/photo=w64-h64?sig=abc",
                    "https://lh3.googleusercontent.com/photo=w64-h64#section",
                    "https://lh3.googleusercontent.com/photo=w64-h64-signature-abc",
                    "https://user@yt3.ggpht.com/photo=s88", "https://yt3.ggpht.com:8443/photo=s88",
                    "https://i.ytimg.com/vi/track/hqdefault.jpg",
                    "https://lh3.googleusercontent.com/w12-h12/picture.jpg"] {
            expect("opaque URL keeps exact spelling \(url)", SharedArtwork.sized(url, 960), url)
            precondition(SharedArtwork.pixelHint(url) == nil && SharedArtwork.canonicalURL(url) == url)
        }
        let large = SharedArtwork.sized(artist, 1200)!
        precondition(SharedArtwork.pixelHint(large) == 1200)
        expect("different sizes share the artist's source identity", SharedArtwork.canonicalURL(large), SharedArtwork.canonicalURL(artist))
        precondition(SharedArtwork.canonicalURL(large) != SharedArtwork.canonicalURL(large.replacingOccurrences(of: "-c-k", with: "-k")))
        let square = "https://lh3.googleusercontent.com/album=w384-h384-c-rj"
        let wide = "https://lh3.googleusercontent.com/album=w384-h216-c-rj"
        precondition(SharedArtwork.canonicalURL(square) != SharedArtwork.canonicalURL(wide))
        expect("the same wide crop shares a key across display tiers",
               SharedArtwork.canonicalURL(SharedArtwork.sized(wide, 544)!), SharedArtwork.canonicalURL(wide))
        expect("migration recovers the previous square key", SharedArtwork.legacyCanonicalURL(square),
               "https://lh3.googleusercontent.com/album=w*-h*-c-rj")
        precondition(SharedArtwork.legacyCanonicalURL("https://lh3.googleusercontent.com/w8-h8/album=w192-h192") == nil)
        precondition(SharedArtwork.matchesCrop(wide, width: 384, height: 216))
        precondition(!SharedArtwork.matchesCrop(wide, width: 384, height: 384))
        precondition(!SharedArtwork.matchesCrop(square, width: 384, height: 216))
        precondition(SharedArtwork.matchesCrop(square, width: 192, height: 192))
        precondition(!SharedArtwork.acceptsLegacyDisplayImage(wide, width: 384, height: 384))
        precondition(SharedArtwork.acceptsLegacyDisplayImage(wide, width: 384, height: 216))
        precondition(!SharedArtwork.acceptsLegacyDisplayImage("https://example.test/w40-h40/file", width: 40, height: 40))
        precondition(SharedArtwork.acceptsLegacyDisplayImage("https://example.test/cover", width: 110, height: 180))
        expect("offline files use the local extractor", SharedArtwork.sized("bitchord-local-artwork:/track", 256),
               "bitchord-local-artwork:/track?pixels=256")
        var recovery = ArtworkReconnectRetry<String>()
        let initial = recovery.start("artist")
        recovery.finish("artist", satisfied: false, startedAt: initial.recovery)
        precondition(recovery.revision == 0)
        recovery.reconnected("artist")
        precondition(recovery.revision == 1)
        let retry = recovery.start("artist")
        precondition(retry.isRetry)
        recovery.finish("artist", satisfied: true, startedAt: retry.recovery)
        recovery.reconnected("artist")
        precondition(recovery.revision == 1)
        let next = recovery.start("album")
        recovery.reconnected("album")
        recovery.finish("album", satisfied: false, startedAt: next.recovery)
        precondition(recovery.revision == 3)
        recovery.reconnected("other")
        precondition(recovery.revision == 3)
        print("PASS: only an unsatisfied visible header retries on restoration, including in-flight recovery")
    }
}
