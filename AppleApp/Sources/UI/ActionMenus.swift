import SwiftUI
import BitChordShared
#if os(macOS)
import AppKit
#endif

/// Apple equivalent of upstream `SongActionsSheet` / `BrowseActionsSheet`:
/// context menu on both platforms, swipe actions on iOS.
struct SongActionButtons: View {
    let entry: QueueEntry
    var playlistBrowseId: String? = nil
    var setVideoId: String? = nil
    var playlistOwned: Bool = false
    var playInContext: (() -> Void)? = nil
    var showSleepTimer: Bool = true
    var showDebugLog: Bool = false
    @Environment(PlaybackController.self) private var controller
    @Environment(AuthController.self) private var auth
    @Environment(AppModel.self) private var appModel
    @Environment(ToastCenter.self) private var toast

    var body: some View {
        let _ = LikeStore.shared.epoch
        Button("Play") {
            if let playInContext { playInContext() } else { controller.play([entry], at: 0) }
        }
        Button("Play Next") {
            controller.playNext(entry)
            if !controller.partyPlaybackActive { toast.queueNotice("Playing next: \(entry.title)") }
        }
        Button("Add to Queue") {
            controller.addToQueue(entry)
            if !controller.partyPlaybackActive { toast.queueNotice("Added to queue: \(entry.title)") }
        }
        Button("Start Radio") { controller.playRadio(entry) }
        if auth.signedIn, let vid = controller.ratingVideoID(for: entry) {
            let rating = PresentedTrackRating(videoID: vid)
            Divider()
            Button(rating.likeTitle) {
                Task { await rating.apply(rating.likeTarget, controller: controller, toast: toast) }
            }
            Button(rating.dislikeTitle) {
                Task { await rating.apply(rating.dislikeTarget, controller: controller, toast: toast) }
            }
        }
        if auth.signedIn, let vid = entry.videoId {
            Button("Add to Playlist…") {
                appModel.playlistPicker = PlaylistPickerRequest(videoId: vid, title: entry.title)
            }
            if playlistOwned, let setVideoId, let playlistBrowseId {
                Button("Remove from Playlist", role: .destructive) {
                    let title = entry.title
                    toast.requestConfirmation(ConfirmationRequest(
                        title: "Remove from playlist?",
                        message: "“\(title)” will be removed from this playlist. This cannot be undone.",
                        confirm: "Remove from Playlist"
                    ) {
                        Task {
                            // These wrappers return nil on success and the failure
                            // message otherwise, so the toast reports whichever came
                            // back rather than assuming the write landed.
                            if let failure = await LibraryActions.removeFromPlaylist(
                                playlistId: playlistBrowseId, setVideoId: setVideoId, videoId: vid
                            ) {
                                toast.show("Couldn't remove it — \(failure)", kind: .failure)
                            } else {
                                toast.show("Removed from playlist")
                            }
                        }
                    })
                }
            }
        }
        // Revert / upgrade are two halves of one decision, so they are offered on
        // opposite sides of it and never both. Upstream gates them on the
        // player's copy of the track specifically — a row opened from a list has
        // no stream to change, and a track playing off a file the listener saved
        // has nothing a substitute could replace. The controller holds both
        // answers so the menu cannot disagree with the resolution path about
        // what a revert means.
        if entry.id == controller.current?.id {
            if controller.songVersions[entry.id] != nil {
                Divider()
                Button("Convert to Audio", systemImage: "music.note") {
                    controller.playSongVersion()
                }
            }
            if controller.canRevertToOriginal {
                Divider()
                Button("Revert to Original") { controller.revertToOriginal() }
            }
            if controller.canUpgradeQuality {
                Divider()
                Button("Upgrade Quality") { controller.upgradeQuality() }
            }
        }
        if !entry.isLocal {
            downloadRow(entry)
        }
        if WebDavStore.shared.canUpload(path: entry.source, id: entry.id) {
            Button("Upload to WebDAV", systemImage: "arrow.up.doc") {
                toast.show("Uploading \(entry.title)…", kind: .info)
                Task {
                    do {
                        let fileName = try await WebDavStore.shared.upload(
                            path: entry.source, title: entry.title, artist: entry.artist
                        )
                        toast.show("Uploaded \(fileName)", kind: .success)
                    } catch {
                        toast.show(error.localizedDescription, kind: .failure)
                    }
                }
            }
        }
        if let albumId = entry.albumId {
            Button("Open Album") {
                appModel.pendingDetail = .detail(browseId: albumId, title: entry.albumName ?? "Album")
            }
        }
        if let artistId = entry.artistId {
            Button("Open Artist") {
                appModel.pendingDetail = .detail(browseId: artistId, title: entry.artist)
            }
        }
        ShareLink(item: shareURL) {
            Label("Share", systemImage: "square.and.arrow.up")
        }
        if showSleepTimer {
            SleepTimerMenu()
        }
        if showDebugLog {
            Button("Track Log…") {
                toast.showTrackLog(entry)
            }
        }
    }

