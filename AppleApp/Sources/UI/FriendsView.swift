import SwiftUI

struct FriendsHomeSection: View {
    private let store = FriendsStore.shared
    @Environment(PlaybackController.self) private var controller

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            PushLink {
                FriendsView()
            } label: {
                HStack {
                    Label("Friends", systemImage: "person.2")
                        .font(.headline)
                    Spacer()
                    let pending = store.requests.count + store.invites.count
                    if pending > 0 { Text(pending, format: .number).monospacedDigit() }
                    Image(systemName: "chevron.forward")
                        .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                }
                .contentShape(Rectangle()).frame(minHeight: 44)
            }
            .buttonStyle(.plain)
            if store.account != nil {
                ForEach(store.friends.filter { $0.nowPlaying != nil }.prefix(3)) { friend in
                    if let track = friend.nowPlaying {
                        FriendListeningButton(name: friend.nickname, track: track) {
                            controller.play([track.queueEntry()], boundedContext: true)
                        }
                    }
                }
            }
        }
    }
}

private struct FriendListeningButton: View {
    let name: String
    let track: FriendTrack
    let play: () -> Void

    var body: some View {
        Button(action: play) {
            HStack(spacing: 12) {
                Image(systemName: "play.circle.fill").font(.title2).foregroundStyle(.tint)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text("\(name) is listening").font(.caption).foregroundStyle(.secondary)
                    Text(verbatim: [track.title, track.artist].filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.callout).lineLimit(2)
                }
                Spacer(minLength: 0)
            }.frame(minHeight: 44).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityHint("Play this song")
    }
}

struct FriendsView: View {
    private let store = FriendsStore.shared
    @Environment(PlaybackController.self) private var controller
    @Environment(PartyStore.self) private var party
    @Environment(AuthController.self) private var auth
    @Environment(AppModel.self) private var appModel
    @Environment(ToastCenter.self) private var toast
    @Environment(\.locale) private var locale

    @State private var endpoint = ""
    @State private var nickname = ""
    @State private var friendCode = ""
    @State private var submitting = false
    @State private var failure: String?
    @State private var confirmation: Confirmation?
    @State private var showingConfirmation = false

    private enum Confirmation {
        case remove(String, String), createParty(String, String), disconnect, delete
    }

