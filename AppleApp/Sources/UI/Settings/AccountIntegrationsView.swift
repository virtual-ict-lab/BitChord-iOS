import SwiftUI
import BitChordShared
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#else
import AppKit
#endif

struct AccountIntegrationsView: View {
    @Environment(AuthController.self) private var auth
    @Environment(\.locale) private var locale
    @Environment(PlaybackController.self) private var controller
    @Binding var loginPresented: Bool
    @Binding var discordPresented: Bool
    private let discord = DiscordSession.shared
    @State private var showingSignOutConfirmation = false

    @State private var lastFmUser = PlatformSettings.shared.getString(key: "lastfm_username", default: "")
    @State private var lastFmSignedIn = ScrobbleBridge.shared.lastFmSignedIn()
    @State private var lastFmAttempt: UUID?
    @State private var lastFmProblem: String?
    @State private var lastFmRemovalFailed = false
    @State private var lastFmEnabled = PlatformSettings.shared.getBoolean(key: "lastfm_enabled", default: false)
    @State private var lastFmScrobble = PlatformSettings.shared.getBoolean(key: "lastfm_scrobble", default: true)
    @State private var lastFmNowPlaying = PlatformSettings.shared.getBoolean(key: "lastfm_nowplaying", default: true)
    @State private var lastFmKey = PlatformSettings.shared.getSecret(key: "lastfm_api_key") ?? ""
    @State private var lastFmSecret = PlatformSettings.shared.getSecret(key: "lastfm_secret") ?? ""
    @State private var listenToken = PlatformSettings.shared.getSecret(key: "listenbrainz_token") ?? ""
    @State private var listenEnabled = PlatformSettings.shared.getBoolean(key: "listenbrainz_enabled", default: false)
    @State private var scrobbleMin = Double(PlatformSettings.shared.getInt(key: "scrobble_min_duration", default: 30))
    @State private var scrobblePercent: Double = {
        let value = Double(PlatformSettings.shared.getFloat(key: "scrobble_delay_percent", default: 0.5))
        return value.isFinite ? min(0.9, max(0.25, value)) : 0.5
    }()
    @State private var scrobbleMax = Double(PlatformSettings.shared.getInt(key: "scrobble_delay_seconds", default: 180))
    @State private var scrobblePrimary = PlatformSettings.shared.getString(key: "scrobble_primary_artist", default: "track")

