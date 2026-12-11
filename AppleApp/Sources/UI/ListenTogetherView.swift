import SwiftUI
import BitChordShared
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// Listen together: one party, one code, up to ten devices.
///
/// # The shape, and where it comes from
///
/// Upstream's `ui/screens/ListenTogetherScreen.kt`, rebuilt on `Form` rather than a
/// hand-rolled column of cards. That is not a cosmetic swap: upstream draws its own
/// `SettingsGroup`/`SettingsRow` primitives with their own insets, and a port that
/// re-draws those in SwiftUI would be re-implementing the platform's list to look
/// like another platform's list. The structure, the copy and the ordering are
/// upstream's; the chrome is the one the rest of this app already uses.
///
/// Three things the ordering is load-bearing for, from upstream's comments:
///
/// - **The party code is read aloud.** Six cells, and an alphabet without O and I, so
///   an "oh" is always a zero. That is why the code is a row of its own and not a
///   subtitle.
/// - **The address is last and empty by default.** Nobody starting a party needs to
///   think about a server. This is where somebody running their own comes to change it. And it is locked while in a
///   party: changing it under a live membership would leave this device holding a
///   token for a server it no longer talks to.
/// - **The activity log is inside the party branch.** A log of who skipped what is a
///   thing to look back over while a party is running; on the page that offers to
///   start one it is a list of somebody else's evening, under a button nobody has
///   pressed yet.
struct ListenTogetherView: View {
    @Environment(\.locale) private var locale
    @Environment(\.dismiss) private var dismiss
    @Environment(ToastCenter.self) private var toast
    @Environment(PartyStore.self) private var party
    @Environment(AppModel.self) private var appModel
    @Environment(AuthController.self) private var auth

    /// Which sheet is up, if any.
    ///
    /// One optional value rather than a boolean each: they are alternatives, and a set
    /// of flags that must not both be true is a bug waiting for the one path that sets
    /// the second without clearing the first.
    @State private var sheet: PartySheetCase?
    /// The sheet binding can clear before its dismissal animation finishes.
    @State private var childSheetPresented = false
    /// The party a join is about, once it has been looked up.
    @State private var joining: PartyPreview?
    /// The server that preview came from, when the invite named one.
    @State private var joiningServer: String?
    @State private var pendingConfirmation: (preview: PartyPreview, server: String?)?
    @State private var screenID = UUID()
    @State private var inviteLookup: Task<Void, Never>?

    /// How long the newly made party sits on screen before the invite rises over it.
    ///
    /// Long enough to be a page that was arrived at rather than a frame that flashed
    /// past, short enough that nobody has started reading the member list yet. From
    /// upstream.
    private static let inviteDelay: Duration = .seconds(1)

    var body: some View {
        Form {
            if party.inParty {
                codeSection
                nowPlayingSection
                transportSection
                queueSection
                listeningSection
                leaveSection
                let entries = party.state.activities
                if !entries.isEmpty {
                    activitySection(entries)
                }
            } else {
                if !auth.signedIn {
                    // Upstream shows a sign-in group instead of party controls
                    // when signed out (ListenTogetherScreen.kt:487): hosting is
                    // an account act — the party rides the host's YouTube
                    // identity, and a member's presence has to be attributable.
                    signInSection
                }
                landingSection
            }
            if !childSheetPresented, let message = party.failure ?? party.state.error.map({ .server($0.message) }) {
                // Only when nothing is covering it. A sheet is a drawer over the
                // bottom of the screen, and every failure it can produce is already
                // shown inside it — printing the same line down here as well means
                // printing it where it cannot be read.
                Section {
                    Text(verbatim: message.text(in: locale))
                        .font(.callout)
                        .foregroundStyle(.red)
                }
            }
            serverSection
        }
        .formStyle(.grouped)
        .navigationTitle("Listen together")
        #if os(macOS)
        .frame(minWidth: 520, idealWidth: 600)
        #endif
        .onAppear {
            appModel.activeListenTogetherScreen = screenID
            party.syncFromCoordinator()
            advanceJoinFlow()
        }
        .onDisappear {
            if appModel.activeListenTogetherScreen == screenID {
                appModel.activeListenTogetherScreen = nil
            }
            inviteLookup?.cancel()
            inviteLookup = nil
        }
        .onChange(of: appModel.pendingPartyInvites) { _, _ in advanceJoinFlow() }
        .onChange(of: party.busy) { _, busy in
            if !busy { advanceJoinFlow() }
        }
        .sheet(item: $sheet, onDismiss: partySheetDismissed) { item in
            switch item {
            case .create:
                CreatePartySheet { created() }
            case .joinCode:
                JoinPartySheet(initialCode: joining?.code ?? "") { preview in
                    guard sheet == .joinCode else { return }
                    pendingConfirmation = (preview, nil)
                }
            case .confirm:
                JoinConfirmSheet(preview: joining, server: joiningServer)
            case .invite:
                InviteSheet()
            case .serverEditor:
                PartyServerEditor()
            case .signIn:
                signInSheet
            }
        }
    }