    private var shareURL: URL {
        if let vid = entry.videoId {
            return URL(string: "https://music.youtube.com/watch?v=\(vid)")!
        }
        return URL(string: "https://music.youtube.com")!
    }

    /// Upstream's `DownloadRow`: the one row that tells the truth about where
    /// this song's download is — queued (Cancel), running (Count), failed
    /// (Retry), saved (Delete) — instead of a Download button that lies the
    /// moment a download exists. The label is read when the menu opens; a
    /// context menu does not re-render live.
    @ViewBuilder
    private func downloadRow(_ entry: QueueEntry) -> some View {
        let store = DownloadStore.shared
        let asset = store.asset(for: entry)
        let activeJob = store.jobs.first { job in
            job.entry.source == entry.source && job.entry.id == entry.id
                && (job.status == .queued || job.status == .running)
        }
        let failedJob = store.jobs.first { job in
            job.entry.source == entry.source && job.entry.id == entry.id && job.status == .failed
        }
        if let activeJob {
            Button("Cancel Download") {
                store.cancel(activeJob.id)
                toast.show("Cancelled \(entry.title)")
            }
        } else if let failedJob {
            Button("Retry Download") {
                // The same switch the fresh download shows: a retry can be
                // refused on metered data like anything else.
                switch store.download(entry) {
                case .started:
                    toast.show("Retrying \(entry.title)")
                case .blockedByWifiOnly:
                    toast.show("Downloads are limited to Wi-Fi. Turn that off in Settings to use mobile data.", kind: .failure)
                case .alreadyExists:
                    toast.show("\(entry.title) is already downloading or downloaded", kind: .info)
                case .ignoredLocalTrack:
                    break
                }
            }
        } else if let asset {
            Button("Delete Download", role: .destructive) {
                let title = entry.title
                toast.requestConfirmation(ConfirmationRequest(
                    title: "Delete the download?",
                    message: "“\(title)” will be removed from this device. It will download again when played.",
                    confirm: "Delete Download"
                ) {
                    DownloadStore.shared.delete(asset.path)
                    toast.show("Deleted \(title)")
                })
            }
        } else {
            Button("Download") {
                SongRatingActions.startDownload(entry, toast: toast)
            }
        }
    }
}

@MainActor
extension PresentedTrackRating {
    init(videoID: String) {
        self.init(videoID: videoID, status: LibraryActions.cachedLike(videoID), generation: PageSession.generation())
    }

    var likeTitle: LocalizedStringKey { likeTarget == "LIKE" ? "Like" : "Remove Like" }
    var dislikeTitle: LocalizedStringKey { dislikeTarget == "DISLIKE" ? "Dislike" : "Undo Dislike" }

    func apply(_ target: String, controller: PlaybackController, toast: ToastCenter) async {
        guard generation == PageSession.generation() else { return }
        let failure = await controller.rateTrack(videoId: videoID, status: target)
        guard generation == PageSession.generation() else { return }
        if let failure { toast.show(failure, kind: .failure); return }
        let previous: LikeStatus = status == "DISLIKE" ? .dislike : (status == "LIKE" ? .like : .indifferent)
        if target == "DISLIKE", DislikeSkipKt.shouldSkipAfterDislike(
            previousStatus: previous, targetVideoId: videoID, currentVideoId: controller.currentRatingVideoID
        ) { controller.next() }
    }
}

@MainActor
enum SongRatingActions {
    static func refreshMenu(for entry: QueueEntry) async {
        let services = AppServices.shared
        guard services.auth.signedIn, let id = services.controller.ratingVideoID(for: entry) else { return }
        await LibraryActions.refreshLike(videoId: id)
    }