    var body: some View {
        Form {
            AccountSessionRecovery()
            Section {
                if auth.signedIn {
                    HStack(spacing: 14) {
                        accountAvatar
                        VStack(alignment: .leading, spacing: 3) {
                            (auth.accountName.map { Text(verbatim: $0) } ?? Text("Signed in"))
                                .font(.headline)
                            if let email = auth.accountEmail, !email.isEmpty {
                                Text(email)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 6)

                    // Upstream's `listen_as`, and the reason the account avatar
                    // is not just a picture: a Google account can own several
                    // YouTube channels and they have separate libraries,
                    // histories and scrobbles. Worth a row of its own even with
                    // one channel, because it says which one is in effect —
                    // and with one channel there is nothing to choose, so the
                    // row is hidden rather than shown as a dead end.
                    if (auth.listeningAs?.profiles.count ?? 0) > 1 {
                        PushLink {
                            AccountProfileSheet(scopedAccountId: auth.listeningAs?.id)
                        } label: {
                            SettingsLine(
                                glyph: .listenAs,
                                title: "Listen As",
                                subtitle: (auth.listeningAs?.activeProfile?.subtitle ?? auth.listeningAs?.displayName)
                                    .map { "\($0)" } ?? "Signed in"
                            ) {
                                EmptyView()
                            }
                        }
                    }
                } else {
                    Button {
                        loginPresented = true
                    } label: {
                        SettingsLine(
                            glyph: .person,
                            title: "Sign In",
                            subtitle: "Get personalized recommendations"
                        ) {
                            EmptyView()
                        }
                    }
                    .buttonStyle(.plain)
                }
            }

            if auth.signedIn {
                Section {
                    Button("Sign Out", role: .destructive) {
                        showingSignOutConfirmation = true
                    }
                }
            }

            Section {
                Button {
                    discordPresented = true
                } label: {
                    SettingsLine(
                        glyph: .discord,
                        title: "Discord",
                        subtitle: discordSubtitle
                    ) {
                        EmptyView()
                    }
                }
                .buttonStyle(.plain)
                if discord.hasConsented {
                    Toggle("Rich Presence", isOn: Binding(
                        get: { discord.sharingRequested },
                        set: { requested in
                            guard requested != discord.sharingRequested else { return }
                            if !requested { discord.disable() }
                            else if discord.reconnect() {
                                if controller.isPlaying { controller.publishPresence() }
                            } else {
                                discordPresented = true
                            }
                        }
                    ))
                    .disabled(discord.pending != nil)
                    DiscordCardSettings()
                }
            } header: {
                Text("Rich Presence")
            } footer: {
                Text("Show what you’re playing on your Discord profile. Rich Presence stays on across launches until you turn it off.")
            }

            Section {
                Toggle(isOn: $listenEnabled) {
                    SettingsLine(
                        glyph: .listenBrainz,
                        title: "ListenBrainz",
                        subtitle: hasListenToken ? (listenEnabled ? "Connected" : "Off") : "Enter a token to enable"
                    ) {
                        EmptyView()
                    }
                }
                .disabled(!hasListenToken && !listenEnabled)
                IntegrationCredentialField(title: "User token", value: $listenToken) {
                    AppSettings.shared.setListenBrainzToken(value: $0)
                }
                SettingsSliderRow(
                    glyph: .lastFm,
                    title: "Minimum duration",
                    subtitle: "Songs shorter than this won't scrobble",
                    valueText: "\(Int(scrobbleMin))s",
                    value: $scrobbleMin,
                    range: 10...120,
                    step: 5
                )
                SettingsSliderRow(
                    glyph: .lastFm,
                    title: "Scrobble after",
                    subtitle: "Fraction of the track before a scrobble is sent",
                    valueText: "\(Int((scrobblePercent * 100).rounded()))%",
                    value: $scrobblePercent,
                    range: 0.25...0.9,
                    step: 0.05
                )
                SettingsSliderRow(
                    glyph: .lastFm,
                    title: "Scrobble delay cap",
                    subtitle: "Cap on scrobble delay in seconds",
                    valueText: "\(Int(scrobbleMax))s",
                    value: $scrobbleMax,
                    range: 30...480,
                    step: 10
                )
                Picker(selection: $scrobblePrimary) {
                    Text("Track artist").tag("track")
                    Text("Album artist").tag("album")
                } label: {
                    SettingsLine(
                        glyph: .lastFm,
                        title: "Primary Artist",
                        subtitle: scrobblePrimary == "album"
                            ? "Scrobbles the lead name alone (“A, B & C” as “A”)"
                            : "Scrobbles the full credit as the catalogue gave it"
                    ) {
                        EmptyView()
                    }
                }
            } header: {
                Text("Scrobbling")
            } footer: {
                Text("Scrobble your listens to Last.fm and ListenBrainz.")
            }

            Section {
                Toggle(isOn: $lastFmEnabled) {
                    SettingsLine(
                        glyph: .lastFm,
                        title: "Last.fm",
                        subtitle: !lastFmSignedIn
                            ? "Tap to sign in"
                            : "Signed in as \(lastFmUser)"
                    ) {
                        EmptyView()
                    }
                }
                if lastFmSignedIn {
                    if lastFmEnabled {
                        Toggle("Scrobble Tracks", isOn: $lastFmScrobble)
                        Toggle("Now Playing", isOn: $lastFmNowPlaying)
                    }
                    Button("Sign Out of Last.fm", role: .destructive) {
                        guard AppSettings.shared.setLastFmSession(value: "") else {
                            lastFmRemovalFailed = true
                            return
                        }
                        lastFmRemovalFailed = false
                        lastFmAttempt = nil
                        lastFmProblem = nil
                        lastFmSignedIn = false
                        lastFmUser = ""
                        lastFmEnabled = false
                    }
                    if lastFmRemovalFailed {
                        Text("The Last.fm session is still saved. Unlock your device and try signing out again.")
                            .font(.footnote).foregroundStyle(.red)
                    }
                } else if lastFmEnabled {
                    if lastFmAttempt != nil {
                        ProgressView("Checking…")
                    } else {
                        Button("Authorise Last.fm") { authoriseLastFm() }
                    }
                    if let lastFmProblem {
                        Text(verbatim: locale.appCatalogString(lastFmProblem)).font(.footnote).foregroundStyle(.red)
                    }
                }
                IntegrationCredentialField(title: "API key", value: $lastFmKey) {
                    AppSettings.shared.setLastFmApiKey(value: $0)
                }
                IntegrationCredentialField(title: "Shared secret", value: $lastFmSecret) {
                    AppSettings.shared.setLastFmSecret(value: $0)
                }
            } footer: {
                Text("An API key and shared secret are required to authorise. Don’t share them.")
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Account & Integrations")
        .onChange(of: lastFmEnabled) { _, enabled in
            AppSettings.shared.setLastFmEnabled(value: enabled)
            resetLastFmAttempt()
            refreshLastFm()
            if enabled && !lastFmSignedIn { authoriseLastFm() }
        }
        .onChange(of: lastFmKey) { _, _ in resetLastFmAttempt() }
        .onChange(of: lastFmSecret) { _, _ in resetLastFmAttempt() }
        .modifier(AccountScrobblePersist(
            lastFmScrobble: $lastFmScrobble,
            lastFmNowPlaying: $lastFmNowPlaying,
            listenToken: $listenToken,
            listenEnabled: $listenEnabled,
            scrobblePrimary: $scrobblePrimary,
            controller: controller
        ))
        .onChange(of: scrobbleMin) { _, value in AppSettings.shared.setScrobbleMinDuration(value: Swift.Int32(value)) }
        .onChange(of: scrobblePercent) { _, value in AppSettings.shared.setScrobbleDelayPercent(value: Float(value)) }
        .onChange(of: scrobbleMax) { _, value in AppSettings.shared.setScrobbleDelaySeconds(value: Swift.Int32(value)) }
        .confirmationDialog(
            "Sign Out",
            isPresented: $showingSignOutConfirmation,
            titleVisibility: .visible
        ) {
            Button("Sign Out", role: .destructive, action: auth.signOut)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Signing out requests removal of the shared session from iCloud Keychain. Devices that already adopted it may remain signed in.")
        }
        .onAppear {
            if discord.refreshSignIn(), controller.isPlaying { controller.publishPresence() }
            refreshLastFm()
        }
    }

    private var discordSubtitle: LocalizedStringKey {
        if discord.removalPending { return "Remove saved Discord sign-in" }
        if discord.keychainUnavailable { return "Unlock your device to check for a saved Discord sign-in, then try again." }
        if discord.rejected { return "Discord connection rejected" }
        if !discord.hasConsented { return "Tap to connect" }
        if !discord.enabled { return "Presence off" }
        return LocalizedStringKey(DiscordGateway.shared.connectionStatus)
    }

    private func refreshLastFm() {
        lastFmSignedIn = ScrobbleBridge.shared.lastFmSignedIn()
        lastFmUser = PlatformSettings.shared.getString(key: "lastfm_username", default: "")
    }

    private func resetLastFmAttempt() {
        lastFmAttempt = nil
        lastFmProblem = nil
    }

    private func authoriseLastFm() {
        refreshLastFm()
        guard lastFmEnabled && !lastFmSignedIn && lastFmAttempt == nil else { return }
        let attempt = UUID()
        lastFmAttempt = attempt
        lastFmProblem = nil
        controller.authoriseLastFm { problem in
            guard lastFmAttempt == attempt else { return }
            lastFmAttempt = nil
            lastFmProblem = problem
            refreshLastFm()
        }
    }

    private var hasListenToken: Bool {
        !listenToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    @ViewBuilder
    private var accountAvatar: some View {
        if let url = auth.accountPhotoUrl {
            Avatar(url: url, name: auth.accountName ?? "Account", side: 52)
        } else {
            SettingsGlyph(kind: .person)
                .scaleEffect(1.4)
        }
    }
}

// MARK: - Lyrics sources

private struct AccountScrobblePersist: ViewModifier {
    @Binding var lastFmScrobble: Bool
    @Binding var lastFmNowPlaying: Bool
    @Binding var listenToken: String
    @Binding var listenEnabled: Bool
    @Binding var scrobblePrimary: String
    var controller: PlaybackController

    func body(content: Content) -> some View {
        content
            .onChange(of: lastFmScrobble) { _, value in AppSettings.shared.setLastFmScrobble(value: value) }
            .onChange(of: lastFmNowPlaying) { _, value in AppSettings.shared.setLastFmNowPlaying(value: value) }
            .onChange(of: listenToken) { _, value in
                if value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { listenEnabled = false }
            }
            .onChange(of: scrobblePrimary) { _, value in controller.updateScrobblePrimaryArtist(value) }
            .onChange(of: listenEnabled) { _, value in
                AppSettings.shared.setListenBrainzEnabled(value: value)
            }
    }
}

private struct DiscordCardSettings: View {
    @State private var discordStatus = PlatformSettings.shared.getString(key: "discord_status", default: "online")
    @State private var discordActivity = PlatformSettings.shared.getString(key: "discord_activity_type", default: "listening")
    @State private var discordNameCustom = PlatformSettings.shared.getString(key: "discord_activity_name", default: "")
    @State private var discordSwap = PlatformSettings.shared.getBoolean(key: "discord_swap_title", default: false)
    @State private var discordUseDetails = PlatformSettings.shared.getBoolean(key: "discord_use_details", default: false)
    @State private var discordAdvanced = PlatformSettings.shared.getBoolean(key: "discord_advanced_mode", default: false)
    @State private var discordButton1Text = PlatformSettings.shared.getString(key: "discord_button_1_text", default: "")
    @State private var discordButton1Visible = PlatformSettings.shared.getBoolean(key: "discord_button_1_visible", default: true)
    @State private var discordButton2Text = PlatformSettings.shared.getString(key: "discord_button_2_text", default: "")
    @State private var discordButton2Visible = PlatformSettings.shared.getBoolean(key: "discord_button_2_visible", default: true)

    var body: some View {
        Group {
            Toggle("Lead with the song", isOn: $discordUseDetails)
            Toggle("Customise the card", isOn: $discordAdvanced)
            if discordAdvanced {
                Picker("Status", selection: $discordStatus) {
                    Text("Online").tag("online")
                    Text("Idle").tag("idle")
                    Text("Do Not Disturb").tag("dnd")
                    Text("Invisible").tag("invisible")
                }
                Picker("Activity", selection: $discordActivity) {
                    Text("Listening").tag("listening")
                    Text("Playing").tag("playing")
                    Text("Watching").tag("watching")
                    Text("Competing").tag("competing")
                }
                TextField("Activity name", text: $discordNameCustom)
                Toggle("Swap title and artist", isOn: $discordSwap)
                Toggle("First button", isOn: $discordButton1Visible)
                TextField("First button text", text: $discordButton1Text)
                    .disabled(!discordButton1Visible)
                Toggle("Second button", isOn: $discordButton2Visible)
                TextField("Second button text", text: $discordButton2Text)
                    .disabled(!discordButton2Visible)
            } else {
                Toggle("Swap title and artist", isOn: $discordSwap)
            }
            if discordAdvanced {
                Text("{song_name}, {artist_name} and {album_name} are replaced with the track. The first button opens the song on YouTube Music, the second this project.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .onChange(of: discordStatus) { _, value in AppSettings.shared.setDiscordStatus(value: value) }
        .onChange(of: discordActivity) { _, value in AppSettings.shared.setDiscordActivityType(value: value) }
        .onChange(of: discordNameCustom) { _, value in AppSettings.shared.setDiscordActivityName(value: value) }
        .onChange(of: discordSwap) { _, value in AppSettings.shared.setDiscordSwapTitle(value: value) }
        .onChange(of: discordUseDetails) { _, value in AppSettings.shared.setDiscordUseDetails(value: value) }
        .onChange(of: discordAdvanced) { _, value in AppSettings.shared.setDiscordAdvancedMode(value: value) }
        .onChange(of: discordButton1Text) { _, value in AppSettings.shared.setDiscordButton1Text(value: value) }
        .onChange(of: discordButton1Visible) { _, value in AppSettings.shared.setDiscordButton1Visible(value: value) }
        .onChange(of: discordButton2Text) { _, value in AppSettings.shared.setDiscordButton2Text(value: value) }
        .onChange(of: discordButton2Visible) { _, value in AppSettings.shared.setDiscordButton2Visible(value: value) }
    }
}
