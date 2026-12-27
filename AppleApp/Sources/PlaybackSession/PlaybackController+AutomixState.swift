import Foundation
import BitChordShared
import os
#if os(iOS)
import UIKit
#if DEBUG
import AVFoundation
#endif
#else
import AppKit
#endif

// AutoMix UI state: the adopted plan, the smart window, and artwork.
extension PlaybackController {
    func adoptAutomixPlan(_ plan: TransitionPlanRec) {
        pendingAutomixPlan = plan
        let rateNote = abs(plan.playbackRate - 1) > 0.001
            ? String(format: " @%.3fx", plan.playbackRate)
            : ""
        analysisTier = Self.tierName(plan) + rateNote
        let visibleReason = Self.displayAutomixReason(plan.reason)
        transitionReason = visibleReason.isEmpty ? nil : visibleReason
        let sources = lastAutomixAnalysisSources()
        if sources.count >= 2 {
            analysisSources = "\(sources[0]) → \(sources[1])"
        } else if let only = sources.first, !only.isEmpty {
            analysisSources = only
        } else {
            analysisSources = nil
        }
        automixCueSeconds = plan.cueSeconds
        publishSmartWindow()
    }

    nonisolated static func displayAutomixReason(_ reason: String) -> String {
        guard reason.hasPrefix("safety:") else { return reason }
        return String(reason.dropFirst("safety:".count)).trimmingCharacters(in: .whitespaces)
    }

    func publishSmartWindow() {
        guard automixEnabled, let plan = pendingAutomixPlan, duration > 0 else {
            smartTransitionWindow = nil
            return
        }
        let fade = plan.fadeSeconds > 0
            ? plan.fadeSeconds
            : Double(PlatformSettings.shared.getInt(key: "crossfade_seconds", default: 0))
        guard fade > 0, Self.isRealMix(plan) else {
            smartTransitionWindow = nil
            return
        }
        // Match the mixer's authoritative analysed anchor; it can finish
        // before the file ends. Zero denotes the initial duration-based plan.
        let endSeconds = plan.transitionEndSeconds.isFinite && plan.transitionEndSeconds > 0
            ? min(duration, plan.transitionEndSeconds) : duration
        let start = max(0, (endSeconds - fade) / duration)
        let end = min(1, endSeconds / duration)
        smartTransitionWindow = end > start ? TransitionWindow(start: start, end: end) : nil
    }

    func beginSmartMixIfNeeded() {
        smartTransitionWindow = nil
        guard let plan = pendingAutomixPlan, Self.isRealMix(plan) else {
            smartMixInProgress = false
            mixFadeUntil = nil
            pendingAutomixPlan = nil
            analysisTier = nil
            return
        }
        smartMixInProgress = true
        let fade = plan.fadeSeconds > 0 ? plan.fadeSeconds : 6
        mixFadeUntil = Date().addingTimeInterval(fade)
        pendingAutomixPlan = nil
    }

    /// Whether this plan is a real transition rather than the no-analysis
    /// fallback.
    ///
    /// Was `cueSeconds > 0.05 || |playbackRate − 1| > 0.01`, which was a proxy
    /// for "the planner found something". It stopped being one: a mix-in at the
    /// top of the record is now the *correct* answer, so a well-planned
    /// transition can legitimately arrive with a cue of zero and no tempo
    /// stretch — and this read that as "no mix" and dropped the transition
    /// marker and the label, for a transition that was about to be rendered.
    ///
    /// The style used to be the only signal, which left a plain crossfade —
    /// the one a partial analysis actually plays — invisible to the upgrade
    /// guard. Any ramp of a second or more is a transition the quality swap
    /// must not cut across.
    private static func isRealMix(_ plan: TransitionPlanRec) -> Bool {
        switch plan.style {
        case .djBlend, .djFilter, .echoOut, .loopRoll, .reverbWash, .dropCut, .texture, .brake: return true
        case .equalPower, .gapless: return plan.fadeSeconds >= 1
        }
    }