    static func refreshMenu(for card: ShelfCard) async {
        guard let id = card.videoId else { return }
        await refreshMenu(for: QueueEntry.youtube(videoId: id, title: card.title, artist: card.subtitle ?? ""))
    }

    /// Ask for a download and say what came of it.
    static func startDownload(_ entry: QueueEntry, toast: ToastCenter) {
        switch DownloadStore.shared.download(entry) {
        case .started:
            toast.show("Downloading \(entry.title)")
        case .blockedByWifiOnly:
            toast.show("Downloads are limited to Wi-Fi. Turn that off in Settings to use mobile data.", kind: .failure)
        case .alreadyExists:
            toast.show("\(entry.title) is already downloading or downloaded", kind: .info)
        case .ignoredLocalTrack:
            break
        }
    }
}

/// The card iOS draws above a lifted row's actions, the way Apple Music does:
/// artwork big enough to recognise, then the title and its second line.
///
/// System context menus take an arbitrary view here, and every song, album and
/// playlist menu in the app passes through the modifiers below, so a long press
/// looks the same wherever the row lives.
struct ContextMenuPreview: View {
    var artworkUrl: String?
    var artworkData: Data?
    var title: String
    var subtitle: String?
    /// Artists are drawn round and everything else square, as in the app.
    var roundArtwork: Bool = false

    /// 280 wide, less the 16pt padding either side: the sleeve is the card.
    private let side: CGFloat = 248

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ArtworkView(url: artworkUrl, data: artworkData, side: side)
                .clipShape(roundArtwork
                    ? AnyShape(.circle)
                    : AnyShape(.rect(cornerRadius: 12, style: .continuous)))
                .shadow(color: .black.opacity(0.28), radius: 14, y: 6)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.headline)
                    .lineLimit(2)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
        }
        .padding(16)
        .frame(width: 280, alignment: .leading)
    }

    init(artworkUrl: String?, artworkData: Data? = nil, title: String, subtitle: String?, roundArtwork: Bool = false) {
        self.artworkUrl = artworkUrl
        self.artworkData = artworkData
        self.title = title
        self.subtitle = subtitle
        self.roundArtwork = roundArtwork
    }

    init(entry: QueueEntry) {
        self.init(
            artworkUrl: entry.thumbnailUrl, artworkData: entry.artworkData,
            title: entry.title, subtitle: entry.artist
        )
    }

    init(card: ShelfCard, roundArtwork: Bool = false) {
        self.init(
            artworkUrl: card.thumbnailUrl, title: card.title,
            subtitle: card.subtitle, roundArtwork: roundArtwork
        )
    }
}

extension View {
    /// A menu with an Apple Music style lift preview on iOS.
    ///
    /// macOS keeps the plain right-click menu: its context menus are a pointer
    /// gesture with no lift, and the preview view has nothing to attach to.
    @ViewBuilder
    func liftPreview<Menu: View, Preview: View>(
        @ViewBuilder menu: () -> Menu,
        @ViewBuilder preview: () -> Preview
    ) -> some View {
        #if os(iOS)
        contextMenu(menuItems: menu, preview: preview)
        #else
        contextMenu(menuItems: menu)
        #endif
    }

    /// The shared song actions, with the lifted sleeve on iOS.
    func songContextMenu(
        _ entry: QueueEntry,
        playlistBrowseId: String? = nil,
        playlistOwned: Bool = false,
        playInContext: (() -> Void)? = nil
    ) -> some View {
        liftPreview {
            SongActionButtons(
                entry: entry, playlistBrowseId: playlistBrowseId,
                setVideoId: entry.setVideoId, playlistOwned: playlistOwned, playInContext: playInContext
            )
        } preview: {
            ContextMenuPreview(entry: entry)
                .task { await SongRatingActions.refreshMenu(for: entry) }
        }
        #if os(macOS)
        .modifier(MacRatingMenuRefresh { await SongRatingActions.refreshMenu(for: entry) })
        #endif
    }

    /// A shelf card's actions: the track menu when the card is a track, the
    /// browse menu (play, shuffle, pin, save) when it is a collection.
    func shelfCardContextMenu(_ card: ShelfCard, roundArtwork: Bool = false) -> some View {
        liftPreview {
            ShelfCardActionButtons(card: card)
        } preview: {
            ContextMenuPreview(card: card, roundArtwork: roundArtwork)
                .task { await SongRatingActions.refreshMenu(for: card) }
        }
        #if os(macOS)
        .modifier(MacRatingMenuRefresh { await SongRatingActions.refreshMenu(for: card) })
        #endif
    }
}