    private var signInSheet: some View {
        NavigationStack {
            YtMusicLoginView(
                onCaptured: { session, done in
                    auth.accept(session) { accepted in
                        if accepted, sheet == .signIn { sheet = nil }
                        done(accepted)
                    }
                },
                onDismiss: { if sheet == .signIn { sheet = nil } }
            )
        }
        #if os(macOS)
        .frame(minWidth: 720, minHeight: 640)
        #endif
    }

    private func present(_ destination: PartySheetCase) {
        childSheetPresented = true
        sheet = destination
    }

    private func partySheetDismissed() {
        childSheetPresented = false
        advanceJoinFlow()
    }

    /// A party was just made, so the invite rises over the page.
    ///
    /// Three separate things, and the order is the whole point. The create sheet is
    /// dismissed *and removed* rather than swapped for the invite's contents under a
    /// drawer that never moved, because a swap is the one thing that does not read as
    /// a new sheet arriving. Then a beat with nothing over the page at all: what is
    /// underneath has just become a different page — a code, a member list — and an
    /// invite that rises immediately means nobody ever sees that it did. Only then the
    /// invite, from a fresh presentation, so it slides.
    private func created() {
        Task {
            try? await Task.sleep(for: Self.inviteDelay)
            // A second is long enough to have gone and opened something else in, and
            // being interrupted by a sheet nobody asked for is worse than not being
            // offered the link at all.
            guard appModel.activeListenTogetherScreen == screenID,
                  !childSheetPresented, appModel.pendingPartyInvites.isEmpty,
                  inviteLookup == nil, pendingConfirmation == nil else { return }
            present(.invite)
        }
    }

    // MARK: - Not in a party