    var body: some View {
        Form {
            if let message = failure ?? store.errorMessage {
                Text(verbatim: locale.appCatalogString(message)).foregroundStyle(.red)
                    .textSelection(.enabled)
                if !auth.signedIn, message == locale.appCatalogString("Sign in to YouTube Music to host a party.") {
                    Button("Sign in to YouTube Music") { auth.loginPresented = true }
                }
            }
            if submitting || store.isBusy { ProgressView().accessibilityLabel("Loading") }
            if let account = store.account {
                Section("My friend code") {
                    Text(verbatim: account.nickname)
                    HStack {
                        Text(verbatim: account.code).font(.headline.monospaced()).textSelection(.enabled)
                        Spacer()
                        ShareLink(item: account.code) { Image(systemName: "square.and.arrow.up") }
                            .accessibilityLabel("Share friend code")
                    }
                }
                requestsSection
                if !store.invites.isEmpty { invitationsSection }
                friendsSection
                if !store.mixes.isEmpty {
                    Section("Friends Mixes") {
                        ForEach(store.mixes) { mix in
                            PushLink { FriendsMixView(mixID: mix.id) } label: {
                                VStack(alignment: .leading) {
                                    Text(verbatim: mix.title)
                                    Text("Created by \(mix.fromName)").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                        if store.hasMoreMixes {
                            Button("Show more mixes") { perform { try await store.loadMoreMixes() } }
                        }
                    }
                }
                sharingSection
                Section("Friends account") {
                    Text(verbatim: store.configuredEndpoint).font(.footnote).textSelection(.enabled)
                    Button("Disconnect this device") { confirm(.disconnect) }
                    Button("Delete friends account", role: .destructive) { confirm(.delete) }
                }
            } else {
                connectionSection
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Friends")
        .disabled(submitting)
        .onAppear { if endpoint.isEmpty { endpoint = store.configuredEndpoint } }
        .task(id: store.account?.id) {
            guard store.account != nil else { return }
            try? await store.refresh()
        }
        .refreshable {
            guard store.account != nil else { return }
            do { try await store.refresh(); failure = nil } catch { failure = error.localizedDescription }
        }
        .confirmationDialog("Friends", isPresented: $showingConfirmation, titleVisibility: .visible, presenting: confirmation) { item in
            switch item {
            case let .remove(id, _):
                Button("Remove friend", role: .destructive) { perform { try await store.remove(friendID: id) } }
            case let .createParty(id, _):
                Button("Create party and invite") { perform { try await sendInvite(to: id, createIfNeeded: true) } }
            case .disconnect:
                Button("Disconnect this device", role: .destructive) { store.disconnect(); failure = nil; friendCode = "" }
            case .delete:
                Button("Delete friends account", role: .destructive) {
                    perform { try await store.deleteAccount(); friendCode = "" }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { item in
            switch item {
            case let .remove(_, name): Text("Remove \(name) from your friends?")
            case let .createParty(_, name): Text("Create a listening party and send an invitation to \(name)?")
            case .disconnect: Text("Disconnecting stops updates and clears your shared song sample. If the server is unreachable, reconnect to it later to clear the sample. Your friends and existing mixes are kept.")
            case .delete: Text("This deletes your friends profile and its shared data from this server. It cannot be undone.")
            }
        }
    }

    private var connectionSection: some View {
        Section {
            TextField("Friends server URL", text: $endpoint)
                .autocorrectionDisabled()
                #if os(iOS)
                .keyboardType(.URL).textInputAutocapitalization(.never)
                #endif
            TextField("Nickname for a new profile", text: $nickname)
            Button("Connect to friends server") {
                perform {
                    try await store.connect(endpoint: endpoint.trimmingCharacters(in: .whitespacesAndNewlines),
                                            nickname: nickname.trimmingCharacters(in: .whitespacesAndNewlines))
                }
            }
            .disabled(endpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || nickname.count > 48)
        } footer: {
            Text("Enter the HTTPS address from your server operator. Friends on the same server can find you by code. Sharing your current song and recent songs for Friends Mix is on by default.")
        }
    }

    private var requestsSection: some View {
        Section("Friend requests") {
            TextField("10-character friend code", text: $friendCode)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.characters)
                #endif
            Button("Send friend request") {
                perform {
                    try await store.request(code: friendCode.trimmingCharacters(in: .whitespacesAndNewlines).uppercased())
                    friendCode = ""
                    toast.show("Friend request sent")
                }
            }.disabled(friendCode.trimmingCharacters(in: .whitespacesAndNewlines).count != 10)
            ForEach(store.requests) { request in
                VStack(alignment: .leading, spacing: 8) {
                    Text(verbatim: request.nickname).font(.headline)
                    HStack {
                        Button("Accept") { perform { try await store.accept(requesterID: request.id) } }
                        Button("Decline", role: .destructive) { perform { try await store.decline(requesterID: request.id) } }
                    }.buttonStyle(.bordered)
                }
            }
        }
    }

    private var invitationsSection: some View {
        Section("Party invitations") {
            ForEach(store.invites) { invite in
                VStack(alignment: .leading, spacing: 6) {
                    Text(verbatim: invite.fromName).font(.headline)
                    HStack {
                        Button("Preview invitation") {
                            guard let link = PartyStore.appInvite(in: invite.link) else {
                                failure = locale.appCatalogString("This party invite is invalid.")
                                return
                            }
                            if !appModel.pendingPartyInvites.contains(link) { appModel.pendingPartyInvites.append(link) }
                            if appModel.activeListenTogetherScreen == nil { appModel.partySheet = .listenTogether }
                        }
                        Button("Dismiss") { perform { try await store.dismiss(inviteID: invite.id) } }
                    }.buttonStyle(.bordered)
                }
            }
        }
    }

    private var friendsSection: some View {
        Section("My friends") {
            if store.friends.isEmpty {
                Text("Exchange friend codes and accept a request to listen together.").foregroundStyle(.secondary)
            }
            ForEach(store.friends) { friend in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(verbatim: friend.nickname).font(.headline)
                        Spacer()
                        Menu {
                            Button("Invite to listening party") {
                                guard auth.signedIn || party.inParty else {
                                    failure = locale.appCatalogString("Sign in to YouTube Music to host a party.")
                                    return
                                }
                                if party.inParty { perform { try await sendInvite(to: friend.id, createIfNeeded: false) } }
                                else { confirm(.createParty(friend.id, friend.nickname)) }
                            }
                            Button("Create and share Friends Mix") {
                                perform {
                                    _ = try await store.makeMix(friendID: friend.id)
                                    toast.show("Friends Mix shared")
                                }
                            }
                            Button("Remove friend", role: .destructive) { confirm(.remove(friend.id, friend.nickname)) }
                        } label: {
                            Image(systemName: "ellipsis.circle").frame(minWidth: 44, minHeight: 44)
                        }.accessibilityLabel("Actions for \(friend.nickname)")
                    }
                    if let track = friend.nowPlaying {
                        FriendListeningButton(name: friend.nickname, track: track) {
                            controller.play([track.queueEntry()], boundedContext: true)
                        }
                    }
                }
            }
        }
    }

    private var sharingSection: some View {
        Section {
            Toggle("Share current song", isOn: Binding(get: { store.sharingPresence }, set: { value in
                perform { try await store.setSharingPresence(value) }
            }))
            Toggle("Share recent songs for Friends Mix", isOn: Binding(get: { store.sharingTaste }, set: { value in
                perform { try await store.setSharingTaste(value) }
            }))
        } header: {
            Text("Listening privacy")
        } footer: {
            Text("Share up to 10 songs from this month’s Replay for Friends Mix. Turning this off clears your sample when the server is reachable. Mixes already shared are kept.")
        }
    }

    private func sendInvite(to friendID: String, createIfNeeded: Bool) async throws {
        guard let ownerID = store.account?.id, store.friends.contains(where: { $0.id == friendID }) else { return }
        let endpoint = store.configuredEndpoint
        party.syncFromCoordinator()
        guard !party.busy else {
            failure = locale.appCatalogString("Please wait for the party to finish connecting.")
            return
        }
        if !party.inParty, createIfNeeded {
            guard auth.signedIn else {
                failure = locale.appCatalogString("Sign in to YouTube Music to host a party.")
                return
            }
            do {
                let name = party.nickname.isEmpty ? (store.account?.nickname ?? "") : party.nickname
                try await party.create(nickname: name, autoplay: true)
            } catch {
                failure = PartyStore.describe(error).text(in: locale)
                return
            }
        }
        party.syncFromCoordinator()
        guard store.account?.id == ownerID, store.configuredEndpoint == endpoint,
              store.friends.contains(where: { $0.id == friendID }) else { return }
        guard party.inParty, let link = party.inviteLink else {
            failure = locale.appCatalogString("A party invitation link is not available yet.")
            return
        }
        try await store.invite(friendID: friendID, link: link.absoluteString)
        toast.show("Party invitation sent")
    }

    private func confirm(_ value: Confirmation) {
        confirmation = value
        showingConfirmation = true
    }

    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        guard !submitting else { return }
        submitting = true
        failure = nil
        Task { @MainActor in
            defer { submitting = false }
            do { try await action() } catch { failure = error.localizedDescription }
        }
    }
}

private struct FriendsMixView: View {
    let mixID: String
    private let store = FriendsStore.shared
    @Environment(PlaybackController.self) private var controller
    @Environment(ToastCenter.self) private var toast
    @State private var saveError: String?

    var body: some View {
        List {
            if let mix = store.mixes.first(where: { $0.id == mixID }) {
                if mix.tracks.isEmpty {
                    Text("This mix has no songs yet.").foregroundStyle(.secondary)
                } else {
                    Section {
                        Button { play(mix, at: 0) } label: { Label("Play mix", systemImage: "play.fill") }
                        Button { save(mix) } label: { Label("Save mix to Library", systemImage: "plus") }
                        ShareLink(item: shareText(mix)) { Label("Share track list", systemImage: "square.and.arrow.up") }
                    }
                    if let saveError { Text(verbatim: saveError).foregroundStyle(.red) }
                    Section("Songs") {
                        ForEach(Array(mix.tracks.enumerated()), id: \.offset) { index, track in
                            Button { play(mix, at: index) } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(verbatim: track.title)
                                    Text(verbatim: track.artist).font(.caption).foregroundStyle(.secondary)
                                }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            }.buttonStyle(.plain)
                        }
                    }
                }
            } else { Text("This mix is no longer available.") }
        }.navigationTitle(Text(verbatim: store.mixes.first(where: { $0.id == mixID })?.title ?? "Friends Mix"))
    }

    private func play(_ mix: FriendMix, at index: Int) {
        controller.play(mix.tracks.map { $0.queueEntry() }, at: index, context: mix.title,
                        contextID: "friends-mix:" + mix.id, shuffleRequested: controller.shuffleEnabled, boundedContext: true)
    }

    private func save(_ mix: FriendMix) {
        let tracks = mix.tracks.map { track in
            ImportedPlaylistTrack(id: track.id, title: track.title, artist: track.artist,
                                  videoId: track.id, thumbnailUrl: track.thumbnailURL)
        }
        do {
            _ = try ImportedPlaylistStore.shared.save(title: mix.title, sourceName: "Friends Mix " + mix.id, tracks: tracks)
            saveError = nil
            toast.show("Mix saved to Library")
        } catch { saveError = error.localizedDescription }
    }

    private func shareText(_ mix: FriendMix) -> String {
        ([mix.title] + mix.tracks.map { track in
            "\(track.title) — \(track.artist)\nhttps://music.youtube.com/watch?v=\(track.id)"
        }).joined(separator: "\n\n")
    }
}
