#!/usr/bin/env python3
"""Drive the production Spotify and sidebar view actions with controlled asynchronous responses on Linux/macOS."""
from pathlib import Path
import subprocess
import tempfile

repo = Path(__file__).resolve().parents[1]
fixture = repo / "scripts/apple-ui-state-verify"
with tempfile.TemporaryDirectory(prefix="bitchord-ui-state-") as directory:
    temp = Path(directory)
    spotify = (repo/"AppleApp/Sources/UI/SpotifyImportSheet.swift").read_text()
    sidebar = (repo/"AppleApp/Sources/UI/RootView.swift").read_text()
    def section(source, start, end):
        return source[source.index(start):source.index(end, source.index(start))]
    def portable(source):
        return source.replace("@State ", "").replace("private ", "")
    state = section(spotify, "    @State private var link", "    private var hasCookie")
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
    binary = temp/"checks"
    subprocess.run(["swiftc","-swift-version","5","-parse-as-library","-o",str(binary),
                    str(temp/"Import.swift"),str(temp/"Sidebar.swift"),str(fixture/"Checks.swift")],check=True)
    subprocess.run([str(binary)], check=True, timeout=15)
