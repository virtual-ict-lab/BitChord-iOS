import SwiftUI
import BitChordShared

/// Add or edit a source that has an address.
///
/// Test is offered rather than required: a server that happens to be asleep is
/// still worth saving, and refusing to store it until it answers would make
/// setting one up from a coffee shop impossible. What Test does buy is the
/// difference between "not answering" and "answering, but not with something
/// this app can use" — a manifest missing its `stream` resource is a mistake
/// worth hearing about before the first track rather than after it.
struct SourceEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(ToastCenter.self) private var toast
    @Environment(\.locale) private var locale

    /// The config being edited, or a blank one for a new source.
    let config: ConfigDocument

    var onSaved: () async -> Void

    @State private var url = ""
    @State private var name = ""
    @State private var testing = false
    @State private var result: TestOutcome?
    @State private var saving = false
    @State private var savedRenewal = Renewal()
    @State private var replacementRenewal = Renewal()

    private struct Renewal {
        var enabled = false
        var link = ""
    }

    struct TestOutcome {
        var name: String
        var detail: String
    }

    private var isNew: Bool { config.id.isEmpty }

    // Editing a provider draft must never send the saved provider's link,
    // including from Test. Reverting to the original address restores its draft.
    private var replacingAddon: Bool {
        config.kind == "ADDON" && !isNew &&
            !SourceResolverBridge.shared.sameAddonAddress(first: config.baseUrl, second: normalised)
    }
    private var renewal: Binding<Renewal> { replacingAddon ? $replacementRenewal : $savedRenewal }
    private var autoRefresh: Bool { renewal.wrappedValue.enabled }
    private var refreshUrl: String { renewal.wrappedValue.link }
    private var preserveUnavailable: Bool {
        !replacingAddon && config.refreshUrlUnavailable == true &&
            refreshUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// The kind's name, passed to the registry as a string.
    ///
    /// Deliberately not the shared enum: a name crosses the bridge without the
    /// host needing a case for it, so a kind added to the registry becomes
    /// editable here without a second list kept in step on this side.
    private var kindName: String { config.kind }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("https://…", text: $url)
                        .privacySensitive()
                        .textContentType(.URL)
                        #if os(iOS)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        #endif
                    TextField("Name (optional)", text: $name)
                } header: {
                    Text("Address")
                } footer: {
                    Text(urlHelp)
                }

                if config.kind == "ADDON" {
                    Section {
                        Toggle("Automatically renew temporary URLs", isOn: renewal.enabled)
                        if autoRefresh {
                            TextField("Renewal link from the addon provider", text: renewal.link)
                                .privacySensitive()
                                .textContentType(.URL)
                                #if os(iOS)
                                .keyboardType(.URL)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                #endif
                        }
                    } header: {
                        Text("Automatic renewal")
                    } footer: {
                        if replacingAddon && (config.refreshEnabled == true || config.refreshUrlUnavailable == true || config.refreshUrl?.isEmpty == false) {
                            Text("Changing the addon address removes the previous renewal link. Enter a new link to renew this address.")
                        } else if config.refreshUrlUnavailable == true {
                            Text("The renewal link is temporarily unavailable. Unlock your device or Keychain, then reopen this editor to edit it.")
                        }
                        Text("Use a renewal link supplied by the addon provider. Supported services can return a fresh addon URL automatically. Pages requiring sign-in or a CAPTCHA need manual renewal.")
                    }
                }

                Section {
                    Button {
                        test()
                    } label: {
                        HStack {
                            Text("Test")
                            Spacer()
                            if testing { ProgressView().controlSize(.small) }
                        }
                    }
                    .disabled(testing || saving || !validConfiguration)

                    if let result, !testing {
                        Label {
                            Text(result.detail)
                        } icon: {
                            Image(systemName: icon(for: result.name))
                                .foregroundStyle(colour(for: result.name))
                        }
                        .font(.subheadline)
                    }

                    Button(isNew ? "Add" : "Save") { save() }
                        .disabled(!validConfiguration || saving)
                }
            }
            .formStyle(.grouped)
            .navigationTitle(isNew ? "Add an addon" : "Edit source")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 380)
        #endif
        .onChange(of: url) { old, new in
            result = nil
            if config.kind == "ADDON", !isNew,
               !SourceResolverBridge.shared.sameAddonAddress(first: old, second: new) {
                replacementRenewal = Renewal()
            }
        }
        .onChange(of: refreshUrl) { _, _ in result = nil }
        .onChange(of: autoRefresh) { _, _ in result = nil }
        .onAppear {
            url = config.baseUrl
            name = config.label
            savedRenewal = Renewal(enabled: config.refreshEnabled ?? false, link: config.refreshUrl ?? "")
        }
    }

    /// The URL as it will be stored.
    ///
    /// Keep the exact module address. Its path resolves relative script URLs
    /// and a slash in its query can be part of a signed link.
    private var normalised: String {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        return config.isModule ? trimmed : trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    private var validConfiguration: Bool {
        let link = refreshUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        if replacingAddon, !link.isEmpty, link == config.refreshUrl?.trimmingCharacters(in: .whitespacesAndNewlines) { return false }
        return !normalised.isEmpty && (!autoRefresh || !link.isEmpty || preserveUnavailable)
    }

    /// What the kind actually needs, said before the field rather than after a
    /// failure.
    private var urlHelp: LocalizedStringKey {
        switch config.kind {
        case "MODULE", "CUSTOM_MODULE":
            return "This HTTPS index selects external JavaScript and future updates. Changing the address turns scripts off. Turn the source on again to review access."
        default:
            return "Paste the addon's root URL or manifest.json address. Public servers require HTTPS. HTTP is allowed only on a trusted local network."
        }
    }

    private func icon(for name: String) -> String {
        switch name {
        case "ok": return "checkmark.circle.fill"
        case "rejected": return "exclamationmark.triangle.fill"
        default: return "wifi.slash"
        }
    }

    private func colour(for name: String) -> Color {
        // Only a rejection is coloured. A server that is merely down will be up
        // again without anyone doing anything, and painting that red trains
        // people to ignore the colour by the time it means something.
        name == "rejected" ? .red : .secondary
    }

    // MARK: - Actions

    /// Test the address *as typed*, without saving it.
    ///
    /// A source that has never been stored has no id, and the probe takes a
    /// config rather than an id precisely so this is possible — otherwise the
    /// only way to find out whether a pasted URL is any good would be to save it
    /// and then remove it again.
    private func test() {
        guard validConfiguration else { return }
        testing = true
        result = nil
        let testedURL = normalised
        let testedRenewal = refreshUrl
        let testedRefresh = autoRefresh
        SourceResolverBridge.shared.probeCandidateWithRefresh(
            kind: kindName, baseUrl: normalised, label: name,
            refreshEnabled: autoRefresh, refreshUrl: refreshUrl,
            callback: Verdict { ok, message in
                Task { @MainActor in
                    testing = false
                    guard testedURL == normalised, testedRenewal == refreshUrl, testedRefresh == autoRefresh else { return }
                    let detail = message ?? ""
                    result = TestOutcome(
                        name: ok ? "ok" : "rejected",
                        // An empty detail is not a pass: the sheet has to say
                        // something when the server answered with nothing usable,
                        // or a blank line reads as a result.
                        detail: detail.isEmpty
                            ? locale.appCatalogString(ok ? "Reachable" : "The server answered, but not with something BitChord can use")
                            : detail,
                    )
                }
            }
        )
    }

    private func save() {
        guard validConfiguration else { return }
        // Refuse a second copy of a source already configured. Same address,
        // different trailing slash, or written as its manifest rather than its
        // root — all the same source, and all of them would otherwise end up as
        // two rows in a list where the order is the whole point.
        if SourceResolverBridge.shared.isDuplicate(
            url: normalised, exceptId: config.id.nilIfEmpty
        ) {
            toast.show("That address is already configured", kind: .failure)
            return
        }
        saving = true
        SourceResolverBridge.shared.saveWithRefresh(
            id: config.id.nilIfEmpty ?? UUID().uuidString,
            kind: kindName,
            label: name,
            baseUrl: normalised,
            enabled: config.enabled,
            refreshEnabled: autoRefresh,
            refreshUrl: refreshUrl,
            preserveUnavailableRefreshUrl: preserveUnavailable,
            expectedBaseUrl: isNew ? nil : config.baseUrl,
            callback: Saved { ok, message in
                Task { @MainActor in
                    guard ok else {
                        saving = false
                        toast.show(message ?? "Could not save this source", kind: .failure)
                        return
                    }
                    dismiss()
                    await onSaved()
                }
            }
        )
    }
}

extension String {
    /// Nil rather than an empty string, for a bridge parameter that means
    /// "except nothing".
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

// MARK: - Bridge callbacks

/// The shared bridges take protocols rather than closures, so each gets a small
/// adapter. Named for what it carries rather than for the bridge it serves, so
/// the file reads as one per question.
private final class Verdict: SourceResolverBridgeActionCallback {
    private let handler: (Bool, String?) -> Void
    init(_ handler: @escaping (Bool, String?) -> Void) { self.handler = handler }
    func onResult(ok: Bool, message: String?) { handler(ok, message) }
}

private final class Saved: SourceResolverBridgeActionCallback {
    private let handler: (Bool, String?) -> Void
    init(_ handler: @escaping (Bool, String?) -> Void) { self.handler = handler }
    func onResult(ok: Bool, message: String?) { handler(ok, message) }
}
