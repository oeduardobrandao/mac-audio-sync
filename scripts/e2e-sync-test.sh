#!/bin/bash
# End-to-end sync measurement on one Mac: a headless Host and a headless Speaker (with a simulated
# clock offset and drift) both render to "virtual outputs" paced by the real clock, then the two
# recordings are cross-correlated. Usage: scripts/e2e-sync-test.sh [source-flag] [offset-ms] [skew-ppm]
#   source-flag: --click (default) or "--files /path/a.mp3"
set -euo pipefail

BIN="${BIN:-.build/release/MacAudioSync}"
SOURCE="${1:---click}"
OFFSET_MS="${2:-7000}"
SKEW_PPM="${3:-80}"
PORT="${PORT:-52811}"
OUT="$(mktemp -d)"

[ -x "$BIN" ] || swift build -c release --product MacAudioSync >/dev/null

echo "Output: $OUT"
# shellcheck disable=SC2086
"$BIN" --host $SOURCE --virtual-output "$OUT/host.wav" --duration 45 --port "$PORT" --name "e2e-host-$$" \
    > "$OUT/host.log" 2>&1 &
HOST_PID=$!
sleep 1
"$BIN" --speaker "127.0.0.1:$PORT" --virtual-output "$OUT/speaker.wav" --duration 40 \
    --fake-offset-ms "$OFFSET_MS" --fake-skew-ppm "$SKEW_PPM" > "$OUT/speaker.log" 2>&1
wait "$HOST_PID" || true

echo "--- speaker log (tail) ---"
tail -5 "$OUT/speaker.log"
echo "--- analysis (positive = speaker later than host) ---"
"$BIN" --analyze "$OUT/host.wav" "$OUT/speaker.wav"