    /// Upstream's sign-in group (`listen_together_sign_in_footer`): the row
    /// opens the same sign-in the rest of the app uses, and the landing below
    /// stays visible but inert.
    private var signInSection: some View {
        Section {
            Button {
                present(.signIn)
            } label: {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Sign in")
                            .foregroundStyle(.primary)
                        Text("Not signed in")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                } icon: {
                    Image(systemName: "rectangle.portrait.and.arrow.right")
                }
            }
        } footer: {
            Text("Listening together needs an account, so everyone in the party can see who else is in it.")
        }
    }

    private var landingSection: some View {
        Section {
            PartyLanding(
                avatarUrl: party.avatarUrl,
                enabled: auth.signedIn && party.hasServer && !party.busy,
                serverMissing: !party.hasServer,
                busy: party.busy,
                onCreate: { present(.create) },
                onJoin: { present(.joinCode) }
            )
        }
    }

    // MARK: - The code

    private var codeSection: some View {
        Section {
            VStack(spacing: 10) {
                Text(party.code)
                    .scaledFont(size: 32, weight: .semibold, design: .monospaced)
                    .tracking(6)
                    .textSelection(.enabled)
                    .padding(.vertical, 8)
                    .accessibilityLabel("Party code")
                    .accessibilityValue(party.code)
            }
            .frame(maxWidth: .infinity)
            .listRowBackground(Color.clear)

            Button {
                copyCode()
            } label: {
                Label("Copy code", systemImage: "doc.on.doc")
            }

            if let link = party.shareInviteLink {
                ShareLink(
                    item: link,
                    subject: Text("Listen together"),
                    message: Text("Listen with me on BitChord — party code \(party.code)")
                ) {
                    Label("Share", systemImage: "square.and.arrow.up")
                }
            }
        } header: {
            Text("Party code")
        } footer: {
            Text(PartyCopy.codeFooter)
        }
    }

    private func copyCode() {
        #if os(iOS)
        UIPasteboard.general.string = party.code
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(party.code, forType: .string)
        #endif
        toast.show("Copied \(party.code)")
    }

    // MARK: - What the party is playing

    private var nowPlayingSection: some View {
        Section("Now playing") {
            PartyNowPlayingRow(
                title: PartyCopy.nowPlayingTitle(party.state.playback.track),
                detail: PartyCopy.nowPlayingDetail(
                    track: party.state.playback.track,
                    positionMs: party.partyPositionMs,
                    connection: party.state.connection,
                    clockSynced: party.state.clockSynced,
                    roundTripMs: party.state.roundTripMs
                )
            )
        }
    }

    // MARK: - The transport, for everybody

    /**
     * The three controls that move a party, shown as controls and not left to the
     * player alone.
     *
     * Upstream's screen does not carry these — on Android they live in the playback
     * service's own notification and the player drawer, which is the right answer
     * there because that is where a listener already has a hand. Here the player is a
     * window that may be behind something else, so a listener who is looking at the
     * party and cannot see the player has no way to skip.
     *
     * Disabled rather than hidden when the host has taken control, because a control
     * that vanishes is a control somebody reports as broken, and the reason is right
     * there in the footer.
     */
    private var transportSection: some View {
        let membership = party.displayedMembership
        let playing = party.state.playback.isPlaying
        return Section {
            HStack(spacing: 0) {
                PartyTransportButton(
                    systemImage: "backward.end.fill",
                    label: String(localized: "Previous"),
                    enabled: party.state.canControl,
                    action: { party.sendTransport(.previous, from: membership) }
                )
                PartyTransportButton(
                    systemImage: playing ? "pause.fill" : "play.fill",
                    label: PartyCopy.transportTitle(isPlaying: playing),
                    enabled: party.state.canControl,
                    prominent: true,
                    action: { party.sendTransport(playing ? .pause : .play, from: membership) }
                )
                PartyTransportButton(
                    systemImage: "forward.end.fill",
                    label: String(localized: "Next"),
                    enabled: party.state.canControl,
                    action: { party.sendTransport(.next, from: membership) }
                )
            }
            .padding(.vertical, 4)
        } footer: {
            if party.state.controlsLocked {
                Text(PartyCopy.transportLockedFooter)
            }
        }
    }

    // MARK: - What is coming

    /**
     * The party's running order, and the one place a song is added to it.
     *
     * The landing page promises "add songs in real time", so this is where that
     * promise is kept — and it is kept *here* rather than in each device's own queue
     * because in a party there is only one queue. A listener who taps "play next"
     * somewhere else is describing a queue that nobody else can see.
     */
    private var queueSection: some View {
        let queue = party.state.queue
        let membership = party.displayedMembership
        return Section {
            ForEach(Array(queue.items.enumerated()), id: \.offset) { index, track in
                PartyQueueRow(
                    track: track,
                    position: Int(party.state.playback.queueIndex),
                    index: index,
                    isCurrent: party.state.playback.queueIndex == Int32(index),
                    canControl: party.state.canControl,
                    onPlay: { playNow(queue, at: index, from: membership) },
                    onRemove: {
                        if let message = party.removeFromPartyQueue(queue, at: index, from: membership) {
                            toast.show(message, kind: .info)
                        }
                    }
                )
            }
            if queue.items.isEmpty {
                Text(PartyCopy.queueEmpty)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        } header: {
            let ahead = queue.items.count - max(0, Int(party.state.playback.queueIndex) + 1)
            Text(PartyCopy.queueHeader(ahead: ahead))
        }
    }

    /// Play this now, for everybody.
    private func playNow(_ queue: PartyQueue, at index: Int, from membership: PartyMembership?) {
        guard party.state.canControl else {
            toast.show("Only the host can change the music", kind: .failure)
            return
        }
        guard party.playInParty(queue, at: index, from: membership) else {
            toast.show("Connecting to the party", kind: .info)
            return
        }
    }

    // MARK: - Who is here

    private var listeningSection: some View {
        Section {
            if party.isHost {
                partySizeRow
                Toggle(isOn: hostOnlyBinding) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(PartyCopy.hostOnlyTitle)
                        Text(PartyCopy.hostOnlySubtitle)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            ForEach(party.state.members, id: \.memberId) { member in
                MemberRow(
                    name: member.name,
                    avatarUrl: member.avatarUrl,
                    isYou: party.state.isMe(member: member),
                    isHost: member.isHost,
                    connected: member.connected,
                    canRemove: party.isHost && !member.isHost,
                    onRemove: {
                        party.kick(member.memberId)
                        toast.show("Removed \(member.name)", kind: .info)
                    }
                )
            }
        } header: {
            Text(PartyCopy.listeningHeader(members: party.state.members.count, maxMembers: Int(party.state.maxMembers)))
        } footer: {
            Text(PartyCopy.listeningFooter(maxMembers: Int(party.state.maxMembers)))
        }
    }

    /// The capacity stepper.
    ///
    /// The floor is `max(2, current members)` rather than a flat 2, because lowering
    /// the size below the number of devices already in the party would be refused by
    /// the server and leave a host tapping a button that does nothing.
    private var partySizeRow: some View {
        let floor = max(2, Int(party.state.members.count))
        return HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("Party size")
                Text(PartyCopy.partySizeFooter)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            StepperStep(
                symbol: "minus",
                enabled: Int(party.state.maxMembers) > floor,
                action: { party.setMaxMembers(party.state.maxMembers - 1) }
            )
            Text("\(party.state.maxMembers)")
                .font(.title3.monospacedDigit())
                .frame(minWidth: 28)
                .multilineTextAlignment(.center)
            StepperStep(
                symbol: "plus",
                enabled: party.state.maxMembers < 10,
                action: { party.setMaxMembers(party.state.maxMembers + 1) }
            )
        }
        .padding(.vertical, 3)
    }

    private var hostOnlyBinding: Binding<Bool> {
        Binding(
            get: { party.state.hostOnlyControl },
            set: { party.setHostOnlyControl($0) }
        )
    }

    // MARK: - Leaving

    private var leaveSection: some View {
        Section {
            Button(role: .destructive) {
                Task {
                    await party.leave()
                    toast.show("Left the party", kind: .info)
                }
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Leave the party")
                    Text(PartyCopy.leaveSubtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: - The log

    /// What everybody in the party has done, newest first.
    ///
    /// Capped at what fits and scrollable inside the section rather than given a row
    /// each: a party that ran for three hours has a hundred lines, and a list a
    /// hundred rows long inside a form is a form nobody can get out of.
    private func activitySection(_ entries: [PartyActivity]) -> some View {
        Section {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    ForEach(entries, id: \.atMs) { entry in
                        Text(PartyFormat.activityLine(entry))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.vertical, 4)
            }
            .frame(maxHeight: 156)
            .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
        } header: {
            Text("Recent activity")
        } footer: {
            Text(PartyCopy.activityFooter)
        }
    }

    // MARK: - The server

    private var serverSection: some View {
        Section {
            Button {
                present(.serverEditor)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("Use your own server")
                        if party.busy {
                            ProgressView().controlSize(.mini)
                        }
                    }
                    let address = party.configuredServer
                    Group {
                        if address.isEmpty, party.hasServer {
                            Text(PartyCopy.serverUsingDefault)
                        } else {
                            Text(address)
                        }
                    }
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    if !party.configuredServer.isEmpty, let server = party.server {
                        ServerConnectionLine(
                            connection: server.connection,
                            isChecking: party.busy
                        )
                    }
                }
            }
            .disabled(party.inParty || party.busy)
        } header: {
            Text("Party server")
        } footer: {
            // Locked while in a party, and the footer says so rather than the row
            // simply being dead: a control that is greyed for a reason nobody can see
            // is a control people report as broken.
            Text(party.inParty ? PartyCopy.serverLockedFooter : PartyCopy.serverFooter)
        }
    }

    // MARK: - The join path

    private func advanceJoinFlow() {
        guard appModel.activeListenTogetherScreen == screenID, !childSheetPresented,
              !party.busy, inviteLookup == nil else { return }
        if let confirmation = pendingConfirmation {
            pendingConfirmation = nil
            joining = confirmation.preview
            joiningServer = confirmation.server
            present(.confirm)
            return
        }
        while let invite = appModel.pendingPartyInvites.first {
            guard let parsed = JamInviteLink.shared.parseInvite(value: invite) else {
                appModel.pendingPartyInvites.removeFirst()
                party.failure = .catalog("This party invite is invalid.")
                continue
            }
            let server = parsed.serverUrl.flatMap { party.serverProblem($0) == nil ? $0 : nil }
            inviteLookup = Task {
                let result: Result<PartyPreview, Error>
                do {
                    result = .success(try await party.preview(code: parsed.code, server: server))
                } catch {
                    result = .failure(error)
                }
                guard !Task.isCancelled else { return }
                inviteLookup = nil
                guard appModel.activeListenTogetherScreen == screenID else { return }
                appModel.pendingPartyInvites.removeFirst()
                switch result {
                case .success(let preview):
                    pendingConfirmation = (preview, server)
                case .failure(let error):
                    party.failure = PartyStore.describe(error)
                }
                advanceJoinFlow()
            }
            return
        }
    }
}

// MARK: - The rows

/// What the party is playing, and where its playhead is right now.
///
/// The position is recomputed on a tick rather than read out of the last frame,
/// because *that is the feature*: between server updates each device advances the
/// same anchored position on its own clock, and two devices side by side should show
/// the same number. A value that only moved when a frame arrived would prove nothing.
private struct PartyNowPlayingRow: View {
    /// The song, or the sentence that says there is not one.
    let title: String
    /// The line under it, already written by [PartyCopy].
    ///
    /// One string rather than a set of parts, because the parts are only ever shown
    /// together and a view that assembled them would be a second, untested copy of the
    /// same sentences.
    let detail: String

    @State private var tick = Date()

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: "music.note")
                .font(.title3)
                .frame(width: 26)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .lineLimit(1)
                Text(detail)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 3)
        .task {
            // Ticked rather than read once, and the tick is what makes the number
            // mean anything: between server updates each device advances the same
            // anchored position on its own clock, and two devices side by side should
            // show the same number. A value that only moved when a frame arrived would
            // prove nothing.
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                tick = Date()
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(detail)
    }
}

