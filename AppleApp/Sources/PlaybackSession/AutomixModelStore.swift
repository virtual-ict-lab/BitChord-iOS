import Foundation
import CryptoKit
import Observation
import AppleArchive
import CoreML
import os
import System

/// A compiled beat model and the digest of the archive it came from. The digest
/// joins the native analysis cache key, so the accelerator's grids never alias
/// the rten ones.
struct AutomixAccelerator: Sendable {
    let modelURL: URL
    let identity: String
}

private let automixModelLog = OSLog(
    subsystem: Bundle.main.bundleIdentifier ?? "com.bitchord.app",
    category: "Automix"
)

/// The three Automix model downloads.
///
/// All are *downloads*: 46.7 MB of ONNX graphs plus the Core ML archive in every
/// app bundle would be paid for by every listener, and Automix works without
/// them on the tempo and DSP fallbacks. The beat graph is what unlocks real
/// beat/downbeat grids; the vocals graph is optional and only decides how much
/// singing is in a moment. The Core ML archive is the same Beat This! checkpoint
/// compiled for the Neural Engine, so it accelerates the beat model rather than
/// replacing it — the ONNX graph stays required as the fallback and for short
/// tracks.
///
/// Every download is pinned to a revision and verified against a SHA-256 that
/// was read off the repository before it was written down here. A redirect to a
/// CDN is followed by the system, but the bytes are only ever trusted after the
/// hash is recomputed on this device, so neither a moved tag nor a truncated
/// transfer can put a bad graph in the analyzer.
///
/// Deliberately free of `BitChordShared` and SwiftUI:
/// `scripts/check-models.sh` compiles this file alone with the real network and
/// real hashing, and a file that can only be exercised from inside the app is a
/// file whose download logic is only ever tested by hand. Policy that belongs to
/// the app — whether a metered connection is acceptable, whether the sheet has
/// been dismissed — is passed in or handled by the call site.
@MainActor
@Observable
final class AutomixModelStore {

    // MARK: - Identity

    enum ModelID: String, CaseIterable, Identifiable {
        case beat
        case beatCoreML
        case vocals

        var id: String { rawValue }
    }

    /// One pinned graph: where it comes from, how big it is, and what it must hash to.
    struct ModelSpec {
        let id: ModelID
        let fileName: String
        let displayName: String
        let detail: String
        let byteCount: Int64
        let sha256: String
        let url: URL

        var sizeText: String {
            ByteCountFormatter.string(fromByteCount: byteCount, countStyle: .file)
        }

        // Beat This! final0 (CPJKU, MIT). Dynamic int8 quantization of the
        // official final0 checkpoint (81,058,141 B, sha256 8c328b45…), exported
        // with torch 2.14.1 + onnxscript, opset 18. 20.25M parameters, 23.5 MB.
        // Provenance: https://github.com/CPJKU/beat_this (final0 checkpoint).
        static let beat = ModelSpec(
            id: .beat,
            fileName: "beat_this.onnx",
            displayName: "Beat + downbeat detection",
            detail: "Beat This! reads the beat grid and downbeats, so transitions land on the music rather than near it.",
            byteCount: 23_478_460,
            sha256: "9f10e5efa37d3e120da2121141825fe54b23b487b32dd25a54f89039fd8f85cb",
            // The owner's release asset; the tag is the pin, not a branch.
            url: URL(string: "https://github.com/bagumamartin/BitChord/releases/download/model-beat-this-final0-v1/beat_this_full_int8.onnx")!
        )

        // Core ML compilation of the same Beat This! final0 checkpoint (CPJKU,
        // MIT), shipped as an Apple Archive containing BeatThisFinal0.mlpackage.
        // The ONNX graph above stays required: it is the fallback, and short
        // tracks use it because the compiled model has a fixed 1500-frame input.
        static let beatCoreML = ModelSpec(
            id: .beatCoreML,
            fileName: "beat_this_final0_coreml.aar",
            displayName: "Accelerated beat detection",
            detail: "Runs the same Beat This! model on the Neural Engine, several times faster than the CPU path. Requires the beat model.",
            byteCount: 18_818_981,
            sha256: "4f545c60ac59282bd8601104a94ff4123f5304d4e5e233311f6ec67243975fff",
            // The owner's release asset; the tag is the pin, not a branch.
            url: URL(string: "https://github.com/bagumamartin/BitChord/releases/download/model-beat-this-final0-coreml-v1/beat_this_final0_coreml.aar")!
        )

        /// The compiled bundle this archive yields. Kept next to the archive so
        /// an OS update that invalidates it can be repaired from the verified
        /// bytes rather than a second download.
        static let coreMLCompiledName = "BeatThisFinal0.mlmodelc"
        static let coreMLPackageName = "BeatThisFinal0.mlpackage"

        // open-unmix umxhq (SigSep/Inria, MIT). The official vocals checkpoint
        // (vocals-b62c91ce.pth, Zenodo record 3370489) exported to standard ONNX
        // LSTM ops, opset 17, then dynamic int8 on MatMul/Gemm only. The BiLSTMs
        // stay float; 23.2 MB. Contract: [1, 2, 2049, 960] magnitude spectrogram
        // -> vocals magnitude in the same shape.
        static let vocals = ModelSpec(
            id: .vocals,
            fileName: "vocals_umxhq_int8.onnx",
            displayName: "Vocal + clash detection",
            detail: "open-unmix reads how much singing is in each moment, so Automix can keep two vocals from overlapping.",
            byteCount: 23_209_009,
            sha256: "7eba6bebce0cc2e2d3b5c0e490a8074e66ce27f64170c6802b245740dcaf21ef",
            // The owner's release asset; the tag is the pin, not a branch.
            url: URL(string: "https://github.com/bagumamartin/BitChord/releases/download/model-umxhq-vocals-v1/vocals_umxhq_int8.onnx")!
        )
    }

    struct Record: Codable {
        var sha256: String
        var bytes: Int64
        var installedAt: Date
        // Older builds also wrote receipts for unverified .aar.prev files.
        // Only carry a verified manifest receipt forward when parking a model.
        var parkedFromManifest: Bool? = nil
        var compiledSHA256: String? = nil
    }

    // MARK: - State

    enum Status: Equatable {
        case notInstalled
        /// A partial transfer on disk, with the byte count it reached.
        case paused(Int64)
        case downloading(Double)
        case verifying
        case installed
        /// The pinned graph is not installed, but the graph this store verified under
        /// the previous manifest is on disk as `.prev` and is what the analyser loads.
        /// The update is offered; the old graph stays in use until the new one verifies.
        case outdated
        /// Refused because the connection is metered and the caller did not allow it.
        case blockedByWifi
        case failed(String)

        var isBusy: Bool {
            switch self {
            case .downloading, .verifying: return true
            default: return false
            }
        }