    nonisolated static func tierName(_ plan: TransitionPlanRec) -> String {
        switch plan.style {
        case .djBlend: return "beatmatched blend"
        case .djFilter: return "filter ride"
        case .gapless: return "gapless"
        case .equalPower: return "crossfade"
        case .echoOut: return "echo out"
        case .loopRoll: return "loop roll"
        case .reverbWash: return "reverb wash"
        case .dropCut: return "cut on the one"
        case .texture: return "texture sweep"
        case .brake: return "tape stop"
        }
    }

    func retryArtworkAfterNetworkChange() {
        guard let pending = pendingArtworkRetry, NetworkQuality.shared.connected,
              NetworkQuality.shared.pathChanges != pending.networkGeneration,
              let entry = current, entry.id == pending.id, playGeneration == pending.selection,
              loadedSourcePath == pending.path else { return }
        refreshArtwork(entry, sourcePath: pending.path, retryAfterNetworkChange: true)
    }

    func refreshArtwork(_ entry: QueueEntry, sourcePath: String, retryAfterNetworkChange: Bool = false) {
        artworkRefreshTask?.cancel()
        let selection = playGeneration
        pendingArtworkRetry = nil
        let networkGeneration = NetworkQuality.shared.pathChanges
        let local = sourcePath.hasPrefix("/") ? LocalArtwork.reference(path: sourcePath) : nil
        artworkRefreshTask = Task { [weak self] in
            guard let self else { return }
            var entry = entry
            // Old queue snapshots only stored the local reference. Recover the URL
            // from metadata belonging to this recording before reading its old cover.
            func catalogueURL(_ value: String?) -> String? {
                guard let value, let url = URL(string: value),
                      ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host?.isEmpty == false else { return nil }
                return value
            }
            entry.publicArtworkURL = catalogueURL(entry.publicArtworkURL)
            if entry.publicArtworkURL == nil, let ref = entry.thumbnailUrl,
               LocalArtwork.isReference(ref) {
                var candidate: String?
                if let asset = DownloadStore.shared.asset(for: entry),
                   asset.entry.id == entry.id || (entry.isLocal && asset.path == entry.source) {
                    candidate = catalogueURL(asset.entry.publicArtworkURL) ?? catalogueURL(asset.entry.thumbnailUrl)
                }
                if candidate == nil,
                   !entry.isLocal, let path = URL(string: ref)?.path,
                   let manifest = await StreamFileCache.shared.metadata(at: path),
                   let original = manifest.entry, original.id == entry.id {
                    candidate = catalogueURL(original.publicArtworkURL) ?? catalogueURL(original.thumbnailUrl)
                }
                if candidate == nil {
                    let metadataID = entry.isLocal
                        ? DownloadStore.shared.selectedYouTubeVideoId(for: entry.source) : entry.id
                    if let metadataID {
                        candidate = catalogueURL(ListeningStore.shared.trackMetadata()[metadataID]?.art)
                    }
                }
                if let candidate {
                    entry.publicArtworkURL = candidate
                }
            }
            guard !Task.isCancelled, self.current?.id == entry.id,
                  self.playGeneration == selection, self.loadedSourcePath == sourcePath else { return }
            if let recovered = entry.publicArtworkURL, self.current?.publicArtworkURL != recovered {
                self.current?.publicArtworkURL = recovered
                if self.queue.indices.contains(self.playingIndex), self.queue[self.playingIndex].id == entry.id {
                    self.queue[self.playingIndex].publicArtworkURL = recovered
                }
                self.persistSession()
                if self.isPlaying { self.publishPresence() }
            }
            guard let raw = entry.publicArtworkURL ?? entry.thumbnailUrl ?? local, !raw.isEmpty else { return }
            let target = SharedArtwork.pixelHint(raw) == nil ? 0 : SharedArtwork.maximumPixels
            let headers = WebDavBridge.shared.playbackHeaders(fileUrl: raw)
            // Only a local-only cover can be identified by its file path alone.
            let isLocalCover = LocalArtwork.isReference(raw)
            let owner = isLocalCover ? (URL(string: raw)?.path ?? sourcePath) : sourcePath
            let store = OfflineArtworkStore.shared
            let key = OfflineArtworkStore.key(url: raw, headers: headers)
            var saved = await store.data(audioPath: owner, matchingKey: isLocalCover ? nil : key)
            guard !Task.isCancelled else { return }
            var bestAvailable = false
            if let saved { bestAvailable = await store.satisfies(saved, url: raw, headers: headers, minimumPixels: target) }
            if !bestAvailable && !isLocalCover {
                if let cached = await store.cachedData(url: raw, headers: headers),
                   saved == nil || (OfflineArtworkStore.pixels(cached) ?? 0) > (saved.flatMap(OfflineArtworkStore.pixels) ?? 0) {
                    saved = cached
                    bestAvailable = await store.satisfies(cached, url: raw, headers: headers, minimumPixels: target)
                }
                if !bestAvailable, !Task.isCancelled, NetworkQuality.shared.connected {
                    guard self.current?.id == entry.id, self.playGeneration == selection, self.loadedSourcePath == sourcePath else { return }
                    if let saved, self.current?.artworkData == nil { self.current?.artworkData = saved }
                    if let upgraded = await ArtworkRequests.shared.data(url: raw, headers: headers, minimumPixels: target,
                                                                        retryAfterNetworkChange: retryAfterNetworkChange),
                       saved == nil || (OfflineArtworkStore.pixels(upgraded) ?? 0) >= (saved.flatMap(OfflineArtworkStore.pixels) ?? 0) {
                        saved = upgraded
                        bestAvailable = await store.satisfies(upgraded, url: raw, headers: headers, minimumPixels: target)
                    }
                }
            }
            if isLocalCover, saved == nil {
                let sized = SharedArtwork.sized(raw, SharedArtwork.maximumPixels) ?? raw
                saved = await ArtworkRequests.shared.data(url: sized, headers: headers)
            }
            let resolved = saved != nil
            if !resolved, !isLocalCover, !Task.isCancelled {
                // An old cover is a display-only fallback when the catalogue is unreachable.
                let legacyKey = OfflineArtworkStore.legacyKey(url: raw, headers: headers)
                if let fallback = await store.data(audioPath: owner, matchingKey: legacyKey),
                   OfflineArtworkStore.pixels(fallback, matchingCrop: raw) != nil { saved = fallback }
            }
            guard !Task.isCancelled, self.current?.id == entry.id, self.playGeneration == selection,
                  self.loadedSourcePath == sourcePath else { return }
            if !bestAvailable && !isLocalCover {
                self.pendingArtworkRetry = (entry.id, sourcePath, selection, networkGeneration)
            }
            guard let data = saved, !data.isEmpty else { return }
            if resolved {
                if !entry.isLocal {
                    var metadata = entry
                    metadata.artworkData = nil
                    await StreamFileCache.shared.remember(metadata, allowNetwork: false)
                }
                if let asset = DownloadStore.shared.asset(for: entry), asset.managed,
                   asset.entry.id == entry.id || (entry.isLocal && asset.path == entry.source) {
                    await OfflineArtwork.preserve(entry, audioPath: asset.path, allowNetwork: false)
                }
            }
            guard !Task.isCancelled, self.current?.id == entry.id,
                  self.playGeneration == selection,
                  self.loadedSourcePath == sourcePath else { return }
            self.current?.artworkData = data
            // Duplicate IDs are separate queue occurrences. Update the
            // active row, after validating the live selection above.
            if resolved, !isLocalCover, self.queue.indices.contains(self.playingIndex),
               self.queue[self.playingIndex].id == entry.id {
                self.queue[self.playingIndex].artworkData = data
            }
            // A tap records intent before the first output activation finishes.
            // Cover art can arrive within that gap, including on a failed resume.
            let playing = self.isPlaying && self.pendingStartGeneration != selection
            self.nowPlaying.update(
                id: entry.id, title: entry.title, artist: entry.artist,
                duration: self.duration, artworkData: data,
                thumbnailUrl: entry.thumbnailUrl, isPlaying: playing, position: self.position
            )
            self.widgetPublisher.publish(entry: self.current, isPlaying: playing, canNext: self.canPlayNext, canPrevious: self.canPlayPrevious)
        }
    }
}
