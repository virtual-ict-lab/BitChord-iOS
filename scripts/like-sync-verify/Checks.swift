import Foundation

@MainActor
private final class Fixture {
    struct Key: Hashable {
        let account: String?
        let song: String
    }
    struct Write: Equatable {
        let key: Key
        let status: String
    }
    let suite: String
    lazy var defaults = UserDefaults(suiteName: suite)!
    var account: String? = "account-a"
    var now = Date(timeIntervalSince1970: 1_900_000_000)
    var values: [Key: String] = [:]
    var reads: [Key] = []
    var writes: [Write] = []
    var holdReads = Set<Key>()
    var holdWrites = Set<Key>()
    var readGates: [Key: [CheckedContinuation<String?, Never>]] = [:]
    var writeGates: [Key: [CheckedContinuation<String?, Never>]] = [:]
    var failWrites = false
    var activeWrites = 0
    var peakWrites = 0

    init(suite: String = "BitChord.LikeSync.Checks." + UUID().uuidString) {
        self.suite = suite
    }

    func key(_ song: String) -> Key { .init(account: account, song: song) }

    func store() -> LikeStore {
        LikeStore(defaults: defaults, partition: { self.account },
                  load: { await self.load($0) },
                  save: { await self.save($0, $1) }, now: { self.now })
    }

    func load(_ song: String) async -> String? {
        let key = key(song)
        reads.append(key)
        if holdReads.contains(key) {
            return await withCheckedContinuation { readGates[key, default: []].append($0) }
        }
        return values[key]
    }

    func save(_ song: String, _ status: String) async -> String? {
        let key = key(song)
        writes.append(.init(key: key, status: status))
        activeWrites += 1
        peakWrites = max(peakWrites, activeWrites)
        defer { activeWrites -= 1 }
        if holdWrites.contains(key) {
            let error: String? = await withCheckedContinuation { writeGates[key, default: []].append($0) }
            if let error { return error }
        }
        if failWrites { return "offline" }
        values[key] = status
        return nil
    }

    func releaseReads(_ key: Key, _ response: String?) {
        holdReads.remove(key)
        for request in readGates.removeValue(forKey: key) ?? [] { request.resume(returning: response) }
    }

    func releaseWrites(_ key: Key) {
        holdWrites.remove(key)
        for request in writeGates.removeValue(forKey: key) ?? [] { request.resume(returning: nil) }
    }
}

@MainActor
private enum Tests {
    static var passed = 0
    static let song = "abc12345678"
    static let other = "xyz12345678"

    static func check(_ ok: Bool, _ message: String) {
        guard ok else { fatalError(message) }
        passed += 1
        print("PASS", message)
    }

    static func waitUntil(_ message: String, _ condition: () -> Bool) async {
        let limit = ContinuousClock.now.advanced(by: .seconds(3))
        while !condition() {
            if ContinuousClock.now >= limit { fatalError("Timed out: " + message) }
            try? await Task.sleep(for: .milliseconds(1))
        }
    }

    static func persistence() async {
        let f = Fixture()
        defer { f.defaults.removePersistentDomain(forName: f.suite) }
        let initial = f.store(), a = f.key(song)
        f.values[a] = "LIKE"
        await initial.refresh(song)
        check(initial.status(song) == "LIKE", "previously unknown remote LIKE appears on refresh")
        let restored = f.store()
        check(restored.status(song) == "LIKE", "same account restores confirmed LIKE before a network read")
        f.values[a] = nil
        await restored.refresh(song, force: true)
        check(restored.status(song) == "LIKE", "failed refresh preserves the last confirmed rating")
        for status in ["INDIFFERENT", "DISLIKE"] {
            f.values[a] = status
            await restored.refresh(song, force: true)
            check(restored.status(song) == status, "authoritative " + status + " replaces the previous rating")
        }
        f.account = "account-b"
        let bStore = f.store()
        check(bStore.status(song) == "", "another account starts unknown, independently of the first account's rating")
        f.values[f.key(song)] = "LIKE"
        await bStore.refresh(song)
        f.account = "account-a"
        check(f.store().status(song) == "DISLIKE", "other account's confirmed rating cannot overwrite persisted DISLIKE")
        f.account = nil
        let offline = f.store(), readsBefore = f.reads.count
        await offline.refresh(song, force: true)
        _ = await offline.toggle(song)
        check(offline.status(song).isEmpty && f.reads.count == readsBefore && f.writes.isEmpty,
              "signed-out access neither displays persisted ratings nor requests or changes a rating")
    }