        var isInstalled: Bool { self == .installed }
    }

    static let shared = AutomixModelStore()

    private(set) var status: [ModelID: Status] = [:]

    /// Fired on the main actor after any install or removal, so the app can reload
    /// the analyzer and let the player use what is now on disk.
    var onChanged: (() -> Void)?

    let directory: URL

    /// The manifest in use. Injectable so the download path can be exercised end to
    /// end against a fixture server — `scripts/check-models.sh` — rather than only
    /// against the real graph, which is 23.5 MB and somebody else's uptime.
    private let specs: [ModelID: ModelSpec]
    /// Turns a verified archive into a `.mlmodelc`. Injectable for the download
    /// checker, whose fixture archive is deliberately not a Core ML model.
    private let compileCoreML: @Sendable (URL, URL) -> Bool
    private var records: [String: Record] = [:]
    // The UI asks about the fallback on every progress tick. Cache the result
    // of hashing an unchanged file, never an unchecked receipt from disk.
    private struct FileStamp: Equatable, Sendable {
        let device: UInt64
        let inode: UInt64
        let size: Int64
        let modified: Date
    }
    @ObservationIgnored private var checkedFiles: [String: (stamp: FileStamp, sha256: String)] = [:]
    private var tasks: [ModelID: (token: UUID, task: Task<Void, Never>)] = [:]
    /// A removed transfer can finish after the next attempt starts. Only the
    /// current attempt owns the progress, status and installation callbacks.
    private var transfers: [ModelID: UUID] = [:]
    /// One compile per destination. A caller that asks for a bundle already being
    /// built joins that task instead of unpacking and compiling the archive twice.
    private var compiles: [String: CompileJob] = [:]
    /// Bumped by ``remove(_:)``. A compile captures it and refuses to move its
    /// finished bundle into place once it has changed, so a removal that ran while
    /// the compiler was busy is not undone by the result.
    private var compileEpochs: [ModelID: Int] = [:]

    private struct CompileJob {
        let token: UUID
        let task: Task<CompileOutcome, Never>
    }

    private enum CompileOutcome {
        case installed
        case failed
        /// The model was removed while the compile ran; its bundle was discarded
        /// rather than moved back into the cleared directory.
        case discarded
    }

    init(
        directory: URL? = nil,
        specs: [ModelSpec]? = nil,
        compileCoreML: @escaping @Sendable (URL, URL) -> Bool = { archive, destination in
            AutomixModelStore.compileCoreMLArchive(from: archive, to: destination)
        }
    ) {
        self.directory = directory ?? Self.defaultDirectory
        self.specs = Dictionary(
            (specs ?? [ModelSpec.beat, ModelSpec.beatCoreML, ModelSpec.vocals]).map { ($0.id, $0) },
            uniquingKeysWith: { _, last in last }
        )
        self.compileCoreML = compileCoreML
        self.records = loadRecords()
        for id in ModelID.allCases {
            status[id] = .notInstalled
        }
    }

    /// Application Support, not Caches: a 23.5 MB graph that the system may purge at
    /// any moment is a graph the listener downloads twice. Excluded from backup for
    /// the same reason — it is reproducible, and iCloud backup is not the place to
    /// put it.
    static var defaultDirectory: URL {
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return root.appendingPathComponent("BitChord/Models", isDirectory: true)
    }

    /// One session per transfer, because a `URLSessionDataTask` takes its delegate
    /// from the session rather than from the task, and the delegate is what turns
    /// the response into writes on the part file. Two downloads at most, one session
    /// each, invalidated when the transfer ends.
    private static func makeSession(delegate: URLSessionDataDelegate) -> URLSession {
        let configuration = URLSessionConfiguration.default
        // A 23.5 MB fetch over a slow connection is minutes, not seconds; the default
        // per-request timeout would abandon it halfway and turn a slow download into
        // a failed one.
        configuration.timeoutIntervalForRequest = 120
        configuration.timeoutIntervalForResource = 60 * 60
        configuration.waitsForConnectivity = true
        // A cached 200 would answer a Range request with the whole file and silently
        // undo a resume, so nothing about this transfer may come from a cache.
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        return URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    }

    // MARK: - Queries

    func spec(_ id: ModelID) -> ModelSpec {
        if let injected = specs[id] { return injected }
        switch id {
        case .beat: return .beat
        case .beatCoreML: return .beatCoreML
        case .vocals: return .vocals
        }
    }

    func status(of id: ModelID) -> Status { status[id] ?? .notInstalled }

    /// All pinned models are installed. The launch offer uses this meaning: a
    /// fallback is usable but still an update waiting to happen, so it keeps
    /// offering.
    var allInstalled: Bool { ModelID.allCases.allSatisfy { status(of: $0).isInstalled } }

    /// A graph the analyser can load — the pinned one, or the previous manifest's.
    var beatAvailable: Bool { installedPath(.beat) != nil || isUsingPreviousGraph(.beat) }

    /// True when the pinned graph is missing but the previous manifest's verified
    /// graph is on disk and is what `analyzerPaths` returns.
    func isUsingPreviousGraph(_ id: ModelID) -> Bool {
        installedPath(id) == nil && verifiedPrevious(for: spec(id)) != nil
    }

    var anyBusy: Bool { ModelID.allCases.contains { status(of: $0).isBusy } }

    var totalBytesOnDisk: Int64 {
        ModelID.allCases.reduce(0) { total, id in
            var bytes = total + sizeOnDisk(of: spec(id).fileName) + sizeOnDisk(of: previousName(for: spec(id)))
            if id == .beatCoreML {
                bytes += sizeOnDisk(of: ModelSpec.coreMLCompiledName)
                bytes += sizeOnDisk(of: ModelSpec.coreMLCompiledName + ".prev")
            }
            return bytes
        }
    }

    func installedPath(_ id: ModelID) -> String? {
        guard status(of: id).isInstalled else { return nil }
        let spec = spec(id)
        let file = fileURL(for: spec)
        return hashMatches(file, spec: spec) ? file.path : nil
    }

    /// Where the analyzer should load from.
    ///
    /// Each entry is the downloaded copy, then the previous manifest's copy, then
    /// nothing. An empty string is what `configureAnalyzer` already means by
    /// "unload" — so a listener with no beat graph gets the tempo fallback, and
    /// one with no vocals graph gets the DSP vocal heuristic. The vocals graph is
    /// optional: the beat graph alone still plans transitions.
    ///
    /// When the manifest moves to a new model, the old file is kept as
    /// a verified fallback and stays in use until the
    /// new download hashes correctly. Losing a working graph for the length of a
    /// download is worse than any transition it plans.
    var analyzerPaths: (beat: String, vocal: String) {
        (analyzerPath(for: .beat), analyzerPath(for: .vocals))
    }

