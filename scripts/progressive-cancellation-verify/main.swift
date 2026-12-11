import Foundation

let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: directory) }
let path = directory.appendingPathComponent("stream.m4a").path
try Data([1, 2, 3]).write(to: URL(fileURLWithPath: path))
try Data().write(to: URL(fileURLWithPath: path + ".grow"))
let marker = path + ".playback-cancelled"
precondition(ProgressivePlaybackCancellation.shouldBypassSynchronousPromotion(source: path, currentID: "a", selectedID: "b"),
             "Next must not query a mixer that can be waiting for download bytes")
// Repeat-all with one entry and duplicate IDs retain the existing promotion
// route: loadCurrent may treat that selection as already playing.
precondition(!ProgressivePlaybackCancellation.shouldBypassSynchronousPromotion(source: path, currentID: "a", selectedID: "a"))
precondition(!ProgressivePlaybackCancellation.shouldBypassSynchronousPromotion(source: path, currentID: nil, selectedID: "b"))

// Optional cross-language integration: the unchanged production Rust reader
// consumes our fixture and blocks waiting for the next downloaded byte.
var reader: Process?
let readerExited = DispatchSemaphore(value: 0)
if let executable = ProcessInfo.processInfo.environment["PROGRESSIVE_READER_BIN"] {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = [path]
    let output = Pipe()
    process.standardOutput = output
    process.terminationHandler = { _ in readerExited.signal() }
    try process.run()
    precondition(output.fileHandleForReading.readData(ofLength: 6) == Data("READY\n".utf8))
    reader = process
}

// An explicit selection must release an outgoing progressive reader even
// while its network fetch is alive. The downloader and cache file stay intact.
ProgressivePlaybackCancellation.cancelSuperseded(source: path, currentID: "a", selectedID: "b")
precondition(FileManager.default.fileExists(atPath: marker), "superseded reader was not cancelled")
if let reader {
    let released = readerExited.wait(timeout: .now() + 2) == .success
    if !released { reader.terminate() }
    precondition(released, "Swift cancellation did not release the production Rust reader")
    precondition(reader.terminationStatus == 0)
    print("PASS Swift selection cancellation releases the production Rust reader")
}
let retainedBytes = try Data(contentsOf: URL(fileURLWithPath: path))
precondition(retainedBytes == Data([1, 2, 3]))
try FileManager.default.removeItem(atPath: marker)

// Reopening the same selection must not poison the source it may reuse.
ProgressivePlaybackCancellation.cancelSuperseded(source: path, currentID: "a", selectedID: "a")
precondition(!FileManager.default.fileExists(atPath: marker))
ProgressivePlaybackCancellation.cancelSuperseded(source: path, currentID: nil, selectedID: "b")
precondition(!FileManager.default.fileExists(atPath: marker))

// Completed downloads, local files, URLs and missing sources are untouched.
try Data().write(to: URL(fileURLWithPath: path + ".complete"))
precondition(!ProgressivePlaybackCancellation.shouldBypassSynchronousPromotion(source: path, currentID: "a", selectedID: "b"))
ProgressivePlaybackCancellation.cancelSuperseded(source: path, currentID: "a", selectedID: "b")
precondition(!FileManager.default.fileExists(atPath: marker))
try FileManager.default.removeItem(atPath: path + ".complete")
try FileManager.default.removeItem(atPath: path + ".grow")
ProgressivePlaybackCancellation.cancelSuperseded(source: path, currentID: "a", selectedID: "b")
precondition(!FileManager.default.fileExists(atPath: marker))
ProgressivePlaybackCancellation.cancelSuperseded(source: nil, currentID: "a", selectedID: "b")
ProgressivePlaybackCancellation.cancelSuperseded(source: "https://example.invalid/song", currentID: "a", selectedID: "b")
print("PASS progressive cancellation: supersession, same selection, completed/local/missing/remote sources")
