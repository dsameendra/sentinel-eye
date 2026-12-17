#!/bin/bash
# Orphan test for the lifecycle spike. Never touches data/ (SENTINEL_DATA is a scratch dir) and never the
# recorder (the scratch settings have no connection). Usage: ./test_lifecycle.sh
# Needs the main checkout's .venv (override with SPIKE_PY) and bin/go2rtc reachable from the worktree.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../../.." && pwd)"
MAIN="$(cd "$(git -C "$REPO" rev-parse --git-common-dir)/.." && pwd)"   # main checkout when run from a worktree
SCR="${SPIKE_SCRATCH:-/private/tmp/claude-501/lifecycle-spike}"
DD="$SCR/derived"
APP="$DD/Build/Products/Debug/LifecycleSpike.app"
BID=com.sentineleye.spike.lifecycle
PORT=8092; GAPI=19084; GRTSP=18654; GRTC=18655
DATA="$SCR/data"; CFG="$SCR/config.json"; LOGS="$SCR/logs"
FAILS=0

mkdir -p "$SCR"
# Stage a copy of the backend OUTSIDE ~/Documents. macOS TCC guards Documents/Desktop/Downloads: a child of a
# GUI app that opens a file there blocks on an (invisible, unanswerable) "access files in Documents" prompt.
# SPIKE-4 finding: the real app must run the backend from its bundle / ~/Library, never from the source tree.
STAGE="$SCR/stage"; mkdir -p "$STAGE/bin"
[ -d "$STAGE/.venv" ] || cp -cR "$MAIN/.venv" "$STAGE/.venv"
[ -x "$STAGE/bin/go2rtc" ] || cp "$MAIN/bin/go2rtc" "$STAGE/bin/go2rtc"
: ; cp "$HERE/guardian.py" "$HERE/lan_probe.py" "$STAGE/"
rsync -a --delete "$REPO/app/" "$STAGE/app/"; rsync -a --delete "$REPO/web/" "$STAGE/web/"
PY="$STAGE/.venv/bin/python3"
[ -x "$PY" ] || { echo "no staged venv python"; exit 2; }
if true; then   # incremental, cheap; a stale app would test old code
  (cd "$HERE" && xcodegen generate >/dev/null && xcodebuild -project LifecycleSpike.xcodeproj -scheme LifecycleSpike \
     -derivedDataPath "$DD" build 2>&1 | grep -E "\.swift.*error:|BUILD (SUCCEEDED|FAILED)") || true
fi
[ -d "$APP" ] || { echo "app build missing"; exit 2; }

cleanup() { pkill -KILL -f "$SCR" 2>/dev/null; pkill -KILL -f "LifecycleSpike.app/Contents/MacOS" 2>/dev/null; }
trap cleanup EXIT

alive() { kill -0 "$1" 2>/dev/null; }
port_busy() { lsof -nP -iTCP:"$1" -sTCP:LISTEN >/dev/null 2>&1; }
app_pid() { pgrep -f "LifecycleSpike.app/Contents/MacOS/LifecycleSpike" | head -1; }
kids() { pgrep -P "$1"; }
tree() { local p; for p in $(kids "$1"); do echo "$p"; tree "$p"; done; }
cmd_of() { ps -o command= -p "$1" 2>/dev/null; }

write_cfg() {
  rm -rf "$DATA" "$LOGS"; mkdir -p "$DATA" "$LOGS"
  cat > "$CFG" <<JSON
{"repoRoot":"$STAGE","python":"$PY","dataDir":"$DATA","port":$PORT,"logDir":"$LOGS",
 "guardian":"$STAGE/guardian.py","lanProbe":"$STAGE/lan_probe.py","graceSeconds":8,
 "extraEnv":{"SENTINEL_API_PORT":"$GAPI","SENTINEL_RTSP_PORT":"$GRTSP","SENTINEL_WEBRTC_PORT":"$GRTC"}}
JSON
}
healthy() { [ "$(curl -s -o /dev/null -m 2 -w '%{http_code}' http://127.0.0.1:$PORT/api/status)" = 200 ]; }
wait_healthy() { local i; for i in $(seq 1 ${1:-90}); do healthy && return 0; sleep 1; done; return 1; }

start_app() {
  write_cfg
  open -n -g "$APP" --args --config "$CFG"
  for _ in $(seq 1 30); do APID=$(app_pid); [ -n "$APID" ] && break; sleep 0.5; done
  [ -n "${APID:-}" ] || { echo "app did not launch"; return 1; }
  wait_healthy 90 || { echo "backend never healthy"; return 1; }
  # go2rtc is started before the HTTP server accepts, but give its API a moment
  for _ in $(seq 1 20); do port_busy $GAPI && break; sleep 0.5; done
  sleep 1
  DESC=$(tree "$APID" | tr '\n' ' ')
  GUARD=""; UVI=""; G2=""
  for p in $DESC; do c=$(cmd_of $p)
    case "$c" in *guardian.py*) GUARD=$p;; *"-m uvicorn"*) UVI=$p;; *go2rtc*) G2=$p;; esac
  done
  echo "  tree: app=$APID guardian=$GUARD uvicorn=$UVI go2rtc=$G2 all=[$DESC]"
  # informational: Local Network probe result (child of the app) and proof the backend talks to no remote host
  sleep 1; echo "  probe: $(cat "$LOGS/probe.json" 2>/dev/null)"
  echo "  uvicorn non-loopback sockets: $(lsof -nP -a -p "$UVI" -i 2>/dev/null | awk 'NR>1 && $9 !~ /127\.0\.0\.1|\*:|localhost/' | wc -l | tr -d ' ')"
  [ -n "$GUARD" ] && [ -n "$UVI" ] && [ -n "$G2" ]
}

