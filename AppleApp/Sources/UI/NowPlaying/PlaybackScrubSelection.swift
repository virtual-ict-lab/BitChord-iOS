/// Manual loads and natural handoffs can both supersede a drag.
struct PlaybackScrubSelection: Hashable {
    let trackID: String?
    let generation: UInt64
    let handoff: UInt64

    static func time(at x: Double, width: Double, duration: Double) -> Double? {
        guard x.isFinite, width.isFinite, width > 0, duration.isFinite, duration > 0 else { return nil }
        return min(max(x / width, 0), 1) * duration
    }

    func target(seconds: Double, duration: Double, current: Self) -> Double? {
        guard trackID != nil, self == current, seconds.isFinite, duration.isFinite, duration > 0 else { return nil }
        return min(max(seconds, 0), duration)
    }
}
