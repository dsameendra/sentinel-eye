#!/usr/bin/env bash
# Lifecycle integration test for Sentinel Eye macOS (U-24, AC-103, AC-104, AC-131).
# Productised from mac/spikes/lifecycle/test_lifecycle.sh.
#
# Never touches data/ (SENTINEL_DATA is a scratch dir) and never contacts a recorder.
# Usage: bash mac/build/test_lifecycle.sh
#
# Environment overrides:
#   LIFECYCLE_SCRATCH   scratch directory (default: /tmp/sentinel-eye-lifecycle-$$)
#   LIFECYCLE_APP       path to built SentinelEye.app bundle
#   LIFECYCLE_BID       bundle identifier (default: com.sentineleye.app)
set -u

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
MAIN="$(cd "$(git -C "$REPO" rev-parse --git-common-dir)/.." && pwd)"
SCR="${LIFECYCLE_SCRATCH:-/tmp/sentinel-eye-lifecycle-$$}"
APP="${LIFECYCLE_APP:-$SCR/derived/Build/Products/Debug/SentinelEye.app}"
BID="${LIFECYCLE_BID:-com.sentineleye.app}"
APP_NAME="$(basename "$APP" .app)"
PORT="${LIFECYCLE_PORT:-18092}"
GAPI="${LIFECYCLE_GAPI:-19084}"
GRTSP="${LIFECYCLE_GRTSP:-18654}"
GRTC="${LIFECYCLE_GRTC:-18655}"
DATA="$SCR/data"
CFG="$SCR/config.json"
LOGS="$SCR/logs"
STAGE="$SCR/stage"
FAILS=0

mkdir -p "$SCR" "$STAGE/bin"
if [[ ! -d "$STAGE/.venv" && -d "$MAIN/.venv" ]]; then
  cp -cR "$MAIN/.venv" "$STAGE/.venv" 2>/dev/null || cp -R "$MAIN/.venv" "$STAGE/.venv"
fi
if [[ ! -x "$STAGE/bin/go2rtc" && -x "$MAIN/bin/go2rtc" ]]; then
  cp "$MAIN/bin/go2rtc" "$STAGE/bin/go2rtc"
fi
# The backend refuses to start without both media tools. Nothing is decoded here (no recorder), so stand-ins do.
for tool in ffmpeg ffprobe; do
  [[ -x "$STAGE/bin/$tool" ]] || ln -sf /usr/bin/false "$STAGE/bin/$tool"
done
cp "$REPO/mac/SentinelEye/Resources/guardian.py" \
   "$REPO/mac/SentinelEye/Resources/launch.py" \
   "$REPO/mac/SentinelEye/Resources/serve.py" \
   "$STAGE/"
rsync -a --delete "$REPO/app/" "$STAGE/app/"
rsync -a --delete "$REPO/web/" "$STAGE/web/"

PY="$STAGE/.venv/bin/python3"
if [[ ! -x "$PY" ]]; then
  echo "test_lifecycle: staged python missing at $PY" >&2
  exit 2
fi
if [[ ! -d "$APP" ]]; then
  echo "test_lifecycle: app bundle missing at $APP (set LIFECYCLE_APP)" >&2
  exit 2
fi

cleanup() {
  local p
  for p in ${APID:-} ${DESC:-}; do
    if [ -n "$p" ] && kill -0 "$p" 2>/dev/null; then
      kill -KILL "$p" 2>/dev/null || true
    fi
  done
  pkill -KILL -f "$APP/Contents/MacOS/$APP_NAME" 2>/dev/null || true
}
trap cleanup EXIT

alive() { kill -0 "$1" 2>/dev/null; }
port_busy() { lsof -nP -iTCP:"$1" -sTCP:LISTEN >/dev/null 2>&1; }
app_pid() { pgrep -f "$APP/Contents/MacOS/$APP_NAME" | head -1; }
kids() { pgrep -P "$1" 2>/dev/null || true; }
tree() {
  local p
  for p in $(kids "$1"); do
    echo "$p"
    tree "$p"
  done
}
cmd_of() { ps -o command= -p "$1" 2>/dev/null; }

write_cfg() {
  rm -rf "$DATA" "$LOGS"
  mkdir -p "$DATA" "$LOGS"
  chmod 700 "$DATA"
  cat > "$CFG" <<JSON
{"repoRoot":"$STAGE","python":"$PY","dataDir":"$DATA","port":$PORT,"logDir":"$LOGS",
 "guardian":"$STAGE/guardian.py","graceSeconds":8,
 "extraEnv":{"SENTINEL_WEBRTC_PORT":"$GRTC"}}
JSON
}