    static func relaunch(mode: String, suite: String) async {
        let f = Fixture(suite: suite)
        precondition(mode == "seed" || mode == "restore")
        defer {
            if mode == "restore" { f.defaults.removePersistentDomain(forName: suite) }
        }
        for (account, value) in [("account-a", "LIKE"), ("account-b", "DISLIKE")] {
            f.account = account
            let store = f.store()
            if mode == "seed" {
                f.values[f.key(song)] = value
                await store.refresh(song)
            } else {
                check(store.status(song) == value && f.reads.isEmpty,
                      "a fresh process restores " + account + "'s confirmed rating offline")
            }
        }
        if mode == "seed" { precondition(f.defaults.synchronize()) }
    }

    static func unknownAndFailure() async {
        let f = Fixture()
        defer { f.defaults.removePersistentDomain(forName: f.suite) }
        let store = f.store(), key = f.key(song)
        await store.refresh(song)
        check(store.status(song).isEmpty, "failed initial lookup keeps unknown distinct from confirmed neutral")
        f.failWrites = true
        let missing = await store.toggle(song)
        check(missing != nil && f.writes.map(\.status) == ["LIKE"] && store.status(song).isEmpty,
              "failed first tap can only request LIKE and cannot record a guessed rating")
        f.failWrites = false
        f.values[key] = "LIKE"
        await store.refresh(song, force: true)
        let changed = await store.toggle(song)
        check(changed == nil && f.writes.last?.status == "INDIFFERENT" && store.status(song) == "INDIFFERENT",
              "a tap on the confirmed filled heart sends the intended removal")
        f.failWrites = true
        let failed = await store.rate(song, status: "DISLIKE")
        check(failed != nil && store.status(song) == "INDIFFERENT" && f.store().status(song) == "INDIFFERENT",
              "failed write restores the last confirmed value in memory and after relaunch")
    }

    static func retryIntervals() async {
        let f = Fixture()
        defer { f.defaults.removePersistentDomain(forName: f.suite) }
        let store = f.store(), key = f.key(song)
        f.values[key] = "INDIFFERENT"
        await store.refresh(song)
        f.values[key] = "LIKE"
        f.now.addTimeInterval(40)
        await store.refresh(song)
        check(f.reads.count == 1 && store.status(song) == "INDIFFERENT", "reopening within 45 seconds reuses a confirmed rating")
        f.now.addTimeInterval(6)
        f.values[key] = nil
        await store.refresh(song)
        f.now.addTimeInterval(4)
        f.values[key] = "DISLIKE"
        await store.refresh(song)
        check(f.reads.count == 2 && store.status(song) == "INDIFFERENT", "failed read keeps prior evidence during five-second retry delay")
        f.now.addTimeInterval(2)
        await store.refresh(song)
        check(f.reads.count == 3 && store.status(song) == "DISLIKE", "next read recovers after the shorter failure delay")
        f.values[key] = "LIKE"
        await store.refresh(song, force: true)
        check(f.reads.count == 4 && store.status(song) == "LIKE", "forced refresh bypasses the normal reuse interval")
    }