# assert_gone "label" pids...  (after waiting 5 s)
assert_gone() {
  local label="$1"; shift; local bad="" p
  sleep 5
  echo "  guardian log: $(grep -h 'guardian:' "$LOGS/backend.log" 2>/dev/null | tr '\n' '|')"
  for p in "$@"; do alive "$p" && bad="$bad $p($(cmd_of $p | cut -c1-60))"; done
  for pt in $PORT $GAPI; do port_busy $pt && bad="$bad port$pt"; done
  [ -z "$(app_pid)" ] || bad="$bad app$(app_pid)"
  if [ -z "$bad" ]; then echo "PASS  $label"; else echo "FAIL  $label: survivors:$bad"; FAILS=$((FAILS+1)); cleanup; fi
}

wait_app_exit() { local i; for i in $(seq 1 $(( $1 * 2 ))); do [ -z "$(app_pid)" ] && return; sleep 0.5; done; }
# mech "<guardian reason regexp>" graceful|"" : the pass must come from the intended mechanism, not a fallback
mech() {
  local why bad=""
  why=$(grep -h 'guardian:' "$LOGS/backend.log" 2>/dev/null | head -1)
  echo "$why" | grep -Eq "$1" || bad="guardian reason '$why' !~ /$1/"
  if [ "${2:-}" = graceful ]; then grep -q 'applicationShouldTerminate' "$LOGS/supervisor.log" || bad="$bad; no applicationShouldTerminate in supervisor.log"; fi
  if [ -n "${3:-}" ]; then grep -q "$3" "$LOGS/supervisor.log" || bad="$bad; supervisor.log lacks '$3'"; fi
  if [ -z "$bad" ]; then echo "PASS  mechanism ok ($1)"; else echo "FAIL  mechanism: $bad"; FAILS=$((FAILS+1)); fi
}
scenario() {   # name, action, expected guardian reason, graceful|""
  echo "--- $1"
  if ! start_app; then echo "FAIL  $1: start"; FAILS=$((FAILS+1)); cleanup; return; fi
  local all="$APID $DESC"
  eval "$2"
  [ "${4:-}" = graceful ] && wait_app_exit 30   # .terminateLater: app lives until the group is gone (grace 8 s + 3 s)
  assert_gone "$1" $all
  mech "$3" "${4:-}" "${5:-}"
  sleep 1
}

scenario "1 Cmd-Q (osascript quit)" 'osascript -e "tell application id \"$BID\" to quit" >/dev/null' "signal" graceful
scenario "2 SIGTERM app" 'kill -TERM $APID' "signal" graceful "signal 15 -> terminate"
scenario "3 SIGKILL app" 'kill -KILL $APID' "pipe-eof|app-exit"

echo "--- 4 SIGKILL uvicorn (expect restart, no orphan go2rtc)"
if start_app; then
  OLD="$APID $DESC"; OLDUVI=$UVI; OLDG2=$G2; OLDGUARD=$GUARD
  kill -KILL $OLDUVI
  sleep 2
  ok=1; why=""
  for p in $OLDUVI $OLDG2 $OLDGUARD; do alive $p && { ok=0; why="$why old-survivor:$p"; }; done
  wait_healthy 60 || { ok=0; why="$why never-healthy-again"; }
  NEWUVI=""; NEWG2=""
  for p in $(tree "$APID"); do c=$(cmd_of $p)
    case "$c" in *guardian.py*) ;; *"-m uvicorn"*) NEWUVI=$p;; *go2rtc*) NEWG2=$p;; esac; done
  { [ -n "$NEWUVI" ] && [ "$NEWUVI" != "$OLDUVI" ] && [ -n "$NEWG2" ] && [ "$NEWG2" != "$OLDG2" ]; } || { ok=0; why="$why no-fresh-uvicorn/go2rtc(new=$NEWUVI/$NEWG2)"; }
  alive "$APID" || { ok=0; why="$why app-died"; }
  echo "  new: uvicorn=$NEWUVI go2rtc=$NEWG2"
  [ $ok = 1 ] && echo "PASS  4 SIGKILL uvicorn: restarted, old pids gone" || { echo "FAIL  4:$why"; FAILS=$((FAILS+1)); }
  grep -h 'guardian:' "$LOGS/backend.log" | head -1 | grep -q backend-exit || { echo "FAIL  4 first guardian reason was not backend-exit"; FAILS=$((FAILS+1)); }
  ALL="$APID $(tree $APID | tr '\n' ' ')"
  osascript -e "tell application id \"$BID\" to quit" >/dev/null
  assert_gone "4b clean quit after restart leaves nothing" $ALL $OLD
else echo "FAIL  4: start"; FAILS=$((FAILS+1)); cleanup; fi

echo "=== failures: $FAILS"
[ $FAILS = 0 ]