#if os(macOS)
/// Native context menus on Mac have no lift preview. Only the row under the
/// pointer observes the start of menu tracking, so hovering or scrolling is cheap.
private struct MacRatingMenuRefresh: ViewModifier {
    let refresh: @MainActor () async -> Void
    @State private var hovered = false

    func body(content: Content) -> some View {
        content.onHover { hovered = $0 }
            .background {
                if hovered {
                    Color.clear.allowsHitTesting(false)
                        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)) { _ in
                            Task { await refresh() }
                        }
                }
            }
    }
}
#endif

/// A shelf card's actions, whichever kind of card it is: a card carrying a
/// video id is a track and gets the track menu; everything else is a
/// collection and gets play/shuffle/pin/save.
struct ShelfCardActionButtons: View {
    let card: ShelfCard

    var body: some View {
        if let videoId = card.videoId, !videoId.isEmpty {
            SongActionButtons(entry: QueueEntry.youtube(
                videoId: videoId, title: card.title, artist: card.subtitle ?? "",
                thumbnailUrl: card.thumbnailUrl
            ))
        } else {
            BrowseActionButtons(card: card)
        }
    }
}

struct BrowseActionButtons: View {
    let card: ShelfCard
    @Environment(PlaybackController.self) private var controller
    @Environment(AuthController.self) private var auth
    @Environment(AppModel.self) private var appModel
    @Environment(ToastCenter.self) private var toast
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif

    var body: some View {
        if let videoId = card.videoId, !videoId.isEmpty {
            let entry = QueueEntry.youtube(
                videoId: videoId, title: card.title, artist: card.subtitle ?? "",
                thumbnailUrl: card.thumbnailUrl
            )
            Button("Play") { controller.playRadio(entry) }
            Button("Play Next") { controller.playNext(entry) }
            Button("Add to Queue") { controller.addToQueue(entry) }
        }
        if let browseId = card.browseId, !browseId.isEmpty {
            #if os(macOS)
            Button("Open in New Window") {
                openWindow(
                    id: MacBrowseWindow.sceneID,
                    value: MacBrowseWindowRoute.detail(browseId: browseId, title: card.title)
                )
            }
            #endif
            if browseId.hasPrefix("UC") {
                // Upstream leaves artists out of the browse menu entirely
                // (MainActivity.kt:1851) — there is nothing to download, pin,
                // rename or save about a channel from a card. Ours keeps the
                // one action a card can honestly offer, because a context
                // menu with no rows is worse than a short one.
                Button("Open") {
                    appModel.pendingDetail = .detail(browseId: browseId, title: card.title)
                }
            } else {
                browseRows(browseId)
            }
        }
    }

    @ViewBuilder
    private func browseRows(_ browseId: String) -> some View {
        Button("Open") {
            appModel.pendingDetail = .detail(browseId: browseId, title: card.title)
        }
        Button("Play") {
            Task { await playCollection(browseId, shuffle: false) }
        }
        Button("Shuffle") {
            Task { await playCollection(browseId, shuffle: true) }
        }
        // Pinning is a local list of ids, not an account write — upstream
        // offers it signed out too, and only for playlists
        // (MainActivity.kt:4672).
        if isPlaylist(browseId) {
            let pinned = PlatformSettings.shared.getString(key: "pinned_playlists", default: "")
                .split(separator: ",").map(String.init)
            Button(pinned.contains(browseId) ? "Unpin" : "Pin") {
                if !PlaylistPinning.toggle(browseId: browseId) {
                    appModel.pinLimitAlert = true
                }
            }
        }
        if auth.signedIn {
            if browseId.hasPrefix("VL") || browseId.hasPrefix("PL") {
                Button("Rename Playlist…") {
                    appModel.playlistRename = PlaylistRenameRequest(browseId: browseId, title: card.title)
                }
            }
            if browseId.hasPrefix("VL") || browseId.hasPrefix("MPRE") || browseId.hasPrefix("OLAK") {
                Button("Save to Library") {
                    Task {
                        let pid = browseId.hasPrefix("VL") ? String(browseId.dropFirst(2)) : browseId
                        _ = await LibraryActions.ratePlaylist(playlistId: pid, saved: true)
                    }
                }
            }
        }
        downloadRow(browseId)
        // Album and playlist only, like upstream's share gate
        // (MainActivity.kt:4747): a channel link is not a thing to pass
        // around, and the other browse kinds have no page of their own.
        if isPlaylist(browseId) {
            ShareLink(item: URL(string: "https://music.youtube.com/playlist?list=\(browseId.hasPrefix("VL") ? String(browseId.dropFirst(2)) : browseId)")!) {
                Label("Share", systemImage: "square.and.arrow.up")
            }
        } else if browseId.hasPrefix("MPRE") || browseId.hasPrefix("OLAK") {
            ShareLink(item: URL(string: "https://music.youtube.com/browse/\(browseId)")!) {
                Label("Share", systemImage: "square.and.arrow.up")
            }
        }
    }

