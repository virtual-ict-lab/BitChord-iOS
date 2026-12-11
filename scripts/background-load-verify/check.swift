@main
struct CheckBackgroundLoad {
    @MainActor
    static func main() {
        var expirations: [() -> Void] = []
        var ended: [Int] = []
        var grant = true
        let time = PlaybackLoadBackgroundTime { expiration in
            let index = expirations.count
            expirations.append(expiration)
            return grant ? { ended.append(index) } : nil
        }

        time.begin()
        precondition(expirations.count == 1 && ended.isEmpty, "load has no background time")
        time.begin()
        precondition(ended == [0], "superseded load retained its time")
        expirations[0]()
        precondition(ended == [0], "stale expiration ended the new load")
        expirations[1]()
        time.end()
        precondition(ended == [0, 1], "expiration and completion must end a grant once")

        time.begin()
        time.end() // Pause or normal completion.
        expirations[2]()
        precondition(ended == [0, 1, 2], "late expiration double-ended a grant")
        grant = false
        time.begin()
        time.end()
        precondition(ended == [0, 1, 2], "attempted to end a denied grant")
        print("PASS: bounded playback load time, replacement, stale expiration, completion and denial")
    }
}
