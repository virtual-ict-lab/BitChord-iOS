#!/usr/bin/env bash
# Fetch the development/CI Automix graphs into native-core/fixtures/models/.
#
# The app downloads both graphs at runtime from the project's GitHub release
# assets; nothing is bundled, so this cache lives outside AppleApp/Resources and
# a dev-box fetch can never end up inside an .app. The tests in models.rs and
# the corpus scorecard read the same directory by default.
#
# Pinned to release tags and checked against the length and SHA-256 the app
# itself verifies (see AutomixModelStore.swift). A tag can be re-pointed; a
# digest and a byte count cannot, and a dev box and a listener's device must end
# up with the same bytes or parity claims mean nothing.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEST="$ROOT/native-core/fixtures/models"
for item in "$ROOT/native-core" "$ROOT/native-core/fixtures" "$DEST"; do
  if [[ -L "$item" ]]; then
    echo "Refusing a symlink in the model cache path" >&2
    exit 1
  fi
done

# Beat This! final0, dynamic int8 (CPJKU, MIT).
BEAT_URL="https://github.com/bagumamartin/BitChord/releases/download/model-beat-this-final0-v1/beat_this_full_int8.onnx"
BEAT_SHA="9f10e5efa37d3e120da2121141825fe54b23b487b32dd25a54f89039fd8f85cb"
BEAT_BYTES=23478460

# open-unmix umxhq vocals, dynamic int8 on MatMul/Gemm only (SigSep/Inria, MIT).
VOCALS_URL="https://github.com/bagumamartin/BitChord/releases/download/model-umxhq-vocals-v1/vocals_umxhq_int8.onnx"
VOCALS_SHA="7eba6bebce0cc2e2d3b5c0e490a8074e66ce27f64170c6802b245740dcaf21ef"
VOCALS_BYTES=23209009

fetch() {
  python3 -I "$ROOT/scripts/coreml/verified_download.py" "$@"
}

fetch "$BEAT_URL" "$DEST/beat_this.onnx" "$BEAT_SHA" "$BEAT_BYTES"
fetch "$VOCALS_URL" "$DEST/vocals_umxhq_int8.onnx" "$VOCALS_SHA" "$VOCALS_BYTES"
ls -lh "$DEST/beat_this.onnx" "$DEST/vocals_umxhq_int8.onnx"