healthy() {
  # Not just HTTP 200: the backend answers before go2rtc is up, and the scenarios look for go2rtc's process.
  curl -s -m 2 "http://127.0.0.1:$PORT/api/status" | grep -q '"go2rtc": *true'
}

wait_healthy() {
  local i
  for i in $(seq 1 "${1:-60}"); do
    healthy && return 0
    sleep 1
  done
  return 1
}

wait_group_gone() {
  local max_s="${1:-10}"
  shift
  local deadline=$((SECONDS + max_s))
  while [ "$SECONDS" -lt "$deadline" ]; do
    local any=0 p
    for p in "$@"; do
      if alive "$p"; then
        any=1
        break
      fi
    done
    if [ "$any" -eq 0 ]; then
      return 0
    fi
    sleep 0.25
  done
  return 1
}

start_app() {
  write_cfg
  open -n -g "$APP" --args --config "$CFG"
  local i
  for i in $(seq 1 30); do
    APID="$(app_pid)"
    [ -n "$APID" ] && break
    sleep 0.5
  done
  [ -n "${APID:-}" ] || { echo "  app did not launch"; return 1; }
  wait_healthy 60 || { echo "  backend never healthy"; return 1; }
  sleep 1
  DESC="$(tree "$APID" | tr '\n' ' ')"
  GUARD=""
  BACKEND=""
  G2=""
  local p c
  for p in $DESC; do
    c="$(cmd_of "$p")"
    case "$c" in
      *guardian.py*) GUARD="$p" ;;
      *serve.py*|*"-m uvicorn"*) BACKEND="$p" ;;
      *go2rtc*) G2="$p" ;;
    esac
  done
  echo "  tree: app=$APID guardian=$GUARD backend=$BACKEND go2rtc=$G2 all=[$DESC]"
  [ -n "$GUARD" ] && [ -n "$BACKEND" ] && [ -n "$G2" ]
}

assert_gone() {
  local label="$1"
  shift
  local bad="" p pt
  wait_group_gone 10 "$@" || true
  echo "  guardian log: $(grep -h 'guardian:' "$LOGS/backend.log" 2>/dev/null | tr '\n' '|')"
  for p in "$@"; do
    alive "$p" && bad="$bad $p($(cmd_of "$p" | cut -c1-60))"
  done
  for pt in "$PORT" "$GAPI"; do
    port_busy "$pt" && bad="$bad port$pt"
  done
  [ -z "$(app_pid)" ] || bad="$bad app$(app_pid)"
  if [ -z "$bad" ]; then
    echo "PASS  $label"
  else
    echo "FAIL  $label: survivors:$bad"
    FAILS=$((FAILS + 1))
    cleanup
  fi
}

wait_app_exit() {
  local i
  for i in $(seq 1 $(( $1 * 2 ))); do
    [ -z "$(app_pid)" ] && return
    sleep 0.5
  done
}

mech() {
  local pattern="$1"
  local mode="${2:-}"
  local extra="${3:-}"
  local why bad=""
  why="$(grep -h 'guardian:' "$LOGS/backend.log" 2>/dev/null | head -1)"
  echo "$why" | grep -Eq "$pattern" || bad="guardian reason '$why' !~ /$pattern/"
  if [ "$mode" = graceful ]; then
    grep -q 'applicationShouldTerminate' "$LOGS/supervisor.log" || bad="$bad; no applicationShouldTerminate in supervisor.log"
  fi
  if [ -n "$extra" ]; then
    grep -q "$extra" "$LOGS/supervisor.log" || bad="$bad; supervisor.log lacks '$extra'"
  fi
  if [ -z "$bad" ]; then
    echo "PASS  mechanism ok ($pattern)"
  else
    echo "FAIL  mechanism: $bad"
    FAILS=$((FAILS + 1))
  fi
}

scenario() {
  echo "--- $1"
  if ! start_app; then
    echo "FAIL  $1: start"
    FAILS=$((FAILS + 1))
    cleanup
    return
  fi
  local all="$APID $DESC"
  eval "$2"
  [ "${4:-}" = graceful ] && wait_app_exit 30
  assert_gone "$1" $all
  mech "$3" "${4:-}" "${5:-}"
  sleep 1
}

scenario "1 Cmd-Q (osascript quit)" 'osascript -e "tell application id \"$BID\" to quit" >/dev/null' "signal" graceful
scenario "2 SIGTERM app" 'kill -TERM $APID' "signal" graceful "SIGTERM"
scenario "3 SIGKILL app" 'kill -KILL $APID' "pipe-eof|app-exit"

