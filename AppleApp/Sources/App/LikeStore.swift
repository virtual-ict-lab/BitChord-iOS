import Foundation
import Observation

/// Ratings belong to a YouTube profile. Only server-confirmed values survive a relaunch.
@MainActor
@Observable
final class LikeStore {
    private struct Read {
        let token: UUID
        let task: Task<Void, Never>
    }

    private struct Write {
        let target: String
        let token: UUID
        let task: Task<String?, Never>
    }

    private struct Song: Hashable {
        let account: String
        let id: String
    }

    private let defaults: UserDefaults
    private let partition: () -> String?
    private let load: @MainActor (String) async -> String?
    private let save: @MainActor (String, String) async -> String?
    private let now: () -> Date

    @ObservationIgnored private var account: String?
    @ObservationIgnored private var session = UUID()
    @ObservationIgnored private var reads: [String: Read] = [:]
    @ObservationIgnored private var writes: [String: Write] = [:]
    // An already-sent mutation can still reach YouTube after a profile switch.
    // Returning to that profile must wait for it before reading or writing the same song.
    @ObservationIgnored private var deliveries: [Song: Write] = [:]
    @ObservationIgnored private var nextRead: [String: Date] = [:]
    private(set) var epoch = 0

    init(defaults: UserDefaults, partition: @escaping () -> String?,
         load: @escaping @MainActor (String) async -> String?,
         save: @escaping @MainActor (String, String) async -> String?,
         now: @escaping () -> Date = Date.init) {
        self.defaults = defaults
        self.partition = partition
        self.load = load
        self.save = save
        self.now = now
    }

    func status(_ id: String) -> String {
        _ = epoch
        guard !id.isEmpty, let scope = partition() else { return "" }
        if scope == account, let pending = writes[id] { return pending.target }
        return defaults.string(forKey: key(scope, id)) ?? ""
    }

    func refresh(_ id: String, force: Bool = false) async {
        guard !id.isEmpty, let scope = currentAccount(), writes[id] == nil else { return }
        if let read = reads[id] { await read.task.value; return }
        if !force, let until = nextRead[id], until > now() { return }

        let generation = session
        let token = UUID()
        let delivery = deliveries[Song(account: scope, id: id)]
        let task = Task { @MainActor in
            if let delivery { _ = await delivery.task.value }
            guard isCurrent(scope, generation), reads[id]?.token == token else { return }
            let result = await load(id)
            guard isCurrent(scope, generation), reads[id]?.token == token else { return }
            reads[id] = nil
            if let result, valid(result) {
                confirm(result, for: id, in: scope)
                nextRead[id] = now().addingTimeInterval(45)
            } else {
                nextRead[id] = now().addingTimeInterval(5)
            }
        }
        reads[id] = Read(token: token, task: task)
        await task.value
    }

    func toggle(_ id: String) async -> String? {
        // A hollow heart always requests LIKE, including before the first lookup completes.
        let target = status(id) == "LIKE" ? "INDIFFERENT" : "LIKE"
        return await rate(id, status: target)
    }

    func rate(_ id: String, status target: String) async -> String? {
        guard !id.isEmpty, valid(target) else { return NSLocalizedString("Couldn't update rating", comment: "") }
        guard let scope = currentAccount() else { return NSLocalizedString("Sign in to YouTube Music", comment: "") }
        if let pending = writes[id], pending.target == target { return await pending.task.value }

        reads.removeValue(forKey: id)?.task.cancel()
        nextRead[id] = nil
        let generation = session
        let token = UUID()
        let song = Song(account: scope, id: id)
        let previous = deliveries[song]
        let task = Task { @MainActor () -> String? in
            defer {
                if deliveries[song]?.token == token { deliveries[song] = nil }
            }
            if let previous { _ = await previous.task.value }
            guard isCurrent(scope, generation) else { return NSLocalizedString("Couldn't update rating", comment: "") }
            let error = await save(id, target)
            guard isCurrent(scope, generation) else { return NSLocalizedString("Couldn't update rating", comment: "") }
            if error == nil {
                confirm(target, for: id, in: scope)
                nextRead[id] = now().addingTimeInterval(45)
            } else {
                // The server may have accepted a request whose response was lost.
                nextRead[id] = nil
            }
            if writes[id]?.token == token {
                writes[id] = nil
                epoch += 1
            }
            return error
        }
        let write = Write(target: target, token: token, task: task)
        writes[id] = write
        deliveries[song] = write
        epoch += 1
        return await task.value
    }

    func clear() {
        session = UUID()
        for read in reads.values { read.task.cancel() }
        reads.removeAll()
        writes.removeAll()
        nextRead.removeAll()
        account = nil
        epoch += 1
    }

    private func currentAccount() -> String? {
        let scope = partition()
        if account != scope {
            clear()
            account = scope
        }
        return scope
    }

    private func isCurrent(_ scope: String, _ generation: UUID) -> Bool {
        session == generation && partition() == scope
    }

    private func valid(_ value: String) -> Bool {
        value == "LIKE" || value == "DISLIKE" || value == "INDIFFERENT"
    }

    private func key(_ scope: String, _ id: String) -> String { "YouTubeRating.v1.\(scope).\(id)" }

    private func confirm(_ value: String, for id: String, in scope: String) {
        let storageKey = key(scope, id)
        guard defaults.string(forKey: storageKey) != value else { return }
        defaults.set(value, forKey: storageKey)
        epoch += 1
    }
}
