import SwiftUI
import WebKit
import BitChordShared

/// The Rich Presence switch belongs to this device. All windows share one
/// request identity so a late callback cannot turn sharing back on.
@MainActor @Observable final class DiscordSession {
    static let shared = DiscordSession()
    private static let removalKey = "discord_local_removal_pending"
    private static let preferenceKey = "discord_rpc_enabled"
    private static let consentKey = "discord_presence_consent"
    private let defaults: UserDefaults
    private(set) var removalPending: Bool
    private(set) var hasConsented: Bool
    private(set) var enabled = false
    // Keep the switch operable while a locked Keychain delays reconnection.
    private(set) var sharingRequested: Bool {
        didSet { defaults.set(sharingRequested, forKey: Self.preferenceKey) }
    }
    private(set) var keychainUnavailable = false
    private(set) var rejected = false
    private(set) var pending: UUID?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let removing = defaults.bool(forKey: Self.removalKey)
        removalPending = removing
        let approved = !removing && defaults.bool(forKey: Self.consentKey)
        hasConsented = approved
        sharingRequested = approved && defaults.bool(forKey: Self.preferenceKey)
    }

    // A previous one-launch sign-in or an old RPC preference alone does
    // not imply a request to start sharing on every launch.
    func restoreIfNeeded() -> Bool {
        guard hasConsented, sharingRequested else { return false }
        return reconnect()
    }

    private func forgetConsent() {
        hasConsented = false
        defaults.removeObject(forKey: Self.consentKey)
        sharingRequested = false
    }

    private func savedSignIn() -> String? {
        let saved = Keychain.read("discord_token")
        keychainUnavailable = !saved.available
        guard saved.available else { return nil }
        guard let value = saved.value, !value.isEmpty else {
            if hasConsented { forgetConsent() }
            return nil
        }
        return value
    }

    @discardableResult
    func refreshSignIn() -> Bool {
        guard hasConsented, !enabled, !removalPending, pending == nil else { return false }
        if sharingRequested { return restoreIfNeeded() }
        _ = savedSignIn()
        return false
    }

    func reconnect(accepting: Bool = false) -> Bool {
        guard hasConsented || accepting, !enabled, !removalPending, !rejected, pending == nil,
              let token = savedSignIn(), let id = begin(accepting: accepting),
              finish(id, commit: { true }) else { return false }
        DiscordGateway.shared.connect(token: token)
        return true
    }

    func begin(accepting: Bool = false) -> UUID? {
        guard hasConsented || accepting, !removalPending, !enabled, pending == nil else { return nil }
        let id = UUID()
        pending = id
        rejected = false
        DiscordBridge.shared.beginSession()
        return id
    }

    func isCurrent(_ id: UUID) -> Bool {
        pending == id && DiscordBridge.shared.isAllowed()
    }

    func finish(_ id: UUID, commit: () -> Bool) -> Bool {
        guard isCurrent(id) else { return false }
        guard commit() else { disable(); return false }
        pending = nil
        keychainUnavailable = false
        // Remember approval only after an active request successfully saved
        // or reopened the local sign-in. Turning off sharing keeps approval.
        defaults.set(true, forKey: Self.consentKey)
        hasConsented = true
        sharingRequested = true
        enabled = true
        DiscordGateway.shared.onRejection = { [weak self] in
            guard let self, self.enabled else { return }
            self.enabled = false
            self.rejected = true
            self.sharingRequested = false
            DiscordBridge.shared.endSession()
            DiscordGateway.shared.onRejection = nil
        }
        return true
    }

    func cancel(_ id: UUID) {
        if pending == id { disable() }
    }

    func disable() {
        sharingRequested = false
        pending = nil
        rejected = false
        DiscordGateway.shared.onRejection = nil
        if enabled { DiscordGateway.shared.clearPresence() }
        enabled = false
        DiscordBridge.shared.endSession()
        DiscordGateway.shared.disconnect()
    }

    func remove(removeSecret: (String) -> Bool) -> Bool {
        disable()
        // Keep only a retry marker. Never reopen a credential that the user
        // tried to delete, even if Keychain is locked and the app restarts.
        removalPending = true
        defaults.set(true, forKey: Self.removalKey)
        forgetConsent()
        keychainUnavailable = false
        for key in ["discord_token", "discord_username", "discord_name", "discord_avatar", "discord_info_dismissed"] {
            defaults.removeObject(forKey: key)
        }
        guard removeSecret("discord_token") else { return false }
        defaults.removeObject(forKey: Self.removalKey)
        removalPending = false
        return true
    }
}

