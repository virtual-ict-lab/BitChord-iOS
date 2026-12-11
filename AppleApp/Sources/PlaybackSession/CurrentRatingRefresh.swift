import Foundation

/// The native menu can keep its original labels after a rating lookup finishes.
/// Capture the action alongside its label so a later lookup cannot invert the tap.
struct PresentedTrackRating {
    let videoID: String
    let status: String
    let generation: Int64

    var likeTarget: String { status == "LIKE" ? "INDIFFERENT" : "LIKE" }
    var dislikeTarget: String { status == "DISLIKE" ? "INDIFFERENT" : "DISLIKE" }
}

@MainActor
final class CurrentRatingRefresh {
    struct Selection: Equatable {
        let videoID: String?
        let accountEpoch: Int
        let available: Bool
    }

    private var selection: Selection?
    private var task: Task<Void, Never>?
    private let debounce: Duration

    init(debounce: Duration = .milliseconds(450)) { self.debounce = debounce }

    func update(_ next: Selection, fetch: @escaping @MainActor (String, Bool) async -> Void) {
        guard next != selection else { return }
        let previous = selection
        selection = next
        task?.cancel()
        guard next.available, let id = next.videoID else { return }
        let force = previous?.available == false || previous?.accountEpoch != next.accountEpoch
        task = Task {
            do { try await Task.sleep(for: debounce) } catch { return }
            guard !Task.isCancelled else { return }
            await fetch(id, force)
        }
    }
}
