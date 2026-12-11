import Foundation

// Production uses the UniFFI-generated enum with the same four cases.
enum PlaybackState: CaseIterable { case paused, playing, buffering, stopped }
for intent in [PlaybackState.buffering, .paused] {
    for event in PlaybackState.allCases {
        precondition(!PlaybackEngineEventPolicy.acceptsState(event, current: intent,
            awaitingSelection: true, protectTransportIntent: true),
            "An engine callback overrode selection intent during a load: \(intent) -> \(event)")
    }
}
for event in [PlaybackState.playing, .stopped] {
    precondition(!PlaybackEngineEventPolicy.acceptsState(event, current: .buffering,
        awaitingSelection: false, protectTransportIntent: true))
}
precondition(PlaybackEngineEventPolicy.acceptsState(.stopped, current: .playing,
    awaitingSelection: false, protectTransportIntent: true))
precondition(!PlaybackEngineEventPolicy.acceptsState(.playing, current: .paused,
    awaitingSelection: false, protectTransportIntent: true))
precondition(PlaybackEngineEventPolicy.acceptsState(.playing, current: .paused,
    awaitingSelection: false, protectTransportIntent: false))

// The old decoder can finish after selecting another song but before that
// song finishes loading. Its event must not advance the new queue selection.
precondition(!PlaybackEngineEventPolicy.acceptsEnd(source: "/cache/a", loadedSource: nil),
             "an outgoing end event advanced a selection still loading")
precondition(!PlaybackEngineEventPolicy.acceptsEnd(source: "/cache/a", loadedSource: "/cache/b"))
precondition(PlaybackEngineEventPolicy.acceptsEnd(source: "/cache/b", loadedSource: "/cache/b"))
precondition(PlaybackEngineEventPolicy.acceptsEnd(source: "", loadedSource: "/cache/b"))
precondition(PlaybackEngineEventPolicy.acceptsEnd(source: "", loadedSource: nil))
print("PASS natural end identity: loading, superseded, current and legacy events")

// Two recordings may share title/artist; the engine source must be bound to
// the requested queue ID, including a repeat-one arm and upgraded sources.
let prepared = ["/cache/studio": "studio-id", "/cache/live": "live-id",
                "/cache/live-lossless": "live-id"]
precondition(PlaybackEngineEventPolicy.matchesEntry(
    source: "/cache/live", entryID: "live-id", preparedEntryIDs: prepared))
precondition(!PlaybackEngineEventPolicy.matchesEntry(
    source: "/cache/studio", entryID: "live-id", preparedEntryIDs: prepared),
    "same metadata or repeat-one must not promote a different queue ID")
precondition(PlaybackEngineEventPolicy.matchesEntry(
    source: "/cache/live-lossless", entryID: "live-id", preparedEntryIDs: prepared))
precondition(!PlaybackEngineEventPolicy.matchesEntry(
    source: "/cache/stale", entryID: "live-id", preparedEntryIDs: prepared))
precondition(!PlaybackEngineEventPolicy.matchesEntry(
    source: "/cache/live", entryID: nil, preparedEntryIDs: prepared))
precondition(!PlaybackEngineEventPolicy.matchesEntry(
    source: "", entryID: "live-id", preparedEntryIDs: ["": "live-id"]))
precondition(!PlaybackEngineEventPolicy.matchesEntry(
    source: "/cache/live", entryID: "", preparedEntryIDs: ["/cache/live": ""]))
print("PASS armed track identity: duplicate metadata, repeat-one, upgrades, stale and absent identities")
