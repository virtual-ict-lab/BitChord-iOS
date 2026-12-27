import SwiftUI
import WebKit
import BitChordShared

/// A grant belongs to this app process. Separate windows share one request
/// identity so a late callback cannot enable sharing or restore a deleted login.
@MainActor @Observable final class DiscordSession {
    static let shared = DiscordSession()
    private static let removalKey = "discord_local_removal_pending"
    private let defaults: UserDefaults
    private(set) var removalPending: Bool
    private(set) var enabled = false
    private(set) var rejected = false
    private(set) var pending: UUID?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        removalPending = defaults.bool(forKey: Self.removalKey)
    }

    func begin() -> UUID? {
        guard !removalPending, !enabled, pending == nil else { return nil }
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
        enabled = true
        DiscordGateway.shared.onRejection = { [weak self] in
            guard let self, self.enabled else { return }
            self.enabled = false
            self.rejected = true
            DiscordBridge.shared.endSession()
            DiscordGateway.shared.onRejection = nil
        }
        return true
    }

    func cancel(_ id: UUID) {
        if pending == id { disable() }
    }

    func disable() {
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
        defaults.set(false, forKey: "discord_rpc_enabled")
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
    @State private var remember = false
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
                                    guard session.finish(id, commit: { !remember || Keychain.put("discord_token", token) }) else {
                                        message = "Keychain could not save the change. Unlock your device and try again."
                                        return
                                    }
                                    connect(token)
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
            }
            .confirmationDialog("Remove saved Discord sign-in?", isPresented: $confirming, titleVisibility: .visible) {
                Button("Remove", role: .destructive) {
                    let cleared = session.remove { Keychain.clear($0) }
                    acceptsRisk = false
                    remember = false
                    message = cleared ? "Discord sign-in data has been removed from this device." : nil
                }
                Button("Cancel", role: .cancel) {}
            }
        }
        // The form, web view and progress indicator replace each other during
        // one request. Only dismissal of the whole sheet cancels that request.
        .onDisappear { cancelPending() }
        #if os(macOS)
        .frame(minWidth: 620, minHeight: 560)
        #endif
    }

    private var options: some View {
        Form {
            if session.enabled || session.pending != nil {
                Section {
                    if session.enabled {
                        Text(LocalizedStringKey(DiscordGateway.shared.connectionStatus))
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
                    Text("This unofficial integration reads a personal Discord session token. It can act as your account. Discord prohibits automated user accounts and may suspend your account.")
                    Text("When enabled, BitChord sends playback details, artwork and links to Discord. Your Discord profile may show what you are listening to.")
                    Link("Discord account automation policy", destination: URL(
                        string: "https://support.discord.com/hc/en-us/articles/115002192352-Automated-User-Accounts-Self-Bots"
                    )!)
                    Toggle("I understand the account and privacy risks", isOn: $acceptsRisk)
                    Toggle("Save a new sign-in in Keychain on this device", isOn: $remember)
                    Button("Enable until I quit BitChord", action: enable)
                        .disabled(!acceptsRisk)
                } footer: {
                    Text("If a sign-in is already saved, it will be used. Otherwise you will be asked to sign in. Sharing starts off each time you launch BitChord.")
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
        guard acceptsRisk, let id = session.begin() else { return }
        acceptsRisk = false
        message = nil
        let saved = Keychain.read("discord_token")
        guard saved.available else {
            session.cancel(id)
            message = "Unlock your device to check for a saved Discord sign-in, then try again."
            return
        }
        if let token = saved.value, !token.isEmpty {
            guard session.finish(id, commit: { true }) else { return }
            connect(token)
        } else {
            validating = false
            request = id
        }
    }

    private func connect(_ token: String) {
        DiscordGateway.shared.connect(token: token)
        if controller.isPlaying { controller.publishPresence() }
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
