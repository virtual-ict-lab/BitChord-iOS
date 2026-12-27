#!/usr/bin/env python3
"""Exercise the Apple socket's handshake delivery gate without opening a real connection."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
socket = (root / "AppleApp/Sources/PlaybackSession/PartySocket.swift").read_text(encoding="utf-8")
activity = socket[socket.index("final class PartySocketActivity"):socket.index("/// `URLSessionWebSocketTask`")]
delivery = socket[socket.index("    @MainActor\n    private func deliver("):socket.index("    private static func confirmMembership")]
confirmation = socket[socket.index("    private static func shouldConfirmMembership("):socket.index("    private static func read(")]
with tempfile.TemporaryDirectory(prefix="party-handshake-") as temp:
    scratch = Path(temp)
    swift = scratch / "Checks.swift"
    swift.write_text("import Foundation\n" + activity + """
final class URLSessionWebSocketTask {}
final class PartyWelcomeBuffer {
    var early: [String] = []
    func collect(text: String) { early.append(text) }
    func welcome(text: String) -> String? { text == "invalid" ? nil : (early + [text]).joined(separator: "+") }
}
final class PartySocketBridgeFrameCallback {
    var frames: [String] = []
    func onFrame(json: String) { frames.append(json) }
}
final class Socket {
    let lock = NSLock()
    var membershipID = UUID(), task = URLSessionWebSocketTask(), readyConnectionID: UUID?
    var stops = 0
    static func localNowMs() -> Int64 { 9 }
    func stop(membership: UUID) { stops += 1 }
""" + delivery + confirmation + """
    @MainActor static func check() {
        precondition(!shouldConfirmMembership(status: nil, attempt: 1))
        precondition(shouldConfirmMembership(status: nil, attempt: 2))
        precondition(shouldConfirmMembership(status: 401, attempt: 0))
        precondition(shouldConfirmMembership(status: 404, attempt: 0))
        precondition(!shouldConfirmMembership(status: 503, attempt: 3))
        func terminal(_ status: Int, _ code: String) -> Bool {
            let data = try! JSONSerialization.data(withJSONObject: ["error": code])
            return terminalMembershipFrame(status: status, data: data) != nil
        }
        precondition(terminal(401, "bad_token") && terminal(404, "no_such_party"))
        precondition(!terminal(404, "bad_token") && !terminal(401, "no_such_party"))
        precondition(!terminal(401, "gateway_denied") && !terminal(404, "not_found"))
        precondition(terminalMembershipFrame(status: 401, data: Data("gateway".utf8)) == nil)
        print("PASS only confirmed membership and room refusals end reconnects")
        let socket = Socket(), callback = PartySocketBridgeFrameCallback()
        let task = socket.task, membership = socket.membershipID, id = UUID()
        let activity = PartySocketActivity(nowMs: 0), opening = PartyWelcomeBuffer()
        func accept(_ type: String, _ message: String) -> Bool {
            socket.deliver(message, type: type, task: task, connection: id, membership: membership,
                           activity: activity, opening: opening, callback: callback)
        }
        precondition(accept("queue", "queue8") && accept("state", "state12") && accept("members", "members"))
        precondition(accept("activity", "noise") && accept("welcome", "invalid"))
        precondition(!activity.hasWelcomed && socket.readyConnectionID == nil && callback.frames.isEmpty)
        precondition(accept("welcome", "welcome11"))
        precondition(activity.hasWelcomed && socket.readyConnectionID == id)
        precondition(callback.frames == ["queue8+state12+members+welcome11"])
        precondition(accept("welcome", "duplicate") && accept("state", "state13"))
        precondition(callback.frames.count == 2 && callback.frames.last == "state13")
        socket.readyConnectionID = nil // retired; the cancelled task can still deliver one message
        precondition(!accept("bye", "stale") && !accept("welcome", "late"))
        precondition(socket.stops == 0 && socket.readyConnectionID == nil)
        socket.task = URLSessionWebSocketTask()
        precondition(!accept("queue", "other task") && !accept("bye", "old bye"))
        precondition(callback.frames.count == 2 && socket.stops == 0)
        let earlyBye = socket.deliver("closed", type: "bye", task: socket.task, connection: UUID(), membership: membership,
                                      activity: PartySocketActivity(nowMs: 0), opening: PartyWelcomeBuffer(), callback: callback)
        precondition(!earlyBye && callback.frames.last == "closed" && socket.stops == 1)
        print("PASS pre-welcome staging, one first snapshot, malformed/duplicate welcomes, retired socket and terminal bye")
    }
}
@main struct Checks { @MainActor static func main() { Socket.check() } }
""", encoding="utf-8")
    binary = scratch / "checks"
    subprocess.run(["swiftc", "-swift-version", "5", "-parse-as-library", str(swift), "-o", str(binary)], check=True)
    subprocess.run([str(binary)], check=True)
