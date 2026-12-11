import SwiftUI

struct UpdatesSettingsPage: View {
    @State private var checker = UpdateChecker.shared
    @State private var showingRelease = false
    var body: some View {
        Form {
            Section("Installed") {
                LabeledContent("Version and build", value: checker.currentVersion)
                LabeledContent("Build type") { Text(LocalizedStringKey(checker.buildChannel)) }
                if let revision = checker.revision { LabeledContent("Revision", value: revision).textSelection(.enabled) }
            }
            Section("Latest Published Release") {
                #if os(iOS)
                Text("Open the release page in your browser using a GitHub account with access to this repository. Compare the published build number with the one above.")
                Link("Open Latest Release", destination: ReleaseChannel.current.latestPage)
                #else
                if let release = checker.latest {
                    LabeledContent("Version and build", value: release.identity.label)
                    if let date = release.publishedAt { LabeledContent("Published on", value: date.formatted(date: .abbreviated, time: .omitted)) }
                    Button("What’s New") { showingRelease = true }
                }
                Text(checker.status).font(.callout).foregroundStyle(.secondary)
                if let date = checker.lastCheckedAt { Text("Last successful check: \(date.formatted())").font(.caption).foregroundStyle(.secondary) }
                Button {
                    Task { await checker.check() }
                } label: {
                    if checker.checking { ProgressView("Checking…") } else { Text("Check for Updates") }
                }.disabled(checker.checking)
                #endif
            }
            #if os(macOS)
            if let release = checker.latest {
                Section("Installation") {
                    ReleaseInstallationView(release: release)
                }
            } else {
                Section("Installation") {
                    Text("The latest release page is the single place to find the published iOS IPA and Mac DMG.")
                    Link("Open Latest Release", destination: ReleaseChannel.current.latestPage)
                }
            }
            Section("Automatic Mac Updates") { MacUpdateSettings() }
            #endif
        }
        .formStyle(.grouped)
        .navigationTitle("Version & Updates")
        #if os(macOS)
        .task { await checker.pollOnce() }
        .sheet(isPresented: $showingRelease) {
            if let release = checker.latest { UpdateSheet(release: release) }
        }
        #endif
    }
}