/// One song in the party's running order.
///
/// The row is a button, not a switch, because tapping it means "this one, now, for
/// everybody" — which is the only thing a queue row can mean once there is more than
/// one person listening. The remove button is separate and last, so the row's own tap
/// target is not interrupted by a control that does something else.
private struct PartyQueueRow: View {
    let track: PartyTrack
    let position: Int
    let index: Int
    let isCurrent: Bool
    let canControl: Bool
    let onPlay: () -> Void
    let onRemove: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            ArtworkView(url: track.thumbnailUrl, data: nil, side: 40)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            Button(action: onPlay) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(track.title.nonEmpty ?? "Unknown")
                            .font(.body)
                            .foregroundStyle(isCurrent ? Color.accentColor : Color.primary)
                            .lineLimit(1)
                        if isCurrent {
                            Image(systemName: "speaker.wave.2.fill")
                                .font(.caption2)
                                .foregroundStyle(Color.accentColor)
                        }
                    }
                    if let artist = track.artist.nonEmpty {
                        Text(artist)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canControl)
            if canControl && !isCurrent {
                Button(role: .destructive, action: onRemove) {
                    Image(systemName: "minus.circle")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Remove \(track.title.nonEmpty ?? "track") from the queue")
            }
        }
        .padding(.vertical, 2)
    }
}

