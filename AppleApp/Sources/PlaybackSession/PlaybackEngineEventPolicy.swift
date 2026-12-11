import Foundation

enum PlaybackEngineEventPolicy {
    static func acceptsState(_ incoming: PlaybackState, current: PlaybackState,
                             awaitingSelection: Bool, protectTransportIntent: Bool,
                             liveSearchOwnsLoadedVoice: Bool = false) -> Bool {
        // While a load is outstanding (including a held or offline load),
        // the controller owns the transport. Mixer acks have no selection ID.
        if awaitingSelection { return false }
        // The mixer emits an untagged Stopped before the source-tagged natural
        // end. Only the latter may decide whether an active live search is done.
        if liveSearchOwnsLoadedVoice && current == .playing && incoming == .stopped { return false }
        if current == .buffering && (incoming == .playing || incoming == .stopped) { return false }
        if protectTransportIntent && ((current == .paused && incoming == .playing)
            || (current == .playing && incoming == .paused)) { return false }
        return !(current == .paused && incoming == .stopped)
    }

    /// TrackInfo carries a resolved source, not a queue ID. Bind that source
    /// to the ID while preparing it; display metadata is never an identity.
    static func matchesEntry(source: String, entryID: String?, preparedEntryIDs: [String: String]) -> Bool {
        guard !source.isEmpty, let entryID, !entryID.isEmpty else { return false }
        return preparedEntryIDs[source] == entryID
    }

    static func acceptsEnd(source: String, loadedSource: String?) -> Bool {
        // nil means the new selection has not loaded yet, not that any old
        // decoder is allowed to advance it. Keep legacy source-less callbacks.
        source.isEmpty || loadedSource == source
    }
}