    private func isPlaylist(_ browseId: String) -> Bool {
        browseId.hasPrefix("VL") || browseId.hasPrefix("PL")
    }

    /// Shared with the release page's overflow — see [CollectionDownloadActions].
    private func downloadRow(_ browseId: String) -> some View {
        CollectionDownloadActions(browseId: browseId, title: card.title)
    }

    private func playCollection(_ browseId: String, shuffle: Bool) async {
        guard let page = try? await InnertubeDetail.shared.browse(browseId: browseId) else { return }
        let entries = page.songs.map { $0.asEntry(fallbackArt: page.thumbnailUrl) }
        if !entries.isEmpty {
            controller.play(entries, context: page.title, contextID: browseId, shuffleRequested: shuffle || controller.shuffleEnabled, shuffleStart: true)
        }
    }
}

/// Upstream's download-all row carries the collection's state in its label
/// (BrowseActionsSheet.kt:259), and a downloaded collection offers its delete
/// (:309). The label is read when the menu opens — a context menu does not
/// re-render live — and downloading again over an existing collection is a
/// re-sync, which the store dedupes. Shared by the browse menu and the
/// release page's overflow.
struct CollectionDownloadActions: View {
    let browseId: String
    let title: String
    @Environment(ToastCenter.self) private var toast

    var body: some View {
        let store = DownloadStore.shared
        let owner = store.collections.first { $0.browseId == browseId }
        let downloading = owner.map { downloadOwner in
            store.jobs.contains { downloadOwner.requests.contains($0.id) && ($0.status == .queued || $0.status == .running) }
        } ?? false
        let requests = owner?.requests ?? []
        let downloadedCount = store.savedEntries(for: browseId).count
        let downloaded = !requests.isEmpty && downloadedCount == requests.count
        let stateLabel = downloading ? "Waiting" : downloaded ? "Downloaded" : nil

        Button {
            Task {
                switch await DownloadStore.shared.downloadCollection(browseId: browseId) {
                case .started:
                    toast.show("Downloading \(title)")
                case .blockedByWifiOnly:
                    toast.show("Downloads are limited to Wi-Fi. Turn that off in Settings to use mobile data.", kind: .failure)
                case .alreadyExists:
                    toast.show("\(title) is already downloading or downloaded", kind: .info)
                case .ignoredLocalTrack:
                    break
                }
            }
        }
        label: {
            HStack {
                Label("Download All", systemImage: "arrow.down.to.line")
                Spacer()
                if let stateLabel {
                    Text(LocalizedStringKey(stateLabel)).foregroundStyle(.secondary)
                }
            }
        }

        if let owner, !downloading, owner.requests.allSatisfy({ request in
            store.jobs.first { $0.id == request }?.status != .failed
        }) {
            Button("Delete Download", role: .destructive) {
                toast.requestConfirmation(ConfirmationRequest(
                    title: "Delete the download?",
                    message: "The downloaded songs from “\(title)” will be removed from this device and will stream again when played.",
                    confirm: "Delete Download"
                ) {
                    DownloadStore.shared.removeOwner(owner.id)
                    toast.show("Deleted \(title)")
                })
            }
        }
    }
}

struct PlaylistPickerRequest: Identifiable {
    let id = UUID()
    let videoId: String
    let title: String
}

/// Present the same picker from the visible surface when iOS covers the root with Now Playing.
struct PlaylistPickerPresenter: ViewModifier {
    enum Layer { case root, player }

