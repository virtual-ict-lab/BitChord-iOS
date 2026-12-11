import Foundation

@main struct VerifyStreamRecovery {
    static func main() {
        let now = Date()
        let queue: Set<String> = ["previous", "current"]
        var failures = PlaybackFailureHistory()
        failures.record("previous", inQueue: queue, skipUntil: now.addingTimeInterval(600))
        failures.didPlay("current")
        precondition(!failures.allowsAutomaticPlay("previous", now: now))
        precondition(failures.needsRetry("previous") && !failures.needsRetry("current"))
        failures.record("previous", inQueue: queue) // The manual retry also failed.
        precondition(!failures.allowsAutomaticPlay("previous", now: now))
        precondition(failures.allowsAutomaticPlay("previous", now: now.addingTimeInterval(601)))
        precondition(failures.needsRetry("previous")) // Expiry alone cannot validate old audio.
        failures.retryOnAdvance("previous")
        precondition(failures.allowsAutomaticPlay("previous", now: now) && failures.needsRetry("previous"),
                     "Going back must release the skip cooldown without reusing the failed source")
        failures.retryOnAdvance("current")
        precondition(!failures.needsRetry("current"), "Do not mark a healthy successor as failed")
        failures.didPlay("previous")
        precondition(failures.allowsAutomaticPlay("previous", now: now) && !failures.needsRetry("previous"))

        let songs = ["first", "middle", "last"]
        let context = Set(songs)
        failures.record("first", inQueue: context, skipUntil: now.addingTimeInterval(600))
        failures.record("last", inQueue: context, skipUntil: now.addingTimeInterval(600))
        precondition(failures.needsRetry("first")) // Previous can rematerialize an older failed row.
        func next(_ i: Int, wrap: Bool) -> Int? {
            failures.nextPlayableIndex(after: i, count: songs.count, wrapping: wrap, now: now) { songs[$0] }
        }
        precondition(next(2, wrap: true) == 1 && next(2, wrap: false) == nil)
        failures.record("middle", inQueue: context, skipUntil: now.addingTimeInterval(600))
        precondition(next(1, wrap: true) == nil)
        failures.didPlay("first")
        precondition(next(2, wrap: true) == 0)
        precondition(failures.nextPlayableIndex(after: 0, count: 1, wrapping: true) { _ in "first" } == 0)

        let history = ["before", "skip-one", "skip-two", "playing", "upcoming"]
        var replay = PlaybackFailureHistory()
        for id in ["skip-one", "skip-two", "upcoming"] {
            replay.record(id, inQueue: Set(history), skipUntil: now.addingTimeInterval(600))
        }
        func nextReplay(_ index: Int) -> Int? {
            replay.nextPlayableIndex(after: index, count: history.count, wrapping: false, now: now) { history[$0] }
        }
        precondition(nextReplay(0) == 3)
        replay.retryAfterRewind(to: 0, from: 3, count: history.count, wrapping: false) { history[$0] }
        precondition(nextReplay(0) == 1 && nextReplay(1) == 2,
                     "Replaying this section must attempt every crossed failure")
        precondition(replay.needsRetry("skip-one") && replay.needsRetry("skip-two"),
                     "Retry eligibility must preserve the failed source records")
        precondition(!replay.allowsAutomaticPlay("upcoming", now: now))
        replay.record("skip-one", inQueue: Set(history), skipUntil: now.addingTimeInterval(600))
        replay.retryAfterRewind(to: 4, from: 1, count: history.count, wrapping: true) { history[$0] }
        precondition(replay.allowsAutomaticPlay("skip-one", now: now),
                     "Rewinding across the repeat-all boundary must also release crossed failures")

        var preparation = PlaybackFailureHistory()
        preparation.record("middle", inQueue: context, reason: .preparation)
        precondition(preparation.needsRetry("middle"))
        precondition(preparation.nextPlayableIndex(after: 0, count: songs.count, wrapping: false, now: now) { songs[$0] } == 1,
                     "A failed preparation must leave the row next for a fresh foreground load")

        let preparedRead = preparation.sourceReadMode("middle", isLocal: false, connected: true, recovering: false)
        precondition(preparedRead.allowsDownload && preparedRead.allowsCache && !preparedRead.allowsGrowing && preparedRead.refreshesSource,
                     "A preparation error keeps verified audio eligible, and refreshes the source if no complete copy can be reused")
        let offlineRead = preparation.sourceReadMode("middle", isLocal: false, connected: false, recovering: false)
        precondition(offlineRead.allowsDownload && offlineRead.allowsCache)
        preparation.record("middle", inQueue: context, skipUntil: now.addingTimeInterval(600))
        preparation.record("middle", inQueue: context, reason: .preparation)
        precondition(!preparation.allowsAutomaticPlay("middle", now: now))
        preparation.retryOnAdvance("middle")
        let failedRead = preparation.sourceReadMode("middle", isLocal: false, connected: true, recovering: false)
        precondition(!failedRead.allowsDownload && !failedRead.allowsCache && !failedRead.allowsGrowing && failedRead.refreshesSource,
                     "A real playback error still refreshes the failed source on replay")
        preparation.didPlay("middle")
        precondition(!preparation.needsRetry("middle"))
        precondition(preparation.sourceReadMode("middle", isLocal: false, connected: true, recovering: false) == .normal)

        var output = PlaybackOutputWatchdog()
        precondition(!output.needsRebuild(consumedFrames: 40, bufferedFrames: 700, now: 0))
        precondition(!output.needsRebuild(consumedFrames: 45, bufferedFrames: 700, now: 9)) // Encoded silence still advances the frame counter.
        precondition(output.needsRebuild(consumedFrames: 45, bufferedFrames: 700, now: 17))
        // A normal route event supersedes the async activation before submission.
        precondition(output.hasPendingRequest(consumedFrames: 45))
        precondition(!output.hasPendingRequest(consumedFrames: 46))
        output.didSubmitRebuild()
        precondition(!output.needsRebuild(consumedFrames: 45, bufferedFrames: 0, now: 25))
        precondition(!output.recoveryTimedOut(now: 30))
        precondition(output.recoveryTimedOut(now: 34))
        precondition(!output.hasPendingRequest(consumedFrames: 45))
        precondition(!output.needsRebuild(consumedFrames: 45, bufferedFrames: 700, now: 37)) // Padding callbacks without a ring drain cannot hide the same stall.
        precondition(!output.needsRebuild(consumedFrames: 150, bufferedFrames: 0, now: 40))
        precondition(!output.recoveryTimedOut(now: 80))
        precondition(!output.needsRebuild(consumedFrames: 150, bufferedFrames: 0, now: 80)) // Empty stream.
        precondition(!output.needsRebuild(consumedFrames: 150, bufferedFrames: 600, now: 82))
        precondition(output.needsRebuild(consumedFrames: 150, bufferedFrames: 600, now: 91))
        precondition(PlaybackRecoveryPolicy.canRecover(entrySource: "https://library.test/song", loadedSource: "https://library.test/song", origin: "local"))
        precondition(!PlaybackRecoveryPolicy.canRecover(entrySource: "/local/song.flac", loadedSource: "/local/song.flac", origin: "local"))
        precondition(!PlaybackRecoveryPolicy.canRecover(entrySource: "yt:track", loadedSource: "/downloads/saved.flac", origin: "local"))
        precondition(PlaybackRecoveryPolicy.canRecover(entrySource: "yt:track", loadedSource: "/cache/growing", origin: "cache"))
        var policy = PlaybackRecoveryPolicy()
        policy.select("one", resetAttempts: true)
        precondition(!policy.observe(position: 10, now: 0, playing: true, bufferedFrames: 0))
        precondition(!policy.observe(position: 10, now: 11.9, playing: true, bufferedFrames: 0))
        precondition(policy.observe(position: 10, now: 12, playing: true, bufferedFrames: 0))
        precondition(!policy.observe(position: 10, now: 13, playing: false, bufferedFrames: 0))
        precondition(!policy.observe(position: 10, now: 100, playing: true, bufferedFrames: 0))
        precondition(!policy.observe(position: 10, now: 120, playing: true, bufferedFrames: 2048))
        precondition(!policy.observe(position: 2, now: 121, playing: true, bufferedFrames: 0)) // Seek.
        precondition(!policy.observe(position: 2.5, now: 122, playing: true, bufferedFrames: 0)) // Progress.
        precondition(policy.claimRetry(position: 2.5, duration: 200))
        policy.select("one", resetAttempts: false)
        precondition(policy.claimRetry(position: 2.5, duration: 200))
        policy.select("one", resetAttempts: false)
        precondition(!policy.claimRetry(position: 2.5, duration: 200))
        policy.select("two", resetAttempts: false)
        precondition(!policy.claimRetry(position: 198, duration: 200)) // Natural end.
        precondition(policy.claimRetry(position: 2.5, duration: 200))
        policy.select("two", resetAttempts: true) // Explicit replay owns a new budget.
        precondition(policy.claimRetry(position: 2.5, duration: 200))
        print("PASS stream stall, pause, buffered output, seek, progress, retry budget, new track and natural end")
    }
}
