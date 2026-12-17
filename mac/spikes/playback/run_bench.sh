#!/bin/zsh
# HW vs SW decode cost for 4 x 1080p (3 H.265 + 1 H.264) at 1x and 4x, from the fake server.
#   mac/spikes/playback/run_bench.sh FOOTAGE_DIR RESULTS_DIR [PYTHON]
set -u
FOOT=${1:?footage dir}; OUT=${2:?results dir}; PY=${3:-python3}
HERE=${0:A:h}; BIN=$HERE/.build/release/PlaybackSpike
mkdir -p "$OUT"
for dec in hw sw; do for sp in 1 4; do
  "$PY" "$HERE/fake_ws.py" "$FOOT" --port 8097 > "$OUT/bench-fake.out" 2>&1 & FAKE=$!
  sleep 2
  "$BIN" --footage "$FOOT" --scenario play --speed $sp --duration 30 --decoder $dec --out "$OUT/bench-$dec-${sp}x.txt" > "$OUT/bench-$dec-${sp}x.stdout" 2>&1
  kill $FAKE; wait $FAKE 2>/dev/null
  echo "$dec ${sp}x: $(grep -E '^resources' "$OUT/bench-$dec-${sp}x.txt")"
done; done