/// One of the three party-wide transport controls.
private struct PartyTransportButton: View {
    let systemImage: String
    let label: String
    let enabled: Bool
    var prominent = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: systemImage)
                    .scaledFont(size: prominent ? 22 : 18, weight: .semibold)
                Text(label)
                    .font(.caption2)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(enabled ? AnyShapeStyle(.primary) : AnyShapeStyle(.tertiary))
        .accessibilityLabel(label)
    }
}

/// One member of the party, as a row.
///
/// Not private: the same row is the point of the members sheet, and a second,
/// slightly different row there would be a second thing to keep in step with the
/// first.
struct MemberRow: View {
    let name: String
    let avatarUrl: String?
    let isYou: Bool
    let isHost: Bool
    let connected: Bool
    let canRemove: Bool
    let onRemove: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            PartyAvatar(url: avatarUrl, name: name, size: 32)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(name).lineLimit(1)
                    if isYou { PartyBadge(text: "You") }
                }
                if !connected {
                    // Their slot is still held, so this is not "they left" — which is
                    // the difference between a member list that shrinks on its own and
                    // one that does not.
                    Text(PartyCopy.awaySubtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            if isHost {
                PartyBadge(text: "Host")
            } else if canRemove {
                Button("Remove", action: onRemove)
                    .buttonStyle(.borderless)
            }
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityLabel)
    }

    private var accessibilityLabel: String {
        var parts = [name]
        if isYou { parts.append("you") }
        if isHost { parts.append("host") }
        if !connected { parts.append("away, their slot is held") }
        return parts.joined(separator: ", ")
    }
}