    private func analyzerPath(for id: ModelID) -> String {
        if let downloaded = installedPath(id) { return downloaded }
        let spec = spec(id)
        guard verifiedPrevious(for: spec) != nil else { return "" }
        return previousURL(for: spec).path
    }

    /// The compiled Core ML model the planner may use, with the digest of the
    /// archive it came from. Nil until both the archive and its `.mlmodelc`
    /// exist; the ONNX beat graph is unaffected either way.
    var beatCoreML: AutomixAccelerator? {
        let spec = spec(.beatCoreML)
        if installedPath(.beatCoreML) != nil,
           let model = compiledModelURL(previous: false) {
            return AutomixAccelerator(modelURL: model, identity: spec.sha256)
        }
        if let previous = verifiedPrevious(for: spec), let model = compiledModelURL(previous: true) {
            return AutomixAccelerator(modelURL: model, identity: previous.sha256)
        }
        return nil
    }

    // MARK: - Refresh

    /// Reconcile the directory with the manifest.
    ///
    /// Match bytes against the current pin or a previously verified receipt.
    /// Missing receipts never authorize unknown bytes under a fallback name.
    func refresh() async {
        ensureDirectory()
        records = loadRecords()
        var changed = removeLegacyVocals()
        await checkModelFiles()

        for id in ModelID.allCases where !status(of: id).isBusy {
            let spec = spec(id)
            let file = fileURL(for: spec)
            let part = partURL(for: spec)
            let name = previousName(for: spec)
            let fallback = previousURL(for: spec)

            // A rollback can make the parked version current again. This also
            // recovers legacy ONNX fallbacks without a receipt, but only when
            // their bytes match the pin embedded in this version of the app.
            if !hashMatches(file, spec: spec), hashMatches(fallback, spec: spec) {
                let pinned = Record(sha256: spec.sha256, bytes: spec.byteCount, installedAt: Date())
                records[name] = verifiedPrevious(for: spec) ?? pinned
                do {
                    try Self.moveIntoPlace(fallback, file)
                    records[spec.fileName] = pinned
                    records[name] = nil
                    changed = true
                } catch {
                    // The pinned fallback is still usable if the rename failed.
                }
                saveRecords()
            }

            // A crash between moving an old graph and writing installed.json
            // can leave its receipt under the original name.
            if !FileManager.default.fileExists(atPath: file.path),
               let original = records[spec.fileName],
               hashMatches(fallback, record: original) {
                records[name] = original
                records[name]?.parkedFromManifest = true
                records[spec.fileName] = nil
                saveRecords()
                changed = true
            }

            if hashMatches(file, spec: spec) {
                if !status(of: id).isInstalled { changed = true }
                recordPinned(spec)
                if id != .beatCoreML || compiledModelURL(previous: false) != nil {
                    if discardPrevious(for: spec) { changed = true }
                }
                status[id] = .installed
                continue
            }

            if FileManager.default.fileExists(atPath: file.path) {
                if let previous = records[spec.fileName], hashMatches(file, record: previous) {
                    // Keep the old receipt for every model, including ONNX.
                    // Never overwrite a valid rollback pin after a failed move.
                    if !hashMatches(fallback, spec: spec) {
                        do {
                            try Self.moveIntoPlace(file, fallback)
                            records[name] = previous
                            records[name]?.parkedFromManifest = true
                            if id == .beatCoreML { parkCompiledModel() }
                            records[spec.fileName] = nil
                            saveRecords()
                            changed = true
                        } catch {
                            // The original owns the receipt until the move succeeds.
                        }
                    }
                } else {
                    try? FileManager.default.removeItem(at: file)
                    if id == .beatCoreML {
                        try? FileManager.default.removeItem(at: compiledDestination(previous: false))
                    }
                    records[spec.fileName] = nil
                    saveRecords()
                    changed = true
                }
            }

            let hasPrevious = verifiedPrevious(for: spec) != nil
            if !hasPrevious, records[name] != nil {
                // Revoke an invalid receipt before any reconciliation, even
                // when the archive was replaced by a same-length file.
                records[name] = nil
                saveRecords()
                changed = true
            }
            if status(of: id).isInstalled || (status(of: id) == .outdated && !hasPrevious) {
                changed = true
            }

            let partSize = sizeOnDisk(of: spec.fileName + ".part")
            if partSize > 0 {
                // A part that already carries the whole file is finished except for
                // the check; anything else is a resume point.
                if partSize == spec.byteCount {
                    status[id] = .verifying
                    let epoch = compileEpochs[id, default: 0]
                    let outcome = await installVerified(part: part, spec: spec)
                    guard compileEpochs[id, default: 0] == epoch else { continue }
                    status[id] = outcome
                    if case .installed = outcome { changed = true }
                } else if partSize > spec.byteCount {
                    try? FileManager.default.removeItem(at: part)
                    status[id] = hasPrevious ? .outdated : .notInstalled
                } else {
                    status[id] = .paused(partSize)
                }
            } else {
                status[id] = hasPrevious ? .outdated : .notInstalled
            }
        }

        if await reconcileCoreML() { changed = true }
        if changed { onChanged?() }
    }

    // MARK: - Core ML bundle

    private func compiledModelURL(previous: Bool) -> URL? {
        let spec = spec(.beatCoreML)
        let name = previous ? previousName(for: spec) : spec.fileName
        let url = compiledDestination(previous: previous)
        guard let digest = records[name]?.compiledSHA256, bundleHash(of: url) == digest else {
            return nil
        }
        return url
    }

