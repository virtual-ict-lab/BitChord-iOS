import Foundation

/// Format of the accepted audio source. A mixer statistics poll has no track
/// identifier and can already describe the incoming voice during a transition.
struct PlayingSourceQuality: Equatable {
    let entryID: String
    let source: String
    let codec: String
    let sampleRate: UInt32
    let bitDepth: UInt32
    let kbps: UInt32

    func matches(entryID: String?, loadedID: String?, source: String?) -> Bool {
        self.entryID == entryID && self.entryID == loadedID && !self.source.isEmpty && self.source == source
    }

    func description(locale: Locale, lossless: String) -> String? {
        let name = codec.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = name.lowercased()
        let losslessCodec = ["flac", "alac", "pcm", "pcm float"].contains(normalized)
        var fields: [String] = []
        if !name.isEmpty, normalized != "unknown" {
            // The system renderer confirms E-AC-3. A provider's JOC declaration
            // alone cannot confirm Atmos metadata in the selected audio track.
            let codecLabel = normalized == "eac3-joc" ? "E-AC-3" : name
            fields.append(losslessCodec ? "\(codecLabel) (\(lossless))" : codecLabel)
        }
        if losslessCodec, bitDepth > 0 { fields.append("\(bitDepth)-bit") }
        // Lossy streams may report their nominal source rate. A local file for
        // which no bitrate was supplied still has a useful decoded sample rate.
        if !losslessCodec, kbps > 0 { fields.append("≈\(kbps) kbps") }
        if sampleRate > 0 {
            let khz = (Double(sampleRate) / 1_000).formatted(.number.locale(locale).precision(.fractionLength(0...3)).grouping(.never))
            fields.append("\(khz) kHz")
        }
        if losslessCodec, kbps > 0 { fields.append("≈\(kbps) kbps") }
        if fields.isEmpty { return nil }
        return fields.joined(separator: " · ")
    }

    static func advertisedBitrate(_ kbps: Int) -> UInt32 { UInt32(exactly: kbps) ?? 0 }

    /// AVFoundation uses floating point numbers for e.g. estimatedDataRate.
    /// Absent, nonfinite, or out-of-range metadata must not trap a conversion.
    static func wholeMeasurement(_ value: Double) -> UInt32 {
        guard value.isFinite, value > 0, value <= Double(UInt32.max) else { return 0 }
        return UInt32(value)
    }
}
