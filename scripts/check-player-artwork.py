#!/usr/bin/env python3
"""Exercise production handoff/artwork methods without an engine, network or iOS SDK."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]

def declaration(source, marker):
    start = source.index(marker)
    end = source.index('{', start) + 1
    depth = 1
    while depth:
        depth += (source[end] == '{') - (source[end] == '}')
        end += 1
    return source[start:end]

with tempfile.TemporaryDirectory(prefix='bitchord-artwork-') as directory:
    scratch = Path(directory)
    methods = []
    for file, marker in [
        ('PlaybackController+EngineEvents.swift', 'func handleState('),
        ('PlaybackController+EngineEvents.swift', 'func handleDuration('),
        ('PlaybackController+EngineEvents.swift', 'func handleError('),
        ('PlaybackController+EngineEvents.swift', 'func recordSourceFailure('),
        ('PlaybackController+EngineEvents.swift', 'func handleHandoff('),
        ('PlaybackController+EngineEvents.swift', 'func nextPlayableIndex('),
        ('PlaybackController+AutomixState.swift', 'func refreshArtwork('),
        ('PlaybackController+AutomixState.swift', 'func retryArtworkAfterNetworkChange('),
    ]:
        source = (root / 'AppleApp/Sources/PlaybackSession' / file).read_text(encoding='utf-8')
        methods.append(declaration(source, marker))
    # Keep synchronous widget publication. The remainder prepares native audio.
    results = (root / 'AppleApp/Sources/PlaybackSession/PlaybackController+LoadResults.swift').read_text(encoding='utf-8')
    sync = declaration(results, 'func syncEngineQueueNext()')
    methods.append(sync[:sync.index('nextPreparationTask?.cancel()')] + '}')
    legacy = (root / 'AppleApp/Sources/PlaybackSession/NowPlayingController.swift').read_text(encoding='utf-8')
    player = [declaration(legacy, marker) for marker in
              ('func update(id: String', 'func stop()', 'private func fetchArtwork(')]
    (scratch / 'Production.swift').write_text('import Foundation\nextension PlaybackController {\n'
        + '\n'.join(methods) + '\n}\nextension LegacyPlayer {\n' + '\n'.join(player) + '\n}', encoding='utf-8')
    output = scratch / 'checks'
    subprocess.run(['swiftc', '-swift-version', '5', '-parse-as-library',
        str(scratch / 'Production.swift'),
        str(root / 'AppleApp/Sources/PlaybackSession/QueueEntry.swift'),
        str(root / 'AppleApp/Sources/PlaybackSession/PlaybackRecoveryPolicy.swift'),
        str(root / 'AppleApp/Sources/PlaybackSession/PlaybackEngineEventPolicy.swift'),
        str(root / 'scripts/player-artwork-verify/Checks.swift'), '-o', str(output)], check=True)
    subprocess.run([str(output)], check=True)