    /// A compiled bundle is a cache of the verified archive. Bind the files
    /// (including their names) to its receipt, or rebuild from the archive.
    private func bundleHash(of root: URL) -> String? {
        let manager = FileManager.default
        guard let attrs = try? manager.attributesOfItem(atPath: root.path),
              attrs[.type] as? FileAttributeType == .typeDirectory else { return nil }
        var pending = [root]
        var hasher = SHA256()
        while let directory = pending.popLast() {
            guard let names = try? manager.contentsOfDirectory(atPath: directory.path) else { return nil }
            for name in names.sorted() {
                let child = directory.appendingPathComponent(name)
                guard let attrs = try? manager.attributesOfItem(atPath: child.path),
                      let type = attrs[.type] as? FileAttributeType else { return nil }
                let relative = child.path.dropFirst(root.path.count)
                if type == .typeDirectory {
                    pending.append(child)
                    hasher.update(data: Data("dir:\(relative)\0".utf8))
                } else if type == .typeRegular, let digest = checkedHash(of: child) {
                    hasher.update(data: Data("file:\(relative)\0\(digest)".utf8))
                } else {
                    return nil
                }
            }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func compiledDestination(previous: Bool) -> URL {
        directory.appendingPathComponent(
            ModelSpec.coreMLCompiledName + (previous ? ".prev" : ""),
            isDirectory: true
        )
    }

    /// Parks the compiled bundle next to the archive it came from.
    private func parkCompiledModel() {
        let source = compiledDestination(previous: false)
        let destination = compiledDestination(previous: true)
        // The parked bundle is only ever the one for the archive just parked.
        // A stale compiled model from an older archive must not inherit the
        // new archive's digest, so the slot is cleared even when there is
        // nothing to move into it.
        try? FileManager.default.removeItem(at: destination)
        guard FileManager.default.fileExists(atPath: source.path) else { return }
        try? FileManager.default.moveItem(at: source, to: destination)
    }

    /// Bring the compiled bundle in line with what refresh found on disk.
    ///
    /// A `.mlmodelc` can disappear or be invalidated by an OS update while the
    /// verified archive is intact, so it is rebuilt from that archive rather
    /// than downloaded again. If that fails the archive stays, status reports
    /// the failure, and Automix uses rten.
    @discardableResult
    private func reconcileCoreML() async -> Bool {
        guard !status(of: .beatCoreML).isBusy else { return false }
        let spec = spec(.beatCoreML)
        var changed = false
        let previousArchive = previousURL(for: spec)
        if verifiedPrevious(for: spec) != nil {
            if compiledModelURL(previous: true) == nil {
                // The pinned model may not be the one in use, so this compile only
                // decides whether the fallback is accelerated; restore whatever the
                // reconcile found instead of claiming an install. A status that is
                // already busy belongs to another compile and is left alone.
                let prior = status(of: .beatCoreML)
                let showingProgress = !prior.isBusy
                if showingProgress { status[.beatCoreML] = .verifying }
                let epoch = compileEpochs[.beatCoreML, default: 0]
                switch await compileCoreMLArchiveAsync(previousArchive, to: compiledDestination(previous: true)) {
                case .installed:
                    // A removal that landed just before this continuation owns the
                    // status now; restoring the old one would resurrect the model.
                    guard compileEpochs[.beatCoreML, default: 0] == epoch else { return changed }
                    if showingProgress { status[.beatCoreML] = prior }
                    changed = true
                case .failed:
                    guard compileEpochs[.beatCoreML, default: 0] == epoch else { return changed }
                    if showingProgress { status[.beatCoreML] = prior }
                case .discarded:
                    return changed
                }
            }
        }
        if status(of: .beatCoreML).isInstalled, compiledModelURL(previous: false) == nil {
            status[.beatCoreML] = .verifying
            let epoch = compileEpochs[.beatCoreML, default: 0]
            switch await compileCoreMLArchiveAsync(fileURL(for: spec), to: compiledDestination(previous: false)) {
            case .installed:
                guard compileEpochs[.beatCoreML, default: 0] == epoch else { return changed }
                discardPrevious(for: spec)
                status[.beatCoreML] = .installed
                changed = true
            case .failed:
                guard compileEpochs[.beatCoreML, default: 0] == epoch else { return changed }
                status[.beatCoreML] = .failed("The beat model downloaded but could not be prepared for Core ML.")
                return true
            case .discarded:
                return changed
            }
        }
        return changed
    }

    /// Rebuild the compiled model from the verified archive, once. Called when
    /// loading fails after an OS update invalidated the `.mlmodelc`; a second
    /// failure leaves Automix on rten.
    @discardableResult
    func recompileBeatCoreML() async -> AutomixAccelerator? {
        let spec = spec(.beatCoreML)
        if status(of: .beatCoreML).isInstalled {
            let destination = compiledDestination(previous: false)
            try? FileManager.default.removeItem(at: destination)
            status[.beatCoreML] = .verifying
            let epoch = compileEpochs[.beatCoreML, default: 0]
            switch await compileCoreMLArchiveAsync(fileURL(for: spec), to: destination) {
            case .installed:
                guard compileEpochs[.beatCoreML, default: 0] == epoch else { return nil }
                status[.beatCoreML] = .installed
                return AutomixAccelerator(modelURL: destination, identity: spec.sha256)
            case .failed:
                guard compileEpochs[.beatCoreML, default: 0] == epoch else { return nil }
                status[.beatCoreML] = .failed("The beat model could not be prepared for Core ML.")
                return nil
            case .discarded:
                return nil
            }
        }
        let previousArchive = previousURL(for: spec)
        if let identity = verifiedPrevious(for: spec)?.sha256 {
            let destination = compiledDestination(previous: true)
            try? FileManager.default.removeItem(at: destination)
            let prior = status(of: .beatCoreML)
            let showingProgress = !prior.isBusy
            if showingProgress { status[.beatCoreML] = .verifying }
            let epoch = compileEpochs[.beatCoreML, default: 0]
            switch await compileCoreMLArchiveAsync(previousArchive, to: destination) {
            case .installed:
                guard compileEpochs[.beatCoreML, default: 0] == epoch else { return nil }
                if showingProgress { status[.beatCoreML] = prior }
                return AutomixAccelerator(modelURL: destination, identity: identity)
            case .failed:
                guard compileEpochs[.beatCoreML, default: 0] == epoch else { return nil }
                if showingProgress { status[.beatCoreML] = prior }
                return nil
            case .discarded:
                return nil
            }
        }
        return nil
    }

    /// Compile a verified archive for Core ML away from the main actor.
    ///
    /// Extraction and `MLModel.compileModel` take seconds on a phone; only the
    /// final rename happens back on the main actor. One job per destination: a
    /// caller that arrives mid-compile awaits the same task. The epoch check runs
    /// after the compile, so a ``remove(_:)`` that happened while it ran wins and
    /// the finished bundle is deleted instead of moved back into place.
    private func compileCoreMLArchiveAsync(_ archive: URL, to destination: URL) async -> CompileOutcome {
        let spec = spec(.beatCoreML)
        let name = archive.lastPathComponent
        let expected: String
        if name == spec.fileName, hashMatches(archive, spec: spec) {
            expected = spec.sha256
        } else if name == previousName(for: spec), let previous = verifiedPrevious(for: spec) {
            expected = previous.sha256
        } else {
            return .failed
        }
        let key = destination.path
        if let running = compiles[key] { return await running.task.value }
        let token = UUID()
        let epoch = compileEpochs[.beatCoreML, default: 0]
        let compiler = compileCoreML
        let scratch = destination.deletingLastPathComponent()
            .appendingPathComponent(".compile-\(token.uuidString)", isDirectory: true)
        let snapshot = destination.deletingLastPathComponent()
            .appendingPathComponent(".archive-\(token.uuidString).aar")
        let task = Task { @MainActor () -> CompileOutcome in
            let compiled = await Task.detached(priority: .utility) {
                // Compile exactly the bytes verified here. A simultaneous
                // install or removal may change the public archive path.
                let manager = FileManager.default
                defer { try? manager.removeItem(at: snapshot) }
                do {
                    try manager.copyItem(at: archive, to: snapshot)
                    let attrs = try manager.attributesOfItem(atPath: snapshot.path)
                    guard attrs[.type] as? FileAttributeType == .typeRegular,
                          Self.hash(of: snapshot) == expected else { return false }
                    return compiler(snapshot, scratch)
                } catch {
                    return false
                }
            }.value
            // Back on the main actor: the directory the bundle belongs in is only
            // touched after the compiler is done, so the rename is a quick one.
            guard compileEpochs[.beatCoreML, default: 0] == epoch else {
                try? FileManager.default.removeItem(at: scratch)
                return .discarded
            }
            guard compiled, records[name]?.sha256 == expected, checkedHash(of: archive) == expected else {
                try? FileManager.default.removeItem(at: scratch)
                return .failed
            }
            do {
                try? FileManager.default.removeItem(at: destination)
                try FileManager.default.moveItem(at: scratch, to: destination)
                guard let digest = bundleHash(of: destination) else {
                    try? FileManager.default.removeItem(at: destination)
                    return .failed
                }
                records[name]?.compiledSHA256 = digest
                saveRecords()
                return .installed
            } catch {
                try? FileManager.default.removeItem(at: scratch)
                return .failed
            }
        }
        compiles[key] = CompileJob(token: token, task: task)
        let outcome = await task.value
        if compiles[key]?.token == token { compiles[key] = nil }
        return outcome
    }

    // MARK: - Download

    /// Download in the background, cancelable through ``cancel(_:)``.
    func start(_ id: ModelID, allowMetered: Bool) {
        guard !status(of: id).isBusy, !status(of: id).isInstalled else { return }
        guard tasks[id] == nil else { return }
        let token = UUID()
        let task = Task { [weak self] in
            guard let self, self.tasks[id]?.token == token else { return }
            await self.download(id, allowMetered: allowMetered)
            if self.tasks[id]?.token == token { self.tasks[id] = nil }
        }
        tasks[id] = (token, task)
    }

    /// The download itself.
    ///
    /// Bytes are written to the part file as they arrive rather than assembled in a
    /// system temporary file, which is what makes a dropped connection resumable:
    /// the truncated transfer is the part file, and the next attempt asks for
    /// `bytes=<n>-` and carries on. Waiting for the whole body and only then writing
    /// it would mean a 23.5 MB download that fails at 23 MB starts over.
    func download(_ id: ModelID, allowMetered: Bool) async {
        let spec = spec(id)
        guard !status(of: id).isInstalled else { return }
        guard !status(of: id).isBusy, !Task.isCancelled else { return }
        let transfer = UUID()
        transfers[id] = transfer
        defer {
            if transfers[id] == transfer { transfers[id] = nil }
        }

        guard allowMetered else {
            status[id] = .blockedByWifi
            return
        }

        ensureDirectory()
        // A verified archive whose compilation failed leaves the download done:
        // retry the compile instead of transferring the archive again.
        if id == .beatCoreML, spec.byteCount > 0,
           hashMatches(fileURL(for: spec), spec: spec) {
            recordPinned(spec)
            status[id] = .verifying
            let destination = compiledDestination(previous: false)
            try? FileManager.default.removeItem(at: destination)
            let epoch = compileEpochs[.beatCoreML, default: 0]
            switch await compileCoreMLArchiveAsync(fileURL(for: spec), to: destination) {
            case .installed:
                guard compileEpochs[.beatCoreML, default: 0] == epoch else { return }
                discardPrevious(for: spec)
                status[id] = .installed
                onChanged?()
            case .failed:
                guard compileEpochs[.beatCoreML, default: 0] == epoch else { return }
                status[id] = .failed("The beat model could not be prepared for Core ML.")
            case .discarded:
                return
            }
            return
        }
        let part = partURL(for: spec)
        var existing = sizeOnDisk(of: spec.fileName + ".part")

        if existing > spec.byteCount {
            try? FileManager.default.removeItem(at: part)
            existing = 0
        }
        if existing == spec.byteCount {
            status[id] = .verifying
            let outcome = await installVerified(part: part, spec: spec)
            guard transfers[id] == transfer else { return }
            status[id] = outcome
            if case .installed = outcome { onChanged?() }
            return
        }

        status[id] = .downloading(spec.byteCount > 0 ? Double(existing) / Double(spec.byteCount) : 0)

        var request = URLRequest(url: spec.url)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if existing > 0 {
            request.setValue("bytes=\(existing)-", forHTTPHeaderField: "Range")
        }

        let delegate = PartWriter(
            part: part,
            append: existing > 0,
            initial: existing,
            limit: spec.byteCount,
            onProgress: { [weak self] reached in
                Task { @MainActor in self?.noteProgress(id, transfer: transfer, bytes: reached) }
            }
        )
        let session = Self.makeSession(delegate: delegate)
        defer { session.finishTasksAndInvalidate() }
        let task = session.dataTask(with: request)

        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    delegate.attach(continuation)
                    task.resume()
                }
            } onCancel: {
                task.cancel()
            }

            guard transfers[id] == transfer else { return }
            status[id] = .verifying
            let outcome = await installVerified(part: part, spec: spec)
            guard transfers[id] == transfer else { return }
            status[id] = outcome
            if case .installed = outcome { onChanged?() }
        } catch is CancellationError {
            guard transfers[id] == transfer else { return }
            let reached = sizeOnDisk(of: spec.fileName + ".part")
            status[id] = reached > 0 ? .paused(reached) : .notInstalled
        } catch let error as URLError where error.code == .cancelled {
            guard transfers[id] == transfer else { return }
            let reached = sizeOnDisk(of: spec.fileName + ".part")
            status[id] = reached > 0 ? .paused(reached) : .notInstalled
        } catch {
            guard transfers[id] == transfer else { return }
            let reached = sizeOnDisk(of: spec.fileName + ".part")
            status[id] = .failed(
                reached > 0
                    ? "\(error.localizedDescription) · \(Self.bytes(reached)) kept, try again to resume"
                    : error.localizedDescription
            )
        }
    }

    func cancel(_ id: ModelID) {
        tasks[id]?.task.cancel()
        tasks[id] = nil
    }

    func cancelAll() {
        for id in ModelID.allCases { cancel(id) }
    }

    // MARK: - Manage

    /// Delete the installed graph (and any partial transfer) for one model.
    func remove(_ id: ModelID) {
        transfers[id] = nil
        cancel(id)
        let spec = spec(id)
        try? FileManager.default.removeItem(at: fileURL(for: spec))
        try? FileManager.default.removeItem(at: partURL(for: spec))
        try? FileManager.default.removeItem(
            at: directory.appendingPathComponent(previousName(for: spec), isDirectory: false)
        )
        if id == .beatCoreML {
            // A compile still running was started from bytes the listener just
            // removed. Bump the epoch so its result is discarded, and drop the
            // in-flight entries so a later install compiles the new archive
            // instead of joining a job the removal has already invalidated.
            compileEpochs[id, default: 0] += 1
            compiles[compiledDestination(previous: false).path] = nil
            compiles[compiledDestination(previous: true).path] = nil
            try? FileManager.default.removeItem(at: compiledDestination(previous: false))
            try? FileManager.default.removeItem(at: compiledDestination(previous: true))
        }
        records[previousName(for: spec)] = nil
        records[spec.fileName] = nil
        checkedFiles.removeAll()
        saveRecords()
        status[id] = .notInstalled
        onChanged?()
    }

    /// Recompute the hash from disk. `false` means the file was not usable and has
    /// been removed, so nothing downstream should be pointed at it.
    @discardableResult
    func verify(_ id: ModelID) async -> Bool {
        guard !status(of: id).isBusy else { return false }
        checkedFiles.removeAll()
        let spec = spec(id)
        let file = fileURL(for: spec)
        guard FileManager.default.fileExists(atPath: file.path) else {
            let hasPrevious = verifiedPrevious(for: spec) != nil
            status[id] = hasPrevious ? .outdated : .notInstalled
            if !hasPrevious {
                records[previousName(for: spec)] = nil
                saveRecords()
            }
            onChanged?()
            return hasPrevious
        }
        status[id] = .verifying
        if hashMatches(file, spec: spec) {
            recordPinned(spec)
            if id == .beatCoreML, compiledModelURL(previous: false) == nil {
                let epoch = compileEpochs[.beatCoreML, default: 0]
                switch await compileCoreMLArchiveAsync(file, to: compiledDestination(previous: false)) {
                case .installed:
                    guard compileEpochs[.beatCoreML, default: 0] == epoch else { return false }
                case .failed:
                    guard compileEpochs[.beatCoreML, default: 0] == epoch else { return false }
                    status[id] = .failed("The beat model could not be prepared for Core ML.")
                    return false
                case .discarded:
                    return false
                }
            }
            discardPrevious(for: spec)
            status[id] = .installed
            onChanged?()
            return true
        }
        try? FileManager.default.removeItem(at: file)
        if id == .beatCoreML {
            try? FileManager.default.removeItem(at: compiledDestination(previous: false))
        }
        records[spec.fileName] = nil
        saveRecords()
        // A verified old graph is not "not usable"; the analyser can stay on it.
        if isUsingPreviousGraph(id) {
            status[id] = .outdated
            onChanged?()
            return true
        }
        status[id] = .failed("The downloaded file did not match its checksum and was removed.")
        onChanged?()
        return false
    }

    // MARK: - Progress

    private func noteProgress(_ id: ModelID, transfer: UUID, bytes: Int64) {
        guard transfers[id] == transfer, case .downloading = status(of: id) else { return }
        let total = spec(id).byteCount
        guard total > 0 else { return }
        status[id] = .downloading(min(1, max(0, Double(bytes) / Double(total))))
    }

    // MARK: - Files

    private func fileURL(for spec: ModelSpec) -> URL {
        directory.appendingPathComponent(spec.fileName, isDirectory: false)
    }

    private func partURL(for spec: ModelSpec) -> URL {
        directory.appendingPathComponent(spec.fileName + ".part", isDirectory: false)
    }

    /// The graph this store used under a previous manifest; it stays in use until
    /// the current graph hashes correctly.
    private func previousName(for spec: ModelSpec) -> String {
        spec.fileName + ".prev"
    }

    private func previousURL(for spec: ModelSpec) -> URL {
        directory.appendingPathComponent(previousName(for: spec), isDirectory: false)
    }

    private func verifiedPrevious(for spec: ModelSpec) -> Record? {
        guard let record = records[previousName(for: spec)] else { return nil }
        // Old Core ML receipts were sometimes synthesized from an unknown
        // archive itself. Such receipts only qualify with an independent pin.
        if spec.id == .beatCoreML, record.parkedFromManifest != true {
            let known = ModelSpec.beatCoreML
            guard (record.sha256 == known.sha256 && record.bytes == known.byteCount)
                || (record.sha256 == spec.sha256 && record.bytes == spec.byteCount)
            else { return nil }
        }
        return hashMatches(previousURL(for: spec), record: record) ? record : nil
    }

    private func recordPinned(_ spec: ModelSpec) {
        if let existing = records[spec.fileName],
           existing.sha256 == spec.sha256, existing.bytes == spec.byteCount { return }
        records[spec.fileName] = Record(sha256: spec.sha256, bytes: spec.byteCount, installedAt: Date())
        saveRecords()
    }

    /// Keep the last working accelerator through both download and compilation.
    @discardableResult
    private func discardPrevious(for spec: ModelSpec) -> Bool {
        let previous = previousURL(for: spec)
        let name = previousName(for: spec)
        let changed = records[name] != nil || FileManager.default.fileExists(atPath: previous.path)
        try? FileManager.default.removeItem(at: previous)
        if spec.id == .beatCoreML {
            try? FileManager.default.removeItem(at: compiledDestination(previous: true))
        }
        if records.removeValue(forKey: name) != nil { saveRecords() }
        return changed
    }

    /// The vocals graph this store used to download (113 MB, UMX-L). It is gone:
    /// the current graph is `vocals_umxhq_int8.onnx`, so this suffix loop cannot
    /// touch it. The old download, its resume file, its fallback and its record
    /// are removed once, freeing the space.
    static let legacyVocalsFileName = "vocals_umxhq.onnx"

    @discardableResult
    private func removeLegacyVocals() -> Bool {
        var changed = false
        for suffix in ["", ".part", ".prev"] {
            let name = Self.legacyVocalsFileName + suffix
            let url = directory.appendingPathComponent(name, isDirectory: false)
            if FileManager.default.fileExists(atPath: url.path) {
                try? FileManager.default.removeItem(at: url)
                changed = true
            }
            if records[name] != nil {
                records[name] = nil
                changed = true
            }
        }
        if changed { saveRecords() }
        return changed
    }

    private func ensureDirectory() {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var url = directory
        try? url.setResourceValues(values)
    }

    private func sizeOnDisk(of name: String) -> Int64 {
        let url = directory.appendingPathComponent(name, isDirectory: false)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            return 0
        }
        if isDirectory.boolValue {
            // A compiled model is a directory of weights; its own metadata size
            // says nothing about what it occupies.
            guard let enumerator = FileManager.default.enumerator(
                at: url,
                includingPropertiesForKeys: [.fileSizeKey]
            ) else { return 0 }
            var total: Int64 = 0
            while let entry = enumerator.nextObject() as? URL {
                let size = (try? entry.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                total += Int64(size)
            }
            return total
        }
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes?[.size] as? NSNumber)?.int64Value ?? 0
    }

    /// Move a verified part into place, record it, and report the resulting status.
    private func installVerified(part: URL, spec: ModelSpec) async -> Status {
        guard sizeOnDisk(of: spec.fileName + ".part") == spec.byteCount else {
            return .failed("The download was incomplete.")
        }
        guard hashMatches(part, spec: spec) else {
            try? FileManager.default.removeItem(at: part)
            return .failed("The downloaded file did not match its checksum and was removed.")
        }
        let destination = fileURL(for: spec)
        do {
            if FileManager.default.fileExists(atPath: destination.path) {
                // One filesystem operation: the pinned name never disappears, so a
                // running analyser cannot look up a path that does not exist.
                _ = try FileManager.default.replaceItemAt(destination, withItemAt: part)
            } else {
                // The migration case: the old graph was parked as `.prev` during
                // refresh, so this is a plain rename on the same volume.
                try FileManager.default.moveItem(at: part, to: destination)
            }
        } catch {
            return .failed(error.localizedDescription)
        }
        recordPinned(spec)
        if spec.id == .beatCoreML {
            // The archive is verified, but the planner needs the compiled
            // bundle. Rebuild it here so an install is usable in this session.
            let epoch = compileEpochs[.beatCoreML, default: 0]
            switch await compileCoreMLArchiveAsync(destination, to: compiledDestination(previous: false)) {
            case .installed:
                guard compileEpochs[.beatCoreML, default: 0] == epoch else { return .notInstalled }
            case .discarded:
                // remove() already cleared the archive and its record; this
                // install must not put either back.
                return .notInstalled
            case .failed:
                guard compileEpochs[.beatCoreML, default: 0] == epoch else { return .notInstalled }
                return .failed("The beat model downloaded but could not be prepared for Core ML.")
            }
        }
        discardPrevious(for: spec)
        return .installed
    }

    private func hashMatches(_ url: URL, spec: ModelSpec) -> Bool {
        spec.byteCount > 0 && checkedHash(of: url, size: spec.byteCount) == spec.sha256
    }

    private func hashMatches(_ url: URL, record: Record) -> Bool {
        record.bytes > 0 && checkedHash(of: url, size: record.bytes) == record.sha256
    }

    /// A full install is about 65 MB. Read the graphs off the main actor at
    /// launch. Each lookup checks the file identity again after this await.
    private func checkModelFiles() async {
        let candidates = ModelID.allCases.flatMap { id -> [(URL, [Int64])] in
            let spec = spec(id)
            let current = records[spec.fileName]?.bytes ?? 0
            let previous = records[previousName(for: spec)]?.bytes ?? 0
            return [
                (fileURL(for: spec), [spec.byteCount, current]),
                (previousURL(for: spec), [spec.byteCount, previous, current]),
                (partURL(for: spec), [spec.byteCount])
            ]
        }
        checkedFiles = await Task.detached(priority: .utility) {
            var checked: [String: (stamp: FileStamp, sha256: String)] = [:]
            for (url, sizes) in candidates {
                guard let stamp = Self.fileStamp(url), stamp.size > 0, sizes.contains(stamp.size),
                      let digest = Self.hash(of: url), Self.fileStamp(url) == stamp else { continue }
                checked[url.path] = (stamp, digest)
            }
            return checked
        }.value
    }

    private nonisolated static func fileStamp(_ url: URL) -> FileStamp? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              attrs[.type] as? FileAttributeType == .typeRegular,
              let device = attrs[.systemNumber] as? NSNumber,
              let inode = attrs[.systemFileNumber] as? NSNumber,
              let size = attrs[.size] as? NSNumber,
              let modified = attrs[.modificationDate] as? Date else { return nil }
        return FileStamp(device: device.uint64Value, inode: inode.uint64Value,
                         size: size.int64Value, modified: modified)
    }

    private func checkedHash(of url: URL, size: Int64? = nil) -> String? {
        guard let stamp = Self.fileStamp(url), size == nil || size == stamp.size else { return nil }
        if let cached = checkedFiles[url.path], stamp == cached.stamp { return cached.sha256 }
        guard let digest = Self.hash(of: url), Self.fileStamp(url) == stamp else { return nil }
        checkedFiles[url.path] = (stamp, digest)
        return digest
    }

    private nonisolated static func hash(of url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        do {
            while let chunk = try handle.read(upToCount: 4 * 1024 * 1024), !chunk.isEmpty {
                hasher.update(data: chunk)
            }
        } catch {
            return nil
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Core ML compiler

    /// Extract the archive in a private directory, compile its package, and
    /// move the result into place. The archive itself stays: an OS update can
    /// invalidate the compiled model, and the verified bytes are the repair.
    nonisolated static func compileCoreMLArchive(from archive: URL, to destination: URL) -> Bool {
        let work = FileManager.default.temporaryDirectory
            .appendingPathComponent("bitchord-coreml-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: work) }
        do {
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            try extractAppleArchive(archive, into: work)
            guard let package = coreMLPackage(in: work) else {
                throw AutomixModelError.noModelInArchive
            }
            let compiled = try MLModel.compileModel(at: package)
            // Only the returned bundle belongs to this invocation.
            defer { try? FileManager.default.removeItem(at: compiled) }
            try moveIntoPlace(compiled, destination)
            return true
        } catch {
            os_log(.error, log: automixModelLog, "Automix Core ML: %{public}@", error.localizedDescription)
            return false
        }
    }

    /// `aa archive` compresses by default and the release asset may be plain;
    /// try the plain read first, then the compressed one from an empty
    /// directory so a partial attempt cannot leak into the retry.
    nonisolated static func extractAppleArchive(_ archive: URL, into directory: URL) throws {
        do {
            try extractArchive(archive, into: directory, compressed: false)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try extractArchive(archive, into: directory, compressed: true)
        }
    }

    nonisolated private static func extractArchive(
        _ archive: URL,
        into directory: URL,
        compressed: Bool
    ) throws {
        guard let bytes = ArchiveByteStream.fileStream(
            path: FilePath(archive.path),
            mode: .readOnly,
            options: [],
            permissions: FilePermissions(rawValue: 0o644)
        ) else {
            throw AutomixModelError.extractionFailed
        }
        defer { try? bytes.close() }

        let source: ArchiveByteStream
        if compressed {
            guard let decompressed = ArchiveByteStream.decompressionStream(readingFrom: bytes) else {
                throw AutomixModelError.extractionFailed
            }
            source = decompressed
        } else {
            source = bytes
        }
        defer { if compressed { try? source.close() } }

        guard let archiveStream = ArchiveStream.decodeStream(readingFrom: source) else {
            throw AutomixModelError.extractionFailed
        }
        defer { try? archiveStream.close() }
        guard let extractStream = ArchiveStream.extractStream(
            extractingTo: FilePath(directory.path),
            flags: [.ignoreOperationNotPermitted]
        ) else {
            throw AutomixModelError.extractionFailed
        }
        defer { try? extractStream.close() }
        _ = try ArchiveStream.process(readingFrom: archiveStream, writingTo: extractStream)
    }

    nonisolated private static func coreMLPackage(in directory: URL) -> URL? {
        let expected = directory.appendingPathComponent(ModelSpec.coreMLPackageName, isDirectory: true)
        if FileManager.default.fileExists(atPath: expected.path) { return expected }
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: nil
        ) else { return nil }
        while let entry = enumerator.nextObject() as? URL {
            if entry.pathExtension == "mlpackage" { return entry }
        }
        return nil
    }

    nonisolated private static func moveIntoPlace(_ source: URL, _ destination: URL) throws {
        if FileManager.default.fileExists(atPath: destination.path) {
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: source)
        } else {
            try FileManager.default.moveItem(at: source, to: destination)
        }
    }

    // MARK: - Sidecar

    private var recordsURL: URL {
        directory.appendingPathComponent("installed.json", isDirectory: false)
    }

    private func loadRecords() -> [String: Record] {
        guard let data = try? Data(contentsOf: recordsURL) else { return [:] }
        return (try? JSONDecoder().decode([String: Record].self, from: data)) ?? [:]
    }

    private func saveRecords() {
        guard let data = try? JSONEncoder().encode(records) else { return }
        try? data.write(to: recordsURL, options: .atomic)
    }

    // MARK: - Formatting

    static func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }
}