echo "--- 4 SIGKILL backend (expect restart, no orphan go2rtc)"
if start_app; then
  OLD="$APID $DESC"
  OLDBACKEND="$BACKEND"
  OLDG2="$G2"
  OLDGUARD="$GUARD"
  kill -KILL "$OLDBACKEND"
  sleep 2
  ok=1
  why=""
  for p in $OLDBACKEND $OLDG2 $OLDGUARD; do
    alive "$p" && { ok=0; why="$why old-survivor:$p"; }
  done
  wait_healthy 60 || { ok=0; why="$why never-healthy-again"; }
  NEWBACKEND=""
  NEWG2=""
  for p in $(tree "$APID"); do
    c="$(cmd_of "$p")"
    case "$c" in
      *guardian.py*) ;;
      *serve.py*|*"-m uvicorn"*) NEWBACKEND="$p" ;;
      *go2rtc*) NEWG2="$p" ;;
    esac
  done
  { [ -n "$NEWBACKEND" ] && [ "$NEWBACKEND" != "$OLDBACKEND" ] && [ -n "$NEWG2" ] && [ "$NEWG2" != "$OLDG2" ]; } \
    || { ok=0; why="$why no-fresh-backend/go2rtc(new=$NEWBACKEND/$NEWG2)"; }
  alive "$APID" || { ok=0; why="$why app-died"; }
  echo "  new: backend=$NEWBACKEND go2rtc=$NEWG2"
  if [ "$ok" -eq 1 ]; then
    echo "PASS  4 SIGKILL backend: restarted, old pids gone"
  else
    echo "FAIL  4:$why"
    FAILS=$((FAILS + 1))
  fi
  grep -h 'guardian:' "$LOGS/backend.log" | head -1 | grep -q backend-exit \
    || { echo "FAIL  4 first guardian reason was not backend-exit"; FAILS=$((FAILS + 1)); }
  ALL="$APID $(tree "$APID" | tr '\n' ' ')"
  osascript -e "tell application id \"$BID\" to quit" >/dev/null
  assert_gone "4b clean quit after restart leaves nothing" $ALL $OLD
else
  echo "FAIL  4: start"
  FAILS=$((FAILS + 1))
  cleanup
fi

echo "--- 5 SIGKILL guardian (AC-131: supervisor ends whole process group within 10 s)"
if start_app; then
  OLD_GROUP="$BACKEND $G2"
  OLD_GUARD="$GUARD"
  kill -KILL "$OLD_GUARD"
  if wait_group_gone 10 $OLD_GUARD $OLD_GROUP; then
    echo "PASS  5 SIGKILL guardian: process group ended within 10 s"
  else
    echo "FAIL  5 SIGKILL guardian: surviving processes after 10 s: $OLD_GROUP"
    FAILS=$((FAILS + 1))
  fi
  if grep -q 'guardian-exit' "$LOGS/supervisor.log" 2>/dev/null; then
    echo "PASS  5 supervisor.log records guardian-exit"
  else
    echo "FAIL  5 supervisor.log lacks guardian-exit"
    FAILS=$((FAILS + 1))
  fi
  osascript -e "tell application id \"$BID\" to quit" >/dev/null 2>&1 || true
  wait_app_exit 15
else
  echo "FAIL  5: start"
  FAILS=$((FAILS + 1))
  cleanup
fi

for how in SIGTERM "Apple event"; do
echo "--- 6 quit twice while the engine is still stopping ($how)"
if start_app; then
  ALL="$APID $DESC"
  # A frozen backend can't react to SIGTERM, so the stop takes until the supervisor's SIGKILL two seconds later.
  kill -STOP "$BACKEND"
  kill -TERM "$APID"
  sleep 0.5
  if [ "$how" = SIGTERM ]; then
    kill -TERM "$APID"
  else
    osascript -e "ignoring application responses" -e "tell application id \"$BID\" to quit" -e "end ignoring" >/dev/null 2>&1
  fi
  sleep 0.5
  if alive "$APID" && alive "$BACKEND"; then
    echo "PASS  6 the second quit ($how) waits for the first"
  else
    echo "FAIL  6 ($how): the app left before its engine had stopped"
    FAILS=$((FAILS + 1))
  fi
  wait_app_exit 30
  assert_gone "6 nothing is left after both quits ($how)" $ALL
else
  echo "FAIL  6: start"
  FAILS=$((FAILS + 1))
  cleanup
fi
done

echo "=== failures: $FAILS"
[ "$FAILS" -eq 0 ]
