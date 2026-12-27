#!/usr/bin/env python3
"""Run the offline presence lifecycle and production playlist behavior.

Requires swiftc (macOS or Linux). The gateway uses an in-memory socket; the
library bridge returns controlled success/error responses. No accounts/network.
"""
from pathlib import Path
import os
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
tests = root / 'scripts/playlist-discord-verify'

def declaration(source, marker):
    start = source.index(marker)
    opening = source.index('{', start)
    depth = 1
    end = opening + 1
    while depth:
        if source[end] == '{':
            depth += 1
        elif source[end] == '}':
            depth -= 1
        end += 1
    return source[start:end]

with tempfile.TemporaryDirectory(prefix='bitchord-review-') as scratch:
    scratch = Path(scratch)
    gateway = (root / 'AppleApp/Sources/PlaybackSession/DiscordGateway.swift').read_text()
    (scratch / 'Gateway.swift').write_text(gateway.replace('import BitChordShared', ''))
    # Compile the one-time consent and reconnect logic next to the offline socket.
    account = (root / 'AppleApp/Sources/UI/DiscordLoginView.swift').read_text()
    for path in ('App/BitChordApp.swift', 'PlaybackSession/PlaybackController.swift',
                 'UI/Settings/AccountIntegrationsView.swift'):
        source = (root / 'AppleApp/Sources' / path).read_text()
        assert 'DiscordGateway.shared.connect(' not in source
        assert 'getSecret(key: "discord_token")' not in source
    assert 'discord_rpc_enabled' not in gateway
    startup = (root / 'AppleApp/Sources/App/BitChordApp.swift').read_text()
    settings = (root / 'AppleApp/Sources/UI/Settings/AccountIntegrationsView.swift').read_text()
    assert startup.index('SecretStoreWiring.install()') < startup.index('DiscordSession.shared.restoreIfNeeded()')
    assert 'DiscordSession.shared.keychainUnavailable' in startup
    assert 'if let id = request, session.isCurrent(id)' in account
    assert 'guard session.hasConsented || acceptsRisk' in account
    disclosure = declaration(account, 'if !session.hasConsented {')
    for message in ('I understand the account and privacy risks', 'Discord account automation policy',
                    'This unofficial integration', 'When enabled, BitChord sends'):
        assert message in disclosure and account.count(message) == 1 and message not in settings
    assert 'if discord.hasConsented {' in settings and 'get: { discord.sharingRequested }' in settings
    assert 'discord.reconnect()' in settings and 'discord.disable()' in settings
    assert 'Enable until I quit' not in account and 'Sharing is off at launch' not in settings
    assert '.nonPersistent()' in account and '\n        .onDisappear { cancelPending() }' in account
    assert account.index('.onDisappear { cancelPending() }') > account.index('.confirmationDialog(')
    (scratch / 'Consent.swift').write_text('import Foundation\nimport Observation\n' +
        declaration(account, '@MainActor @Observable final class DiscordSession'))
    library = (root / 'AppleApp/Sources/App/LibraryActions.swift').read_text()
    addition = declaration(library, 'static func addToPlaylist(')
    batch = declaration(library, 'static func addToPlaylists(')
    dto = declaration(library, 'struct UserPlaylistDTO:')
    removal = declaration(library, 'static func removeFromPlaylist(')
    callback = declaration(library, 'private final class DoneCB:')
    add_callback = declaration(library, 'private final class PlaylistAddCB:')
    (scratch / 'Library.swift').write_text(
        'import Foundation\n@MainActor enum LibraryActions {\n' + addition + '\n' + batch + '\n' + removal + '\n}\n' + callback + '\n' + add_callback + '\n' + dto)
    files = [str(scratch / 'Gateway.swift'), str(scratch / 'Consent.swift'), str(scratch / 'Library.swift'),
             str(tests / 'Stubs.swift'), str(tests / 'Checks.swift')]
    model = (root / 'AppleApp/Sources/App/InnertubeDetail.swift').read_text()
    (scratch / 'Model.swift').write_text('import Foundation\n' + declaration(model, 'struct DetailPageModel:'))
    detail = (root / 'AppleApp/Sources/UI/DetailView.swift').read_text()
    picker = (root / 'AppleApp/Sources/UI/PlaylistAddSongsView.swift').read_text()
    (scratch / 'Detail.swift').write_text('import Foundation\n@MainActor final class DetailHarness {\n'
        'var page: DetailPageModel?; var browseId = "VLtest"\n'
        'var controller = ContextFixture(); var continuation: String?\n'
        'var consumedTokens = Set<String>(); var pageRequestID = UUID()\n'
        'private var pageAccount: DetailAccount?; var loadMoreTask: Task<Void, Never>?\n'
        'func trigger() { if pageAccount == nil { pageAccount = currentAccount }; requestMoreIfNeeded() }\n'
        'struct Auth { var sessionEpoch = 0 }; var auth = Auth()\n'
        'var suggested: [DetailPageModel.SongPayload] = []\n'
        'var addedSongsNeedReload = false\n'
        'func canAddSongs(_ page: DetailPageModel) -> Bool { page.playlistOwned == true }\n'
        'func add(_ song: QueueEntry) async throws { try await addRecommendedSong(song) }\n'
        'func refresh() { mirrorPlaybackContext() }\n'
        'func more() async { await loadMore(request: pageRequestID, account: currentAccount) }\n'
        + declaration(detail, 'private struct DetailAccount:') + '\n'
        + declaration(detail, 'private var currentAccount:') + '\n'
        + declaration(picker, 'static func candidates(') + '\n'
        + declaration(detail, 'private func addRecommendedSong(') + '\n'
        + declaration(detail, 'private var playbackOwnsPaging:') + '\n'
        + declaration(detail, 'private func requestMoreIfNeeded()') + '\n'
        + declaration(detail, 'private func mirrorPlaybackContext()') + '\n'
        + declaration(detail, 'private func applyingPlaylistEdits(') + '\n'
        + declaration(detail, 'private func loadMore(') + '\n}\n' + declaration(picker, 'struct PlaylistAddError:'))
    (scratch / 'Picker.swift').write_text('import Foundation\n@MainActor final class PickerHarness {\n'
        'var saving: String?; var added = Set<String>(); var saveError: String?\n'
        'var accountGeneration: Int64? = PageSession.generation(); var receiptScope: String?; var uncertainSong: QueueEntry?\n'
        'var readMembers: (() async throws -> Set<String>)?; var add: (QueueEntry) async throws -> Void = { _ in }\n'
        'func tap(_ song: QueueEntry) async { await save(song) }\n'
        + declaration(picker, 'private func save(') + '\n}')
    files += [str(root / 'AppleApp/Sources/App/PlaylistAddReceipts.swift'), str(scratch / 'Picker.swift'), str(scratch / 'Model.swift'), str(scratch / 'Detail.swift'),
              str(root / 'AppleApp/Sources/PlaybackSession/QueueEntry.swift')]
    actions = (root / 'AppleApp/Sources/UI/ActionMenus.swift').read_text()
    (scratch / 'MultiPicker.swift').write_text('import Foundation\n@MainActor final class MultiPickerHarness {\n'
        'var playlists: [UserPlaylistDTO] = []; var selected = Set<String>(); var adding = false\n'
        'var listGeneration: Int64? = PageSession.generation()\n'
        'var unresolvedNames = [String](); var showingPartialResult = false; var dismissed = false\n'
        'var request = (videoId: "multi-video", title: "Multi"); func dismiss() { dismissed = true }\n'
        'func tap() { addToSelected() }\n' + declaration(actions, 'private func addToSelected()') + '\n}')
    files += [str(scratch / 'MultiPicker.swift'), str(root / 'AppleApp/Sources/PlaybackSession/PlaybackQueueWindow.swift')]
    controller = (root / 'AppleApp/Sources/PlaybackSession/PlaybackController.swift').read_text()
    presence = (root / 'AppleApp/Sources/PlaybackSession/PlaybackController+Autoplay.swift').read_text()
    (scratch / 'Controller.swift').write_text('import Foundation\n@MainActor final class PresenceHarness {\n'
        'struct WidgetFixture { func publish(entry: QueueEntry?, isPlaying: Bool, canNext: Bool, canPrevious: Bool) {} }\n'
        'let widgetPublisher = WidgetFixture(); var canPlayNext = false; var canPlayPrevious = false\n'
        'var liveSearchQueue: UUID?\n'
        'var pendingStartGeneration: UInt64?; var playGeneration: UInt64 = 1\n'
        'var current: QueueEntry?; var position = 0.0; var duration = 100.0; var playbackRate = 1.0\n'
        'var isPlaying: Bool { state == .playing }; var sharedPartyPlaybackIsPlaying: Bool?\n'
        + declaration(controller, 'var state: PlaybackState') + '\n'
        + declaration(presence, 'func publishPresence()') + '\n}')
    files.append(str(scratch / 'Controller.swift'))
    downloads = (root / 'AppleApp/Sources/UI/Library/DownloadsView.swift').read_text()
    local = (root / 'AppleApp/Sources/PlaybackSession/LocalLibrary.swift').read_text()
    store = (root / 'AppleApp/Sources/PlaybackSession/DownloadStore.swift').read_text()
    (scratch / 'SavedArtwork.swift').write_text('import Foundation\n'
        + declaration(local, 'struct LocalTrack:') + '\n'
        + declaration(store, 'struct DownloadedTrack:') + '\n'
        + 'extension QueueEntry {\n' + declaration(controller, 'static func from(_ track: LocalTrack)') + '\n}\n'
        + 'final class DownloadsFixture { var items: [DownloadedTrack] = [] }\n'
        + 'final class DownloadsHarness { let store = DownloadsFixture(); var tracks: [LocalTrack] { localTracks }\n'
        + declaration(downloads, 'private var localTracks:') + '\n}\n')
    files.append(str(scratch / 'SavedArtwork.swift'))
    edits = root / 'AppleApp/Sources/App/PlaylistEdits.swift'
    if edits.exists():
        files.append(str(edits))
    executable = str(scratch / 'checks')
    subprocess.run(['swiftc', '-swift-version', '5', '-parse-as-library', *files, '-o', executable], check=True)
    subprocess.run([executable], check=True, env=dict(os.environ, HOME=str(scratch),
                   CFFIXED_USER_HOME=str(scratch), XDG_CONFIG_HOME=str(scratch)))
