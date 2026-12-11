import Foundation

struct UserPlaylistDTO {
    var playlistId: String
    var title: String
    var subtitle = ""
    var thumbnailUrl: String?
}

@MainActor enum LibraryActions {
    static var pending: [CheckedContinuation<[UserPlaylistDTO], Never>] = []
    static func userPlaylists() async -> [UserPlaylistDTO] {
        await withCheckedContinuation { pending.append($0) }
    }
}

@MainActor enum SidebarArtwork {
    static let likedMusicId = "liked"
    static let likedMusic = "liked-art"
    static var pending: CheckedContinuation<String?, Never>?
    static func load(_ url: String) async -> String? {
        await withCheckedContinuation { pending = $0 }
    }
}

@MainActor final class SidebarProbe {
    struct Auth { var signedIn = true; var sessionEpoch = 0 }
    enum Size { case compact, regular }
    var sizeClass = Size.regular
    var auth = Auth()
    var sidebarArtwork: [String:String] = [:]
    var sidebarPlaylists: [UserPlaylistDTO] = []
    var macPlaylists: [UserPlaylistDTO] = []
    var playlistLoad = UUID()
    var playlistAccountEpoch: Int?
}
