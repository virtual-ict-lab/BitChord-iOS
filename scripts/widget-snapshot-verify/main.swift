import Foundation

let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let file = directory.appendingPathComponent("widget-state.plist")
let cover = Data(repeating: 37, count: WidgetSnapshot.artworkLimit)
let track = WidgetSnapshot(title: "曲 🎵", artist: "歌手", playing: true,
                           canNext: true, canPrevious: true, artwork: cover)

func check(_ success: Bool, _ description: String) {
    precondition(success, description)
    print("PASS \(description)")
}

check(try !WidgetSnapshot.publish(nil, in: directory), "no phantom track")
check(try WidgetSnapshot.publish(track, in: directory), "publish first track")
check(WidgetSnapshot.read(in: directory) == track, "round trip with maximum artwork")
check(try !WidgetSnapshot.publish(track, in: directory), "avoid redundant timeline reload")
check(try WidgetSnapshot.publish(nil, in: directory), "clear active session")
let idle = WidgetSnapshot.read(in: directory)
check(idle?.playing == false && idle?.canNext == false && idle?.canPrevious == false,
      "clearing disables active transport state")
check(idle?.title == track.title && idle?.artwork == cover, "keep last played fallback")
let next = WidgetSnapshot(title: String(repeating: "🎵", count: 4096), artist: "B", playing: false,
                          canNext: false, canPrevious: false, artwork: cover + Data([1]))
check(next.title.utf8.count == 4096 && next.artwork == nil, "bound text and omit oversized artwork")
check(try WidgetSnapshot.publish(next, in: directory), "replace previous snapshot")
check(WidgetSnapshot.read(in: directory) == next, "new track does not inherit old artwork")
try Data([0]).write(to: file)
check(WidgetSnapshot.read(in: directory) == nil, "reject corrupt file")
try Data(repeating: 0, count: 3 * 1024 * 1024).write(to: file)
check(WidgetSnapshot.read(in: directory) == nil, "reject oversized file")
let alternate = directory.appendingPathComponent("alternate.plist")
try PropertyListEncoder().encode(track).write(to: alternate)
try FileManager.default.removeItem(at: file)
try FileManager.default.createSymbolicLink(at: file, withDestinationURL: alternate)
check(WidgetSnapshot.read(in: directory) == nil, "ignore symbolic links")
check(try WidgetSnapshot.publish(next, in: directory), "recover from invalid snapshot")
check(try PropertyListDecoder().decode(WidgetSnapshot.self, from: Data(contentsOf: alternate)) == track,
      "replacement leaves a link target unchanged")

let suite = "app.bitchord.WidgetMigrationTest.\(UUID().uuidString)"
let defaults = UserDefaults(suiteName: suite)!
defer { defaults.removePersistentDomain(forName: suite) }
let legacy = directory.appendingPathComponent("widget-artwork.jpg", isDirectory: false)
let legacyKeys = ["widget.title", "widget.artist", "widget.playing", "widget.canNext", "widget.canPrevious", "widget.artworkPath"]
for key in legacyKeys { defaults.set("fixture", forKey: key) }
defaults.set(alternate.path, forKey: "widget.artworkPath")
defaults.set("next", forKey: "widget.command")
defaults.set("other", forKey: "widget.unrelated")
try Data([1, 2, 3]).write(to: legacy)
try FileManager.default.removeItem(at: file)
try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
do {
    _ = try WidgetSnapshot.publish(track, in: directory, legacyDefaults: defaults)
    preconditionFailure("unexpected publish over a directory")
} catch {
    check(legacyKeys.allSatisfy { defaults.object(forKey: $0) != nil } && FileManager.default.fileExists(atPath: legacy.path),
          "failed migration preserves legacy state")
}
try FileManager.default.removeItem(at: file)
check(try WidgetSnapshot.publish(track, in: directory, legacyDefaults: defaults), "migrate after successful publication")
check(legacyKeys.allSatisfy { defaults.object(forKey: $0) == nil } && !FileManager.default.fileExists(atPath: legacy.path),
      "remove the six old keys and the fixed legacy cover")
check(defaults.string(forKey: "widget.command") == "next" && defaults.string(forKey: "widget.unrelated") == "other" &&
      FileManager.default.fileExists(atPath: alternate.path), "leave commands, unrelated values and preference paths alone")
defaults.set("interrupted", forKey: "widget.artist")
try FileManager.default.createSymbolicLink(at: legacy, withDestinationURL: alternate)
check(try !WidgetSnapshot.publish(track, in: directory, legacyDefaults: defaults), "resume interrupted cleanup without reloading")
check(defaults.object(forKey: "widget.artist") == nil && (try? FileManager.default.destinationOfSymbolicLink(atPath: legacy.path)) == alternate.path,
      "legacy cover cleanup skips symlinks")
