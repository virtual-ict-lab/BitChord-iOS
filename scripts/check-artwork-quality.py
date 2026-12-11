#!/usr/bin/env python3
"""Exercise production artwork requests, disk cache and sidecars with a controlled CDN."""
from pathlib import Path
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[1]
session = root / 'AppleApp/Sources/PlaybackSession'
fixture = root / 'scripts/artwork-quality-verify/Checks.swift'
with tempfile.TemporaryDirectory(prefix='bitchord-renditions-') as work:
    out = Path(work)
    store = (session / 'OfflineArtworkStore.swift').read_text().split('enum OfflineArtwork {')[0]
    store = store.replace('import BitChordShared', '')
    if sys.platform.startswith('linux'):
        # Apple ImageIO/CryptoKit aren't shipped with Swift for Linux. Keep all
        # lookup, credential scoping, IO, coalescing and selection code as-is.
        for module in ('CryptoKit', 'ImageIO', 'UniformTypeIdentifiers'):
            store = store.replace('import ' + module, '')
        start = store.index('    nonisolated private static func digest(_ value: Data)')
        end = store.index('    nonisolated static func coverURL(', start)
        store = store[:start] + '''    nonisolated private static func digest(_ value: Data) -> String {
            String(value.reduce(UInt64(14695981039346656037)) { ($0 ^ UInt64($1)) &* 1099511628211 }, radix: 16)
        }
''' + store[end:]
        start = store.index('    nonisolated private static func dimensions(')
        end = store.index('    nonisolated static func pixels(', start)
        store = store[:start] + '''    nonisolated private static func dimensions(_ data: Data) -> (width: Int, height: Int)? {
            guard let text = String(data: data, encoding: .utf8) else { return nil }
            let parts = text.split(separator: "x")
            guard parts.count == 2, let w = Int(parts[0]), let h = Int(parts[1]), w > 0, h > 0 else { return nil }
            return (w, h)
        }
''' + store[end:]
        start = store.index('    nonisolated static func normalized(')
        end = store.index('    private func read(', start)
        store = store[:start] + '''    nonisolated static func normalized(_ data: Data) -> Data? { pixels(data) == nil ? nil : data }
''' + store[end:]
    (out / 'Store.swift').write_text(store)
    loader = (session / 'ArtworkRequests.swift').read_text()
    (out / 'Loader.swift').write_text('#if canImport(FoundationNetworking)\nimport FoundationNetworking\n#endif\n' + loader)
    binary = out / 'checks'
    subprocess.run(['swiftc', '-swift-version', '5', '-parse-as-library', str(out/'Store.swift'), str(out/'Loader.swift'),
                    str(session/'SharedArtwork.swift'), str(fixture), '-o', str(binary)], check=True)
    subprocess.run([str(binary), str(out/'fixtures')], check=True)