    let layer: Layer
    @Environment(AppModel.self) private var appModel

    private var canPresent: Bool {
        #if os(iOS)
        appModel.nowPlayingPresented == (layer == .player)
        #else
        layer == .root
        #endif
    }

    func body(content: Content) -> some View {
        let request = canPresent ? appModel.playlistPicker : nil
        return content.sheet(item: Binding(
            get: { canPresent && appModel.playlistPicker?.id == request?.id ? request : nil },
            set: { dismissed in
                // A delayed dismissal must only clear the request that presented this sheet.
                if dismissed == nil, let request, appModel.playlistPicker?.id == request.id {
                    appModel.playlistPicker = nil
                }
            }
        )) { request in
            PlaylistPickerView(request: request)
        }
    }
}

struct PlaylistPickerView: View {
    let request: PlaylistPickerRequest
    @Environment(\.dismiss) private var dismiss
    @Environment(AuthController.self) private var auth
    @State private var playlists: [UserPlaylistDTO] = []
    @State private var title = ""
    @State private var privacy = "PRIVATE"
    @State private var unresolvedNames = [String]()
    @State private var showingPartialResult = false
    @State private var creationFailed = false
    @State private var listGeneration: Int64?
    /// Several at once (upstream v1.8): tick the playlists, then Add.
    @State private var selected: Set<String> = []
    @State private var adding = false

