#!/usr/bin/env python3
"""Exercise Apple UI and Replay actions against controlled responses on Linux/macOS."""
from pathlib import Path
import subprocess
import tempfile

repo = Path(__file__).resolve().parents[1]
fixture = repo / "scripts/apple-ui-state-verify"
with tempfile.TemporaryDirectory(prefix="bitchord-ui-state-") as directory:
    temp = Path(directory)
    spotify = (repo/"AppleApp/Sources/UI/SpotifyImportSheet.swift").read_text()
    sidebar = (repo/"AppleApp/Sources/UI/RootView.swift").read_text()
    search = (repo/"AppleApp/Sources/UI/SearchView.swift").read_text()
    jio = (repo/"AppleApp/Sources/PlaybackSession/JioSaavn.swift").read_text()
    genres = (repo/"AppleApp/Sources/PlaybackSession/ArtistFacts.swift").read_text()
    equalizer = (repo/"AppleApp/Sources/UI/EqualizerView.swift").read_text()
    saved = (repo/"AppleApp/Sources/UI/Library/SavedPlaylistsView.swift").read_text()
    detail = (repo/"AppleApp/Sources/UI/DetailView.swift").read_text()
    actions = (repo/"AppleApp/Sources/UI/ActionMenus.swift").read_text()
    def section(source, start, end):
        return source[source.index(start):source.index(end, source.index(start))]
    def portable(source):
        return source.replace("@State ", "").replace("private ", "")
    state = section(spotify, "    @State private var link", "    private var matchedRows")
    busy = section(spotify, "    private var busy:", "    var body:")
    handling = section(spotify, "    private func loadPlaylistsIfPossible", "    private func create()")
    # At the production call site this is a value-type View. Our reference-type adapter needs an explicit capture.
    handling = handling.replace("group.addTask {", "group.addTask { [self] in")
    entities = section(spotify, "struct SpotifyImportRow:", "private struct SpotifyImportRowView:")
    payloads = section(spotify, "private struct SpotifyPlaylistsPayload:", "/// The Kotlin bridge calls back")
    (temp/"Import.swift").write_text((fixture/"Import.swift").read_text().rstrip()[:-1] +
        portable(state + busy + handling) + "}\n" + portable(entities + payloads))
    ipad = section(sidebar, "    private func loadSidebarPlaylists()", "    /// The tabs that are pages")
    mac = section(sidebar, "    private func loadMacPlaylists()", "    #endif")
    (temp/"Sidebar.swift").write_text((fixture/"Sidebar.swift").read_text().rstrip()[:-1] + portable(ipad+mac) + "}")
    load = section(search, "    private func loadLibrary()", "    /// The Library source's column")
    reset = section(search, "    private func synchronizeSearchAccount()", "    /// Focus the field.")
    first = section(search, "    private func currentSearch(", "    /// One query answered")
    first = first.replace("Task { @MainActor in", "Task { @MainActor [self] in")
    paging = section(search, "    private func loadMore()", "\n}\n")
    # Capture the unstructured task so the test can await each response deterministically.
    paging = paging.replace("Task { @MainActor in", "lastLoad = Task { @MainActor [self] in")
    shelves = section(saved, "@MainActor @Observable", "/// A saved-collections grid")
    permission = section(jio, "    static var isEnabled:", "    static func search(")
    (temp/"Search.swift").write_text((fixture/"Search.swift").read_text().rstrip()[:-1] +
                                     portable(load + reset + first + paging) + "\n}\n" + shelves +
                                     "\nextension JioPermissionProbe {\n" + permission + "}\n")
    (temp/"Genres.swift").write_text((fixture/"Genres.swift").read_text() + "\n" +
                                     genres.replace("import BitChordShared", ""))
    tuning = section(equalizer, "enum EqualizerTuning {", "/// Apple port")
    gain = section(equalizer, "    static func formatGain", "\n}\n")
    (temp/"Tuning.swift").write_text("import Foundation\n" + tuning + "enum EqualizerView {\n" + gain + "\n}")
    scan = section(saved, "    nonisolated private static func m3uPlaylists", "    /// The scanned folder")
    edit = section(detail, "    private var editableGeneration:", "    private func loadCanvas(")
    account = section(detail, "    private struct DetailAccount:", "    // An editable library playlist")
    more = section(detail, "    private func loadMore(request:", "    private func mirrorPlaybackContext()")
    more = more.replace("Task { @MainActor in", "Task { @MainActor [self] in")
    toggles = section(detail, "    private func toggleSave(", "    private var editableGeneration:")
    create = section(actions, "    private func createPlaylist()", "    private func addToSelected()")
    create = create.replace("Task {", "creation = Task { [self] in")
    (temp/"PlaylistActions.swift").write_text("import Foundation\nextension PlaylistProbe {\n" +
                                       portable(scan + account + more + toggles + edit + create) + "\n}")
    binary = temp/"checks"
    subprocess.run(["swiftc","-swift-version","5","-parse-as-library","-o",str(binary),
                    str(temp/"Import.swift"),str(temp/"Sidebar.swift"),str(temp/"Search.swift"),
                    str(temp/"Genres.swift"),str(temp/"Tuning.swift"),str(fixture/"Checks.swift"),
                    str(repo/"AppleApp/Sources/UI/Library/PlaylistFileReader.swift"),
                    str(temp/"PlaylistActions.swift"),str(fixture/"Playlists.swift")],check=True)
    subprocess.run([str(binary),str(temp)], check=True, timeout=30)
