import Foundation

/// The seasonal card uses one reporting year across the December/January boundary.
struct AnnualReplaySeason: Identifiable, Equatable {
    let year: Int
    let referenceDate: Date
    var id: Int { year }

    static var today: Date {
        #if DEBUG && os(iOS) && targetEnvironment(simulator)
        if let value = ProcessInfo.processInfo.environment["BITCHORD_REPLAY_TEST_DATE"],
           let date = ISO8601DateFormatter().date(from: value) {
            return date
        }
        #endif
        return Date()
    }

    static func current() -> AnnualReplaySeason? {
        AnnualReplaySeason(at: today)
    }

    static func reminderYears(after now: Date, timeZone: TimeZone = .current) -> Range<Int> {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let year = calendar.component(.year, from: now)
        let december = calendar.date(from: reminderComponents(year: year))!
        let first = now < december ? year : year + 1
        return first..<(first + 4)
    }

    static func reminderComponents(year: Int) -> DateComponents {
        DateComponents(year: year, month: 12, day: 1, hour: 10, minute: 0)
    }

    init?(at date: Date, timeZone: TimeZone = .current) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let month = calendar.component(.month, from: date)
        guard month == 12 || month == 1 else { return nil }
        year = calendar.component(.year, from: date) - (month == 1 ? 1 : 0)
        guard let anchor = calendar.date(from: DateComponents(year: year, month: 12, day: 1, hour: 12)) else { return nil }
        referenceDate = anchor
    }
}

func replayDuration(_ ms: Double) -> String {
    let units: Set<Duration.UnitsFormatStyle.Unit> = ms < 60_000 ? [.seconds] : [.hours, .minutes]
    return Duration.seconds(Int(ms / 1000)).formatted(.units(allowed: units, width: .abbreviated))
}

extension ListeningStore.Track {
    /// Recover a history row without waiting for the WebDAV library to be listed again.
    func replayWebDAVEntry(fileURL: String, shareURL: String, listed: @autoclosure () -> Bool = false) -> QueueEntry? {
        guard let file = URLComponents(string: fileURL),
              let share = URLComponents(string: shareURL),
              let scheme = file.scheme?.lowercased(), ["https", "http"].contains(scheme),
              let shareScheme = share.scheme?.lowercased(), ["https", "http"].contains(shareScheme),
              let host = file.host, !host.isEmpty, let shareHost = share.host, !shareHost.isEmpty,
              file.user == nil, file.password == nil else { return nil }

        let defaultPort = scheme == "https" ? 443 : 80
        let folder = share.path.split(separator: "/")
        let path = file.path.split(separator: "/")
        guard !path.contains("."), !path.contains("..") else { return nil }
        let insideFolder = scheme == shareScheme && host.lowercased() == shareHost.lowercased()
            && (file.port ?? defaultPort) == (share.port ?? defaultPort)
            && path.count > folder.count && path.starts(with: folder)
        guard insideFolder || listed() else { return nil }

        return QueueEntry(id: id, title: title, artist: artist, source: fileURL,
                          thumbnailUrl: art, albumName: album, isLocal: true,
                          artistId: artistId, albumId: albumId)
    }
}

enum AnnualReplayPage: Equatable {
    case cover, minutes, wave, month, day, artist(Int), song(Int), album, genre, hour(Int), summary

    static func pages(for summary: ReplaySummary) -> [Self] {
        guard summary.totalMs > 0 else { return [.cover] }
        var result: [Self] = [.cover, .minutes]
        if !summary.months.isEmpty { result += [.wave, .month] }
        if summary.busiestDayMs > 0 { result.append(.day) }
        result += summary.artists.prefix(5).indices.reversed().map(Self.artist)
        result += summary.songs.prefix(5).indices.reversed().map(Self.song)
        if summary.albums.count >= 2, summary.albums[0].plays >= 2 { result.append(.album) }
        if summary.genres.count >= 2, summary.genres[0].ms > summary.genres[1].ms { result.append(.genre) }
        if let maxHour = summary.hourOfDay.max(), maxHour > 0,
           let hour = summary.hourOfDay.firstIndex(of: maxHour),
           summary.hourOfDay.filter({ $0 == maxHour }).count == 1 {
            result.append(.hour(hour))
        }
        result.append(.summary)
        return result
    }

    static func rank(_ index: Int, times: [Double]) -> Int {
        (times.firstIndex(of: times[index]) ?? index) + 1
    }
}

/// Both the bar and the advance task use the same monotonic clock.
struct ReplayPageClock {
    let duration: TimeInterval = 6
    private(set) var elapsed: TimeInterval = 0
    private(set) var started: TimeInterval?

    func time(at now: TimeInterval) -> TimeInterval {
        min(duration, elapsed + (started.map { max(0, now - $0) } ?? 0))
    }

    mutating func run(_ enabled: Bool, at now: TimeInterval) {
        if enabled {
            if started == nil { started = now }
        } else {
            elapsed = time(at: now)
            started = nil
        }
    }

    mutating func reset() { self = Self() }

    static func step(_ index: Int, by delta: Int, count: Int) -> Int {
        max(0, min(count - 1, index + delta))
    }
}

/// A vertical drag belongs to scrolling; resting a finger holds the story.
enum ReplayPageTurn {
    static func delta(dx: Double, dy: Double, duration: TimeInterval, startX: Double, width: Double) -> Int {
        if abs(dx) >= 32 && abs(dx) > abs(dy) * 1.3 { return dx < 0 ? 1 : -1 }
        guard duration < 0.35, abs(dx) < 12, abs(dy) < 12 else { return 0 }
        return startX < width / 2 ? -1 : 1
    }
}