    var body: some View {
        NavigationStack {
            List {
                Section("New playlist") {
                    TextField("Title", text: $title)
                    Picker("Privacy", selection: $privacy) {
                        Text("Private").tag("PRIVATE")
                        Text("Unlisted").tag("UNLISTED")
                        Text("Public").tag("PUBLIC")
                    }
                    Button("Create") { createPlaylist() }
                        .disabled(listGeneration == nil || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                Section {
                    ForEach(playlists) { list in
                        Button {
                            if selected.contains(list.playlistId) {
                                selected.remove(list.playlistId)
                            } else {
                                selected.insert(list.playlistId)
                            }
                        } label: {
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(list.title)
                                    if !list.subtitle.isEmpty {
                                        Text(list.subtitle).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                Image(systemName: selected.contains(list.playlistId) ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(selected.contains(list.playlistId) ? Color.accentColor : .secondary)
                                    .font(.title3)
                            }
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(selected.contains(list.playlistId) ? .isSelected : [])
                    }
                } header: {
                    HStack {
                        Text("Your playlists")
                        Spacer()
                        if !selected.isEmpty {
                            Text("\(selected.count) selected")
                        }
                    }
                }
            }
            .disabled(adding)
            .interactiveDismissDisabled(adding)
            .navigationTitle("Add to Playlist")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(adding) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") { addToSelected() }
                        .disabled(selected.isEmpty || adding)
                }
            }
            .alert("Couldn't confirm all playlists", isPresented: $showingPartialResult) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Still selected: \(unresolvedNames.joined(separator: ", ")). Tap Add to check these playlists again. Unconfirmed requests will not be sent twice.")
            }
            .alert("Couldn’t confirm playlist creation. Check your library before trying again.", isPresented: $creationFailed) {
                Button("OK", role: .cancel) {}
            }
            .onChange(of: auth.sessionEpoch) { _, _ in dismiss() }
            .task {
                let generation = PageSession.generation()
                listGeneration = generation
                let result = await LibraryActions.userPlaylists()
                guard !Task.isCancelled, generation == PageSession.generation() else { return }
                playlists = result
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 480)
        #endif
    }

    private func createPlaylist() {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !adding, !name.isEmpty, let generation = listGeneration else { return }
        guard auth.signedIn, generation == PageSession.generation() else { dismiss(); return }
        adding = true
        Task {
            defer { adding = false }
            guard generation == PageSession.generation() else { dismiss(); return }
            let result = await LibraryActions.createPlaylist(
                title: name, privacy: privacy, videoId: request.videoId.isEmpty ? nil : request.videoId
            )
            guard generation == PageSession.generation() else { dismiss(); return }
            if result == nil { creationFailed = true } else { dismiss() }
        }
    }

    private func addToSelected() {
        guard !adding, !selected.isEmpty, let generation = listGeneration else { return }
        guard generation == PageSession.generation() else { dismiss(); return }
        let destinations = playlists.filter { selected.contains($0.playlistId) }
        adding = true
        Task {
            let confirmed = await LibraryActions.addToPlaylists(destinations, videoId: request.videoId,
                                                               generation: generation)
            adding = false
            guard generation == PageSession.generation() else { dismiss(); return }
            if !confirmed.isEmpty {
                let changed = Set(confirmed.map { PlaylistEdits.canonicalID($0) })
                NotificationCenter.default.post(name: .libraryPlaylistsChanged, object: changed)
            }
            selected.subtract(confirmed)
            if selected.isEmpty {
                dismiss()
            } else {
                unresolvedNames = destinations.filter { selected.contains($0.playlistId) }.map(\.title)
                showingPartialResult = true
            }
        }
    }
}

struct SleepTimerMenu: View {
    @Environment(PlaybackController.self) private var controller

    var body: some View {
        Menu {
            Button("Sleep 15 min") { controller.startSleep(minutes: 15) }
            Button("Sleep 30 min") { controller.startSleep(minutes: 30) }
            Button("Sleep 45 min") { controller.startSleep(minutes: 45) }
            Button("Sleep 60 min") { controller.startSleep(minutes: 60) }
            Button("Stop after this track") { controller.startSleepAfterTrack() }
            if controller.sleepTimerStatus != nil {
                Button("Cancel timer", role: .destructive) { controller.cancelSleep() }
            }
        } label: {
            if let status = controller.sleepTimerStatus {
                Label("Sleep timer · \(status)", systemImage: "moon.zzz")
            } else {
                Label("Sleep timer", systemImage: "moon.zzz")
            }
        }
    }
}

struct PlaylistRenameRequest: Identifiable {
    let id = UUID()
    let browseId: String
    let title: String
}

struct RenamePlaylistAlert: View {
    @Environment(AppModel.self) private var appModel
    @State private var title = ""

    var body: some View {
        TextField("Title", text: $title)
            .onAppear { title = appModel.playlistRename?.title ?? "" }
        Button("Save") {
            if let req = appModel.playlistRename {
                let name = title
                Task { _ = await LibraryActions.renamePlaylist(playlistId: req.browseId, title: name) }
            }
            appModel.playlistRename = nil
        }
        Button("Cancel", role: .cancel) { appModel.playlistRename = nil }
    }
}

/// Upstream `ConfirmationAlert`: a two-action confirmation in the Apple idiom.
///
/// Presented from `ToastHost` via a `ConfirmationRequest` (see `ToastCenter`),
/// because the destructive actions it guards — remove from playlist, clear
/// queue, delete download — are raised from song menus whose content is torn
/// down on tap. Title names the action, the message names what is lost, and the
/// destructive button carries the verb — so the reader never confirms a
/// sentence they did not read.
struct ConfirmationDialog<ConfirmLabel: View>: View {
    let title: LocalizedStringKey
    let message: LocalizedStringKey
    let destructive: Bool
    @ViewBuilder let confirmLabel: () -> ConfirmLabel
    let onConfirm: () -> Void
    @Environment(\.dismiss) private var dismiss

    /// Convenience for the common text-labelled case.
    init(
        title: LocalizedStringKey,
        message: LocalizedStringKey,
        confirm: LocalizedStringKey,
        destructive: Bool = true,
        onConfirm: @escaping () -> Void
    ) where ConfirmLabel == Text {
        self.title = title
        self.message = message
        self.destructive = destructive
        self.confirmLabel = { Text(confirm) }
        self.onConfirm = onConfirm
    }

    init(
        title: LocalizedStringKey,
        message: LocalizedStringKey,
        destructive: Bool = true,
        onConfirm: @escaping () -> Void,
        @ViewBuilder confirmLabel: @escaping () -> ConfirmLabel
    ) {
        self.title = title
        self.message = message
        self.destructive = destructive
        self.confirmLabel = confirmLabel
        self.onConfirm = onConfirm
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 10) {
                Text(title)
                    .font(.headline)
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button(action: { onConfirm(); dismiss() }) {
                    confirmLabel()
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(destructive ? .red : .accentColor)
                Button("Cancel", role: .cancel) { dismiss() }
                    .frame(maxWidth: .infinity)
            }
            .padding(20)
            .navigationTitle("Confirm")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
        }
        #if os(macOS)
        .frame(minWidth: 340, minHeight: 220)
        #endif
    }
}

/// Upstream song-menu "Track Log": the last playback-engine events for one track.
///
/// The lines are the real `PlaybackDebugLog` ring filtered to this track's
/// identifiers — the same lines "Copy Log" used to copy whole — newest last, so
/// the story of a resolve/upgrade/swap reads top to bottom. A track the engine
/// has never touched has no lines, and says so rather than showing a sample.
struct TrackLogSheet: View {
    let entry: QueueEntry
    @Environment(\.dismiss) private var dismiss
    @Environment(ToastCenter.self) private var toast