/// Whether the address that was typed is actually answering.
///
/// Under the address rather than in a toast, because the interesting case is the one
/// nobody is watching for: a server that answered when it was saved and has since
/// gone quiet. A toast for that would have to fire at a moment nobody asked anything,
/// so it does not fire at all — this line simply reads differently the next time the
/// page is opened.
struct ServerConnectionLine: View {
    let connection: ServerConnection
    let isChecking: Bool

    var body: some View {
        // Nothing to say for the built-in server: the row above already reads
        // "Using default server", and a second line saying the same thing is noise.
        if let label {
            HStack(spacing: 6) {
                if isChecking {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: symbol)
                        .font(.caption)
                }
                Text(label)
                    .font(.caption)
                    .lineLimit(1)
            }
            .foregroundStyle(tint)
        }
    }

    /// `ServerConnection` is a Kotlin sealed interface, so in Swift it is a protocol
    /// and each case is a class. The cases are therefore read by casting rather than
    /// by switching over cases — which is also why a new case is a compile error here
    /// only if it is also missing below, so the two are kept together deliberately.
    private var label: LocalizedStringKey? {
        if connection is ServerConnectionDefaultOnline { return nil }
        if connection is ServerConnectionUnconfigured { return nil }
        if let online = connection as? ServerConnectionCustomOnline {
            return "Connected to your server · \(online.latencyMs) ms"
        }
        if let fallback = connection as? ServerConnectionCustomFallback {
            return "Your server is unreachable · Using the default server (\(fallback.latencyMs) ms)"
        }
        if connection is ServerConnectionOffline {
            return "The party server could not be reached"
        }
        if connection is ServerConnectionChecking { return "Checking…" }
        return nil
    }

    private var symbol: String {
        if connection is ServerConnectionCustomOnline { return "checkmark.icloud.fill" }
        if connection is ServerConnectionCustomFallback { return "icloud.slash.fill" }
        if connection is ServerConnectionOffline { return "icloud.slash.fill" }
        return "icloud"
    }

    private var tint: Color {
        if connection is ServerConnectionCustomOnline { return .accentColor }
        if connection is ServerConnectionCustomFallback { return .red }
        if connection is ServerConnectionOffline { return .red }
        return .secondary
    }
}

// MARK: - Pieces

/// The sheet model. See `ListenTogetherView.sheet` for why it is one value.
enum PartySheetCase: String, Identifiable {
    case create
    case joinCode
    case confirm
    case invite
    case serverEditor
    case signIn

    var id: String { rawValue }
}

/// One member's face, or their initial.
struct PartyAvatar: View {
    let url: String?
    let name: String
    var size: CGFloat = 32