    static func coalescingAndTaps() async {
        let f = Fixture()
        defer { f.defaults.removePersistentDomain(forName: f.suite) }
        let store = f.store(), key = f.key(song)
        f.holdReads.insert(key)
        let first = Task { await store.refresh(song, force: true) }
        await waitUntil("start rating lookup") { f.readGates[key]?.count == 1 }
        var readersEntered = 0
        let second = Task { readersEntered += 1; await store.refresh(song) }
        let toggle = Task { readersEntered += 1; return await store.toggle(song) }
        await waitUntil("enter joined lookup and tap") { readersEntered == 2 }
        f.releaseReads(key, "LIKE")
        await first.value; await second.value
        let error = await toggle.value
        check(f.reads.filter { $0 == key }.count == 1, "overlapping readers coalesce while a tap is pending")
        check(error == nil && f.writes.map(\.status) == ["LIKE"] && store.status(song) == "LIKE",
              "a tap on an unknown heart stays an explicit LIKE even when a pending GET returns LIKE")

        f.holdWrites.insert(key)
        let tap1 = Task { await store.toggle(song) }
        await waitUntil("first write is in flight") { f.writeGates[key]?.count == 1 }
        check(store.status(song) == "INDIFFERENT" && f.store().status(song) == "LIKE",
              "a pending removal is visible immediately and is not persisted until acknowledged")
        var tapEntered = false
        let tap2 = Task { tapEntered = true; return await store.toggle(song) }
        await waitUntil("second tap entered") { tapEntered }
        check(f.peakWrites == 1, "rapid taps cannot send simultaneous conflicting writes for one song")
        f.releaseWrites(key)
        _ = await tap1.value; _ = await tap2.value
        check(f.writes.map(\.status) == ["LIKE", "INDIFFERENT", "LIKE"] && f.peakWrites == 1,
              "two taps on the filled heart remove then restore the rating in tap order")
        check(store.status(song) == "LIKE" && f.store().status(song) == f.values[key],
              "after rapid taps, displayed and persisted rating agree with the acknowledged server value")

        let sent = f.writes.count
        f.holdWrites.insert(key)
        let explicit1 = Task { await store.rate(song, status: "DISLIKE") }
        await waitUntil("explicit dislike in flight") { f.writeGates[key]?.count == 1 }
        var entered = false
        let explicit2 = Task { entered = true; return await store.rate(song, status: "DISLIKE") }
        await waitUntil("duplicate explicit dislike entered") { entered }
        f.releaseWrites(key)
        let result1 = await explicit1.value, result2 = await explicit2.value
        check(result1 == nil && result2 == nil && f.writes.count == sent + 1 && f.store().status(song) == "DISLIKE",
              "two identical explicit ratings share one write and its result")
    }

    static func revisitWithWriteInFlight(readOnReturn: Bool) async {
        let f = Fixture()
        defer { f.defaults.removePersistentDomain(forName: f.suite) }
        let store = f.store(), firstAccount = f.key(song)
        f.values[firstAccount] = "INDIFFERENT"
        await store.refresh(song)
        f.holdWrites.insert(firstAccount)
        let previous = Task { await store.rate(song, status: "LIKE") }
        await waitUntil("previous login sent its write") { f.writeGates[firstAccount]?.count == 1 }

        f.account = "account-b"
        store.clear()
        f.values[f.key(song)] = "DISLIKE"
        await store.refresh(song)
        check(store.status(song) == "DISLIKE", "another account can refresh the same song while the old account's write is pending")
        f.account = "account-a"
        store.clear()
        // Leave only the first physical request suspended. The transport is ready
        // to handle a new request, so any ordering here must come from the store.
        f.holdWrites.remove(firstAccount)
        let priorReads = f.reads.filter { $0 == firstAccount }.count
        var entered = false
        let next = Task {
            entered = true
            if readOnReturn {
                await store.refresh(song, force: true)
            } else {
                _ = await store.rate(song, status: "DISLIKE")
            }
        }
        await waitUntil("revisited account entered the operation") { entered }
        // A different song can do a round trip while the original key waits.
        f.values[f.key(other)] = "LIKE"
        await store.refresh(other)
        check(store.status(other) == "LIKE", "another song can refresh while this song waits for the previous login")
        try? await Task.sleep(for: .milliseconds(20))
        let writesWhilePending = f.writes.filter { $0.key == firstAccount }.count
        let readsWhilePending = f.reads.filter { $0 == firstAccount }.count
        f.releaseWrites(firstAccount)
        _ = await previous.value; await next.value
        if readOnReturn {
            check(readsWhilePending == priorReads && f.reads.filter { $0 == firstAccount }.count == priorReads + 1,
                  "revisiting the same account defers a fresh GET until its earlier PUT settles")
            check(store.status(song) == "LIKE" && f.store().status(song) == "LIKE",
                  "returning account persists the server rating observed after the old request")
        } else {
            check(writesWhilePending == 1 && f.peakWrites == 1,
                  "returning account serializes its old and new PUT for the same song")
            check(f.values[firstAccount] == "DISLIKE" && store.status(song) == "DISLIKE" && f.store().status(song) == "DISLIKE",
                  "an older login's delayed LIKE cannot undo the returning account's newer DISLIKE")
        }
    }