enum AutomixModelError: LocalizedError {
    case badStatus(Int)
    case extractionFailed
    case noModelInArchive

    var errorDescription: String? {
        switch self {
        case .badStatus(let code):
            return "The model server answered \(code). Try again in a moment."
        case .extractionFailed:
            return "The Core ML archive could not be opened."
        case .noModelInArchive:
            return "The Core ML archive did not contain a model."
        }
    }
}

/// Writes a response body onto the part file as it arrives, and reports progress.
///
/// A `URLSessionDataDelegate` rather than `URLSession.download(for:)` for one
/// reason: the download API only hands over a file once the body is complete, so an
/// interrupted transfer leaves nothing behind to resume from. Here every chunk is on
/// disk the moment it is received, which is what makes "Try again" continue a
/// 23.5 MB download instead of restarting it.
///
/// The response decides the file's fate: `206` appends to what is already there, and
/// `200` — a server that ignored the range — means the bytes on disk are the wrong
/// bytes and the file starts again from zero.
// The delegate queue serializes file I/O. The lock also protects state shared
// with the task attaching its continuation outside that queue.
private final class PartWriter: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let part: URL
    private let append: Bool
    private let limit: Int64
    private let onProgress: @Sendable (Int64) -> Void

    private let lock = NSLock()
    private var handle: FileHandle?
    private var opened = false
    private var written: Int64 = 0
    private var base: Int64
    private var continuation: CheckedContinuation<Void, Error>?
    private var finished: Result<Void, Error>?

    init(part: URL, append: Bool, initial: Int64, limit: Int64,
         onProgress: @escaping @Sendable (Int64) -> Void) {
        self.part = part
        self.append = append
        self.base = initial
        self.limit = limit
        self.onProgress = onProgress
    }

    /// Hand the delegate the continuation the transfer will resolve. A delegate can
    /// finish before this is called — a refused request does exactly that — so the
    /// result is parked and delivered on attach rather than dropped.
    func attach(_ continuation: CheckedContinuation<Void, Error>) {
        lock.lock()
        if let finished {
            lock.unlock()
            continuation.resume(with: finished)
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    private func finish(_ result: Result<Void, Error>) {
        lock.lock()
        if let continuation {
            self.continuation = nil
            lock.unlock()
            continuation.resume(with: result)
        } else if finished == nil {
            // Parked for a continuation that has not been attached yet. A second
            // result — the task's own completion after a cancelled 416 — is dropped
            // rather than replacing the first.
            finished = result
            lock.unlock()
        } else {
            lock.unlock()
        }
    }

    // MARK: URLSessionDataDelegate

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 || code == 206 || code == 416 else {
            completionHandler(.cancel)
            finish(.failure(AutomixModelError.badStatus(code)))
            return
        }

        lock.lock()
        if code == 416 {
            // Nothing more to send: whatever is on disk is what there is, and the
            // checksum is the only thing that gets to judge it.
            lock.unlock()
            completionHandler(.cancel)
            finish(.success(()))
            return
        }
        // Reject a known oversized body before truncating a valid resume file.
        // Chunked responses are bounded again immediately before every write.
        let remaining = code == 200 ? limit : limit - base
        guard response.expectedContentLength <= remaining else {
            lock.unlock()
            finish(.failure(URLError(.dataLengthExceedsMaximum)))
            completionHandler(.cancel)
            return
        }
        if code == 200 {
            // A full body where a range was asked for: start the file over.
            base = 0
            written = 0
            openHandle(truncate: true)
        } else {
            openHandle(truncate: !append)
        }
        let ready = handle != nil
        lock.unlock()

        guard ready else {
            finish(.failure(URLError(.cannotOpenFile)))
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        guard Int64(data.count) <= limit - base - written else {
            lock.unlock()
            finish(.failure(URLError(.dataLengthExceedsMaximum)))
            dataTask.cancel()
            return
        }
        let target = handle
        written += Int64(data.count)
        let reached = base + written
        lock.unlock()

        guard let target else { return }
        do {
            try target.write(contentsOf: data)
        } catch {
            finish(.failure(error))
            dataTask.cancel()
            return
        }
        onProgress(reached)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        closeHandle()
        if let error {
            finish(.failure(error))
        } else {
            finish(.success(()))
        }
    }

    /// Caller holds ``lock``.
    private func openHandle(truncate: Bool) {
        guard !opened else { return }
        opened = true
        if let attributes = try? FileManager.default.attributesOfItem(atPath: part.path),
           attributes[.type] as? FileAttributeType != .typeRegular { return }
        if truncate {
            guard FileManager.default.createFile(atPath: part.path, contents: nil) else { return }
            base = 0
        }
        guard let file = try? FileHandle(forWritingTo: part) else { return }
        if !truncate {
            guard (try? file.seekToEnd()) == UInt64(base) else {
                try? file.close()
                return
            }
        }
        handle = file
    }

    private func closeHandle() {
        lock.lock()
        let file = handle
        handle = nil
        lock.unlock()
        try? file?.close()
    }
}
