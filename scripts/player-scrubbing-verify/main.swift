let original = PlaybackScrubSelection(trackID: "A", generation: 1, handoff: 4)
let next = PlaybackScrubSelection(trackID: "B", generation: 1, handoff: 5)
// Rolling queues and repeat laps can start a new occurrence in the same slot.
let duplicate = PlaybackScrubSelection(trackID: "A", generation: 1, handoff: 5)
let reloaded = PlaybackScrubSelection(trackID: "A", generation: 2, handoff: 4)

let preview = PlaybackScrubSelection.time(at: 90, width: 300, duration: 200)
precondition(preview == 60)
precondition(original.target(seconds: preview!, duration: 200, current: original) == 60)
for selection in [next, duplicate, reloaded] {
    precondition(original.target(seconds: preview!, duration: 200, current: selection) == nil)
}
for invalid in [0.0, -1.0, .nan, .infinity] {
    precondition(PlaybackScrubSelection.time(at: 90, width: 300, duration: invalid) == nil)
    precondition(PlaybackScrubSelection.time(at: 90, width: invalid, duration: 200) == nil)
    precondition(original.target(seconds: 60, duration: invalid, current: original) == nil)
}
precondition(PlaybackScrubSelection.time(at: -40, width: 300, duration: 200) == 0)
precondition(PlaybackScrubSelection.time(at: 400, width: 300, duration: 200) == 200)
precondition(original.target(seconds: 190, duration: 180, current: original) == 180)
print("PASS playback scrub preview, bounds, unknown duration and stale selections")