    static func staleReplies() async {
        let f = Fixture()
        defer { f.defaults.removePersistentDomain(forName: f.suite) }
        let store = f.store(), a = f.key(song)
        f.values[a] = "INDIFFERENT"
        await store.refresh(song)
        f.holdReads.insert(a)
        let old = Task { await store.refresh(song, force: true) }
        await waitUntil("old refresh in flight") { f.readGates[a]?.count == 1 }
        let explicit = Task { await store.rate(song, status: "LIKE") }
        await waitUntil("new explicit write acknowledged") { f.values[a] == "LIKE" }
        f.releaseReads(a, "DISLIKE")
        await old.value; _ = await explicit.value
        check(store.status(song) == "LIKE" && f.store().status(song) == "LIKE", "late read cannot overwrite a newer acknowledged write")

        f.holdReads.insert(a)
        let oldAccount = Task { await store.refresh(song, force: true) }
        await waitUntil("old account refresh in flight") { f.readGates[a]?.count == 1 }
        f.account = "account-b"
        store.clear()
        let b = f.key(song)
        f.values[b] = "DISLIKE"
        await store.refresh(song, force: true)
        f.releaseReads(a, "LIKE")
        await oldAccount.value
        check(store.status(song) == "DISLIKE" && f.store().status(song) == "DISLIKE",
              "a signed-out account's late read cannot change the new account's same song")

        f.values[f.key(other)] = "INDIFFERENT"
        await store.refresh(other)
        let oldKey = f.key(other)
        f.holdWrites.insert(oldKey)
        let oldWrite = Task { await store.rate(other, status: "LIKE") }
        await waitUntil("old account write in flight") { f.writeGates[oldKey]?.count == 1 }
        f.account = "account-c"
        store.clear()
        f.values[f.key(other)] = "DISLIKE"
        await store.refresh(other, force: true)
        f.releaseWrites(oldKey)
        _ = await oldWrite.value
        check(store.status(other) == "DISLIKE" && f.store().status(other) == "DISLIKE",
              "a late write acknowledgement cannot publish into the new account's partition")
    }
}

@main
private enum LikeSyncChecks {
    @MainActor static func main() async {
        if CommandLine.arguments.count == 3 {
            await Tests.relaunch(mode: CommandLine.arguments[1], suite: CommandLine.arguments[2])
            if Tests.passed > 0 { print("\(Tests.passed) cross-process restoration checks passed") }
            return
        }
        await Tests.persistence()
        await Tests.unknownAndFailure()
        await Tests.retryIntervals()
        await Tests.coalescingAndTaps()
        await Tests.staleReplies()
        await Tests.revisitWithWriteInFlight(readOnReturn: false)
        await Tests.revisitWithWriteInFlight(readOnReturn: true)
        print("\(Tests.passed) rating sync checks passed")
    }
}