struct DiscordSessionView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(PlaybackController.self) private var controller
    private let session = DiscordSession.shared
    @State private var request: UUID?
    @State private var confirming = false
    @State private var validating = false
    @State private var acceptsRisk = false
    @State private var message: LocalizedStringKey?

    var body: some View {
        NavigationStack {
            Group {
                if let id = request, session.isCurrent(id) {
                    if validating {
                        ProgressView("Checking Discord sign-in…")
                    } else {
                        DiscordWebView { token in
                            guard session.isCurrent(id), !validating else { return }
                            validating = true
                            DiscordBridge.shared.validateToken(token: token, callback: TokenAdapter { ok, _ in
                                Task { @MainActor in
                                    guard session.isCurrent(id) else { return }
                                    validating = false
                                    request = nil
                                    guard ok else {
                                        session.cancel(id)
                                        message = "Could not verify the Discord session. Try signing in again."
                                        return
                                    }
                                    guard session.finish(id, commit: { Keychain.put("discord_token", token) }) else {
                                        message = "Keychain could not save the change. Unlock your device and try again."
                                        return
                                    }
                                    DiscordGateway.shared.connect(token: token)
                                    if controller.isPlaying { controller.publishPresence() }
                                }
                            })
                        }
                    }
                } else {
                    options
                }
            }
            .navigationTitle("Discord")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { cancelPending(); dismiss() }
                }
                if session.enabled {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                    }
                }
            }
            .confirmationDialog("Remove saved Discord sign-in?", isPresented: $confirming, titleVisibility: .visible) {
                Button("Remove", role: .destructive) {
                    let cleared = session.remove { Keychain.clear($0) }
                    acceptsRisk = false
                    message = cleared ? "Discord sign-in data has been removed from this device." : nil
                }
                Button("Cancel", role: .cancel) {}
            }
        }
        // The form, web view and progress indicator replace each other during
        // one request. Only dismissal of the whole sheet cancels that request.
        .onChange(of: session.hasConsented) { _, _ in acceptsRisk = false }
        .onDisappear { cancelPending() }
        #if os(macOS)
        .frame(minWidth: 620, minHeight: 560)
        #endif
    }

    private var options: some View {
        Form {
            if session.sharingRequested || session.pending != nil {
                Section {
                    if session.enabled {
                        Text(LocalizedStringKey(DiscordGateway.shared.connectionStatus))
                    } else if session.keychainUnavailable {
                        Text("Unlock your device to check for a saved Discord sign-in, then try again.")
                    }
                    Button("Disconnect and turn off Rich Presence") {
                        session.disable()
                        message = nil
                    }
                }
            } else if session.removalPending {
                Section {
                    Text("The Discord session may still be in Keychain. Unlock your device and try again.")
                }
            } else {
                Section {
                    if session.rejected {
                        Text("Discord rejected the connection. Sharing is off. If your sign-in expired, remove it below before trying again.")
                    }
                    if !session.hasConsented {
                        Text("This unofficial integration reads a personal Discord session token. It can act as your account. Discord prohibits automated user accounts and may suspend your account.")
                        Text("When enabled, BitChord sends playback details, artwork and links to Discord. Your Discord profile may show what you are listening to.")
                        Text("BitChord uses an existing sign-in or saves a new one in Keychain on this device. Rich Presence reconnects when you launch BitChord until you turn it off.")
                        Link("Discord account automation policy", destination: URL(
                            string: "https://support.discord.com/hc/en-us/articles/115002192352-Automated-User-Accounts-Self-Bots"
                        )!)
                        Toggle("I understand the account and privacy risks", isOn: $acceptsRisk)
                    }
                    if !session.rejected {
                        Button("Enable Rich Presence", action: enable)
                            .disabled(!session.hasConsented && !acceptsRisk)
                    }
                }
            }
            Section {
                if let message { Text(message) }
                Button("Remove saved Discord sign-in", role: .destructive) { confirming = true }
            } footer: {
                Text("This only clears BitChord’s saved sign-in on this device. It does not revoke sessions on Discord.")
            }
        }
        .formStyle(.grouped)
    }

    private func enable() {
        guard session.hasConsented || acceptsRisk else { return }
        message = nil
        if session.reconnect(accepting: acceptsRisk) {
            acceptsRisk = false
            if controller.isPlaying { controller.publishPresence() }
            return
        }
        guard !session.keychainUnavailable else {
            message = "Unlock your device to check for a saved Discord sign-in, then try again."
            return
        }
        guard !session.rejected, let id = session.begin(accepting: acceptsRisk) else { return }
        acceptsRisk = false
        validating = false
        request = id
    }

    private func cancelPending() {
        if let request { session.cancel(request) }
        request = nil
        validating = false
    }
}

