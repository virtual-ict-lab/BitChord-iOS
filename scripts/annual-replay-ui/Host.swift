import SwiftUI

// Xcode requires a target application for UI tests. The tests launch the
// separately installed BitChord binary by its existing bundle identifier.
@main
struct VerificationHost: App {
    var body: some Scene { WindowGroup { Color.clear } }
}