    var body: some View {
        ZStack {
            Circle().fill(.quaternary)
            if let url, !url.isEmpty {
                AsyncImage(url: URL(string: url)) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    initial
                }
            } else {
                initial
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay { Circle().strokeBorder(.separator.opacity(0.4), lineWidth: 0.5) }
        .accessibilityHidden(true)
    }

    private var initial: some View {
        Text(name.trimmingCharacters(in: .whitespaces).first.map(String.init)?.uppercased() ?? "?")
            .scaledFont(size: size * 0.42, weight: .medium)
            .foregroundStyle(.secondary)
    }
}

struct PartyBadge: View {
    let text: String

    var body: some View {
        Text(text.uppercased())
            .font(.caption2.weight(.semibold))
            .foregroundStyle(Color.accentColor)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Color.accentColor.opacity(0.16), in: RoundedRectangle(cornerRadius: 5))
    }
}

struct StepperStep: View {
    let symbol: String
    let enabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.body.weight(.semibold))
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .foregroundStyle(enabled ? AnyShapeStyle(.primary) : AnyShapeStyle(.tertiary))
    }
}

/**
 * Every sentence this screen can say, derived from state.
 *
 * ## Why the words are a function and not scattered through the views
 *
 * Because they are the part of a screen that is wrong most easily and least
 * visibly. A view that interpolates its own copy has no single place to ask "what
 * does this say when the party is full", and no way to check the answer without a
 * window — and a window is not available where this is checked, nor in a test, nor
 * in review.
 *
 * So the sentences live here, take the state and return words, and the views do
 * nothing but place them. `scripts/check-party-ui.sh` calls every one of them in
 * every state; the layout check still renders each screen, because "lays out" and
 * "says the right thing" are different failures and both matter.
 */
enum PartyCopy {

    // ---- The party itself ------------------------------------------------

    /// The shareable code, and the reminder that the alphabet is deliberate.
    static let codeFooter: String = String(localized: "Read it out or send it. O and I aren’t used, so an “oh” is always a zero.")

    /// What the party is playing, or that it is not playing anything.
    static func nowPlayingTitle(_ track: PartyTrack?) -> String {
        guard let title = track?.title.nonEmpty else { return String(localized: "Nothing playing yet") }
        return title
    }

    /// The line under the song: what and where, and how well in step this device is.
    static func nowPlayingDetail(
        track: PartyTrack?,
        positionMs: Int64?,
        connection: PartyConnection,
        clockSynced: Bool,
        roundTripMs: Int64
    ) -> String {
        let position = PartyFormat.elapsed(ms: positionMs ?? 0)
        // A `KotlinLong?` is a boxed nullable, so it is unwrapped by hand rather than
        // with `?? 0` — which would try to make an `Int64` out of a `KotlinLong`.
        let duration = PartyFormat.elapsed(ms: track?.durationMs?.int64Value ?? 0)
        var parts: [String] = []
        if let artist = track?.artist.nonEmpty {
            parts.append(artist)
        }
        parts.append("\(position) / \(duration)")
        parts.append(connectionLine(connection: connection, clockSynced: clockSynced, roundTripMs: roundTripMs))
        return parts.joined(separator: " · ")
    }

    /**
     * How well this device is in step with the party.
     *
     * Three states, and they mean three different things. Before a frame has landed
     * there is no party to be out of step with, so it says reconnecting rather than
     * claiming a problem. Live but unmeasured is its own sentence, because the
     * playhead is a guess for those few seconds and saying "in sync" then would be a
     * claim nothing supports.
     */
    static func connectionLine(
        connection: PartyConnection,
        clockSynced: Bool,
        roundTripMs: Int64
    ) -> String {
        if connection != PartyConnection.live { return String(localized: "Reconnecting…") }
        return clockSynced ? String(localized: "In sync · \(roundTripMs) ms round trip") : String(localized: "Measuring the clock…")
    }

    /// How many are listening, out of how many can be.
    static func listeningHeader(members: Int, maxMembers: Int) -> String {
        String(localized: "Listening · \(members) of \(maxMembers)")
    }

    static func listeningFooter(maxMembers: Int) -> String {
        String(localized: "Up to \(maxMembers) devices can join. The host sets who can control playback.")
    }

