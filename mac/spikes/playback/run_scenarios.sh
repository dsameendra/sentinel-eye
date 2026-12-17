#!/bin/zsh
# Runs the spike's measured scenarios against the fake playback server (no recorder, loopback only).
#   mac/spikes/playback/run_scenarios.sh FOOTAGE_DIR RESULTS_DIR [PYTHON] [JITTER_FREE_FOOTAGE_DIR]
# With the 4th argument (gen_footage.py --codec hevc --jitter 0 --seconds 300) it also runs the jitter-free control.
# FOOTAGE_DIR comes from tools/gen_footage.py. Leaves nothing running.
set -u
FOOT=${1:?footage dir}; OUT=${2:?results dir}; PY=${3:-python3}
HERE=${0:A:h}; BIN=$HERE/.build/release/PlaybackSpike
mkdir -p "$OUT"
cd "$HERE" && swift build -c release 2>&1 | tail -1
fake_start() { "$PY" "$HERE/fake_ws.py" "$FOOT" --port 8097 --log "$OUT/fake.log" > "$OUT/fake.out" 2>&1 & FAKE=$!; sleep 2; }
fake_stop() { kill $FAKE 2>/dev/null; wait $FAKE 2>/dev/null; }
trap fake_stop EXIT
run() { # name args...
  local n=$1; shift
  fake_start
  "$BIN" --footage "$FOOT" "$@" --csv "$OUT/$n.csv" --out "$OUT/$n.txt" > "$OUT/$n.stdout" 2>&1; echo "$n exit $?"
  fake_stop
}
run play1x     --scenario play  --speed 1 --duration 60 --snapshot "$OUT/spike2-1x.png" --snapshot-at 30 --screenshot "$OUT/spike2-1x-screencapture.png"
run play4x     --scenario play  --speed 4 --duration 60
run chaos      --scenario chaos --speed 1 --seed 7
if [ -n "${4:-}" ]; then
  FOOT=$4
  run control1x --scenario play --speed 1 --duration 60
  run control4x --scenario play --speed 4 --start 40 --duration 60
fi