    var body: some View {
        NavigationStack {
            Group {
                if lines.isEmpty {
                    ContentUnavailableView(
                        "No log lines for this track",
                        systemImage: "doc.text.magnifyingglass",
                        description: Text("The engine has not logged anything about “\(entry.title)” yet.")
                    )
                } else {
                    List(lines, id: \.self) { line in
                        Text(line)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                    #if os(iOS)
                    .listStyle(.plain)
                    #endif
                }
            }
            .navigationTitle("Track Log")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
                if !lines.isEmpty {
                    ToolbarItem(placement: .primaryAction) {
                        Button("Copy") {
                            PlayerParity.copyToPasteboard(lines.joined(separator: "\n"))
                            toast.show("Track log copied")
                        }
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 420)
        #endif
    }

    /// Every ring line that names this track, oldest first.
    ///
    /// Matched on both the YouTube id and the queue id because the engine logs
    /// whichever identifier the decision was made with — a resolve names the
    /// videoId, a queue move the entry id — and matching one would drop the
    /// other's half of the story.
    private var lines: [String] {
        PlaybackDebugLog.shared.messages(about: [entry.videoId, entry.id].compactMap { $0 })
    }
}

/// Upstream `SpotifyCanvasAuthScreen`: the full Canvas setup, Apple Settings style.
///
/// The `sp_dc` cookie (persisted through the shared settings like the rest of
/// the canvas configuration), plus the two switches upstream puts on the same
/// screen: auto-hide the motion art when the still sleeve tells the story, and
/// prefer Spotify's catalogue when looking motion art up. The lookup itself runs
/// in the shared `CanvasBridge`, which reads these same keys — so these rows
/// steer the selection logic rather than duplicating it.
struct SpotifyCanvasSettingsView: View {
    @State private var cookie = PlatformSettings.shared.getSecret(key: "spotify_spdc_token") ?? ""
    @State private var autoHide = PlatformSettings.shared.getBoolean(key: "canvas_autohide", default: false)
    @State private var prioritizeSpotify = PlatformSettings.shared.getBoolean(key: "prioritize_spotify_canvas", default: false)

    /// Whether motion art should play over this track right now.
    ///
    /// The still sleeve wins when auto-hide is on and nothing is moving — the
    /// caller decides what "nothing is moving" means for the artwork it holds.
    static func shouldShowCanvas(hasCanvasURL: Bool) -> Bool {
        guard PlatformSettings.shared.getBoolean(key: "animated_canvas", default: true) else { return false }
        if PlatformSettings.shared.getBoolean(key: "canvas_autohide", default: false), !hasCanvasURL {
            return false
        }
        return hasCanvasURL
    }

    var body: some View {
        Form {
            Section {
                IntegrationCredentialField(title: "sp_dc cookie", value: $cookie) {
                    AppSettings.shared.setSpotifySpdc(value: $0)
                }
            } header: {
                Text("Spotify Cookie")
            } footer: {
                Text("The optional sp_dc cookie lets BitChord look up looping motion art and access your Spotify playlists for import. Leave blank to skip.")
            }
            Section {
                Toggle("Auto-hide motion art", isOn: $autoHide)
                Toggle("Prefer Spotify catalogue", isOn: $prioritizeSpotify)
            } footer: {
                Text("Auto-hide keeps the still sleeve when no motion clip was found. Prefer Spotify asks Spotify's catalogue first when looking one up.")
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Spotify Canvas")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .onChange(of: autoHide) { _, value in PlatformSettings.shared.putBoolean(key: "canvas_autohide", value: value) }
        .onChange(of: prioritizeSpotify) { _, value in PlatformSettings.shared.putBoolean(key: "prioritize_spotify_canvas", value: value) }
    }
}