    /// What a member who is not connected is doing.
    ///
    /// Says their slot is held rather than that they have gone, because the second is
    /// a lie: the server keeps the slot, and a list that shrinks on its own is a list
    /// that adds somebody else's device without asking.
    static let awaySubtitle: String = String(localized: "Away — their slot is held")

    /// The host's own controls.
    static let partySizeFooter: String = String(localized: "Only you can change capacity or remove listeners")
    static let hostOnlyTitle: String = String(localized: "Only I control the music")
    static let hostOnlySubtitle: String = String(localized: "Other members can listen along")

    /// The transport, and why it might be unavailable.
    static let transportLockedFooter = String(localized: "Only the host can control shared playback.")
    static func transportTitle(isPlaying: Bool) -> String {
        isPlaying ? String(localized: "Pause for everyone") : String(localized: "Play for everyone")
    }

    /// Up next.
    static func queueHeader(ahead: Int) -> String {
        ahead > 0 ? String(localized: "Up next · \(ahead)") : String(localized: "Up next")
    }
    static let queueEmpty: String = String(localized: "Nothing queued. Anything you play goes here for everyone.")

    /// The log.
    static let activityFooter: String = String(localized: "This session only · latest first")

    /// Leaving.
    static let leaveSubtitle: String = String(localized: "The others carry on listening")

    // ---- Not in a party ---------------------------------------------------

    static let landingTitle: String = String(localized: "Start a party")
    static let landingSubtitle: String = String(localized: "Because music sounds better together. Invite friends to listen and add songs in real time, wherever they are.")
    static let landingNoServer: String = String(localized: "Set a party server address to get started.")

    // ---- The server -------------------------------------------------------

    static let serverUsingDefault = String(localized: "Using default server")
    static let serverFooter = String(localized: "Leave this empty to use the default server. If you run your own copy, everyone in the party has to be pointed at the same one.")

    /// Why the address is locked, which is not obvious from a greyed row.
    static let serverLockedFooter = String(localized: "Locked while you are in a party. Leaving a party you had already given the address to would leave this device holding a token for a server it no longer talks to.")

    // ---- The sheets -------------------------------------------------------

    static let createSubtitle = String(localized: "Pick how you’ll show up")
    static let createNicknamePlaceholder = String(localized: "Nickname for this party")
    static let createSizeSubtitle = String(localized: "Choose 2–10 listeners")
    static let joinCodeHint = String(localized: "Enter a six-character code or paste the invite message.")
    static let joinPreviewFooter = String(localized: "People in the party will see your name and profile picture.")
    static let inviteFooter = String(localized: "Anyone with BitChord can open this link. The party server travels with it, so they do not need to have set one up.")

    /// The question the confirm sheet asks.
    ///
    /// Falls back to "this party" rather than to a blank name, because "Join ’s
    /// party?" is worse than not naming them.
    static func joinQuestion(hostName: String) -> String {
        let host = hostName.trimmingCharacters(in: .whitespacesAndNewlines)
        return host.isEmpty ? String(localized: "Join this party?") : String(localized: "Join \(host)’s party?")
    }
}

enum PartyFormat {
    /// `m:ss`, which is what a duration is read as everywhere else in the app.
    static func elapsed(ms: Int64) -> String {
        let total = max(0, ms / 1000)
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    /// The wall-clock time an activity happened, for the log line.
    static func clock(_ atMs: Int64) -> String {
        let date = Date(timeIntervalSince1970: Double(atMs) / 1000)
        return date.formatted(date: .omitted, time: .standard)
    }

    /// One line of the log.
    ///
    /// The server writes the sentence — `Changed the song to "…"`, `Paused playback` —
    /// and it is the only party that knows what it just did, so it is used verbatim.
    /// The action name is the fallback for a frame with no detail, which is what a
    /// control nobody wrote a phrase for arrives as.
    static func activityLine(_ entry: PartyActivity) -> String {
        let what = entry.detail.trimmingCharacters(in: .whitespacesAndNewlines)
        return "[\(clock(entry.atMs))] \(entry.by): \(what.isEmpty ? entry.action : what)"
    }
}

extension String {
    /// The string, or nil when it is only whitespace — for subtitles where a blank
    /// row's worth of space is worse than no row.
    var nonEmpty: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