#if os(macOS)
private struct DiscordWebView: NSViewRepresentable {
    var onToken: (String) -> Void
    func makeNSView(context: Context) -> WKWebView { context.coordinator.makeWebView() }
    func updateNSView(_ view: WKWebView, context: Context) {}
    func makeCoordinator() -> DiscordTokenHarvester { DiscordTokenHarvester(onToken: onToken) }
}
#else
private struct DiscordWebView: UIViewRepresentable {
    var onToken: (String) -> Void
    func makeUIView(context: Context) -> WKWebView { context.coordinator.makeWebView() }
    func updateUIView(_ view: WKWebView, context: Context) {}
    func makeCoordinator() -> DiscordTokenHarvester { DiscordTokenHarvester(onToken: onToken) }
}
#endif

/// Lifts the session token out of discord.com once the page has signed in —
/// upstream's `DiscordLoginScreen`, on WebKit.
///
/// Two things kept the old version on the login page forever. Discord routes from
/// the login form to the app with `pushState`, so no navigation finishes after
/// sign-in and a `didFinish` hook only ever ran on the form itself. And once the
/// client boots it takes `localStorage` away from the top-level window, so reading
/// it there finds nothing even at the right moment. Watching `url` catches the
/// `pushState`, and a fresh same-origin iframe still has an untouched handle on
/// the store where the token sits.
private final class DiscordTokenHarvester: NSObject, WKNavigationDelegate {
    /// Returns the token, or `''` while the client is still booting so the caller
    /// retries rather than waiting on a snippet that threw.
    private static let tokenSnippet = """
        (function () {
          try {
            if (window.location.origin !== 'https://discord.com') return '';
            var frame = document.createElement('iframe');
            document.body.appendChild(frame);
            var token = frame.contentWindow.localStorage.token;
            document.body.removeChild(frame);
            return token ? JSON.parse(token) : '';
          } catch (e) {
            return '';
          }
        })()
        """
    /// The token lands a moment after the client starts for `/app`, so the first
    /// read is usually empty. Twelve tries half a second apart covers a slow boot.
    private static let maxAttempts = 12

    private let onToken: (String) -> Void
    private weak var webView: WKWebView?
    private var urlObservation: NSKeyValueObservation?
    private var retry: Timer?
    private var attempts = 0
    private var captured = false

    init(onToken: @escaping (String) -> Void) { self.onToken = onToken }

    deinit {
        retry?.invalidate()
        urlObservation?.invalidate()
    }

    func makeWebView() -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: .zero, configuration: configuration)
        webView = view
        view.navigationDelegate = self
        urlObservation = view.observe(\.url, options: [.new]) { [weak self] view, _ in
            let url = view.url
            DispatchQueue.main.async { self?.pageMoved(to: url) }
        }
        view.load(URLRequest(url: URL(string: "https://discord.com/login")!))
        return view
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        pageMoved(to: webView.url)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard navigationAction.targetFrame?.isMainFrame == true else {
            decisionHandler(.allow)
            return
        }
        decisionHandler(SignInNavigation.isDiscordOrigin(navigationAction.request.url) ? .allow : .cancel)
    }

    /// Past the sign-in flow, wherever it landed: `/app` or `/channels/@me`
    /// depending on how the session was established.
    private static func isSignedIn(_ url: URL?) -> Bool {
        guard let url, SignInNavigation.isDiscordOrigin(url) else { return false }
        return !url.path.hasPrefix("/login") && !url.path.hasPrefix("/register")
    }

    private func pageMoved(to url: URL?) {
        retry?.invalidate()
        retry = nil
        guard !captured, Self.isSignedIn(url) else { return }
        // A fresh run of attempts per arrival: a 2FA step can bounce through more
        // than one signed-in-looking address before the store is written.
        attempts = 0
        harvest()
    }

    private func harvest() {
        retry?.invalidate()
        retry = nil
        guard !captured, attempts < Self.maxAttempts, let webView, Self.isSignedIn(webView.url) else { return }
        attempts += 1
        webView.evaluateJavaScript(Self.tokenSnippet) { [weak self] result, _ in
            guard let self, !self.captured, Self.isSignedIn(self.webView?.url) else { return }
            if let token = result as? String, token.count > 20 {
                self.captured = true
                self.onToken(token)
            } else {
                self.retry = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: false) { [weak self] _ in
                    self?.harvest()
                }
            }
        }
    }
}

private final class TokenAdapter: DiscordBridgeTokenCallback {
    let handler: (Bool, String?) -> Void
    init(_ handler: @escaping (Bool, String?) -> Void) { self.handler = handler }
    func onResult(ok: Bool, username: String?) { handler(ok, username) }
}
