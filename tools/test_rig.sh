#!/bin/zsh
# Isolated test rig: a fake UNENCRYPTED camera (go2rtc test pattern) + a second Sentinel Eye instance
# with its own settings/ports, so UI tests can edit settings without touching the real recorder.
#   tools/test_rig.sh start   -> app on http://127.0.0.1:8081 (4 fake channels)
#   tools/test_rig.sh stop
# Everything is parametrised through tools/rig_env.sh (RIG_DIR, RIG_APP_PORT, RIG_CAM_API_PORT, RIG_CAM_RTSP_PORT,
# RIG_CAM_WEBRTC_PORT, RIG_GO2RTC_API_PORT/RTSP_PORT/WEBRTC_PORT); the defaults are the original fixed values.
# RIG_DRY_RUN=1 prints the resolved dir and ports and does nothing else.
cd "$(dirname "$0")/.."
export PATH="/opt/homebrew/bin:$PATH"
source tools/rig_env.sh || exit 1
RIG=${RIG_DIR%/}
[ -n "$RIG" ] || { echo "test_rig: refusing RIG_DIR=/" >&2; exit 1; }
# RIG_DIR safety: absolute, not $HOME, and an existing directory must carry the .sentinel-rig marker (the legacy default
# /tmp/sentinel-rig predates it and gets one on start). Only a marked (or new) directory is ever deleted.
case "$RIG" in
  /*) ;;
  *) echo "test_rig: RIG_DIR must be an absolute path, got '$RIG'" >&2; exit 1;;
esac
if [ "$RIG" = "${HOME%/}" ]; then echo "test_rig: refusing RIG_DIR=\$HOME" >&2; exit 1; fi
if [ -e "$RIG" ] || [ -L "$RIG" ]; then
  if [ -L "$RIG" ] || [ ! -d "$RIG" ]; then echo "test_rig: RIG_DIR $RIG is not a plain directory" >&2; exit 1; fi
  if [ ! -f "$RIG/.sentinel-rig" ] && [ "$RIG" != /tmp/sentinel-rig ]; then
    echo "test_rig: $RIG exists but has no .sentinel-rig marker; refusing to touch it" >&2; exit 1
  fi
fi
if [ -n "$RIG_DRY_RUN" ]; then
  echo "rig dry run ($1): dir=$RIG app_port=$RIG_APP_PORT cam_api_port=$RIG_CAM_API_PORT cam_rtsp_port=$RIG_CAM_RTSP_PORT cam_webrtc_port=$RIG_CAM_WEBRTC_PORT go2rtc_api_port=$RIG_GO2RTC_API_PORT go2rtc_rtsp_port=$RIG_GO2RTC_RTSP_PORT go2rtc_webrtc_port=$RIG_GO2RTC_WEBRTC_PORT"
  exit 0
fi
case "$1" in
start)
  "$0" stop >/dev/null 2>&1; rm -rf "$RIG"; mkdir -p $RIG/data; : > "$RIG/.sentinel-rig"
  cat > $RIG/fake.yaml <<YAML
api: {listen: "127.0.0.1:$RIG_CAM_API_PORT"}
rtsp: {listen: "127.0.0.1:$RIG_CAM_RTSP_PORT"}
webrtc: {listen: ":$RIG_CAM_WEBRTC_PORT"}
streams:
  cam_sub: "ffmpeg:virtual?video=testsrc&size=960x480&fps=12#video=h264"
  cam_main: "ffmpeg:virtual?video=testsrc2&size=1920x1080&fps=15#video=h265"
YAML
  nohup ./bin/go2rtc -config $RIG/fake.yaml > $RIG/fake.log 2>&1 &
  echo "$! $(LC_ALL=C ps -p $! -o lstart= | sed 's/^ *//;s/ *$//')" > $RIG/fake.pid
  # settings for the scratch app: unencrypted, pointing at the fake camera (never at the real DVR)
  RIG_SETTINGS_OUT=$RIG/data/settings.json .venv/bin/python - <<'PY'
import json, os
chans=[dict(id=f"t{i}",channel=i,name=f"Fake {c}",enabled=True,sub_fps="auto",main_fps="auto",sub_path="/cam_sub",main_path="/cam_main") for i,c in enumerate("ABCD",1)]
json.dump(dict(connection=dict(host="127.0.0.1",rtsp_port=int(os.environ["RIG_CAM_RTSP_PORT"]),http_port=80,username="u",password="p",encrypted=False,key=""),
  channels=chans,display=dict(layout="3x3",quality="auto",main_codec="h264",fit="contain",rotate_seconds=0,theme="auto",order=[c["id"] for c in chans])),open(os.environ["RIG_SETTINGS_OUT"],"w"))
PY
  SENTINEL_DATA=$RIG/data SENTINEL_API_PORT=$RIG_GO2RTC_API_PORT SENTINEL_RTSP_PORT=$RIG_GO2RTC_RTSP_PORT SENTINEL_WEBRTC_PORT=$RIG_GO2RTC_WEBRTC_PORT \
    nohup .venv/bin/uvicorn --app-dir app server:app --host 127.0.0.1 --port $RIG_APP_PORT > $RIG/app.log 2>&1 &
  echo "$! $(LC_ALL=C ps -p $! -o lstart= | sed 's/^ *//;s/ *$//')" > $RIG/app.pid
  # Up when it answers, not after a guess: right after a stop the old ports can still be closing.
  for _ in {1..30}; do curl -fs -o /dev/null http://127.0.0.1:$RIG_APP_PORT/ && { echo "rig up: http://127.0.0.1:$RIG_APP_PORT"; exit 0; }; sleep 1; done
  echo "rig failed to start — $RIG/app.log:" >&2; tail -20 $RIG/app.log >&2; exit 1;;
serve)
  # Foreground owner for supervised tool sessions: detached children can be reaped when start exits.
  if [ ! -f "$RIG/data/settings.json" ]; then echo "Run tools/test_rig.sh start to prepare scratch data"; exit 1; fi
  ./bin/go2rtc -config "$RIG/fake.yaml" > "$RIG/fake.log" 2>&1 &
  task_camera_pid=$!
  trap 'kill "$task_camera_pid" 2>/dev/null' EXIT
  SENTINEL_DATA=$RIG/data SENTINEL_API_PORT=$RIG_GO2RTC_API_PORT SENTINEL_RTSP_PORT=$RIG_GO2RTC_RTSP_PORT SENTINEL_WEBRTC_PORT=$RIG_GO2RTC_WEBRTC_PORT \
    .venv/bin/uvicorn --app-dir app server:app --host 127.0.0.1 --port $RIG_APP_PORT;;
stop)
  # Kills ONLY the pids this rig recorded in $RIG/*.pid (plus their descendants, e.g. the app's own go2rtc and relays),
  # and only while the pid still looks like ours. No name patterns, no kill-by-port: another rig or the real install
  # on similar command lines is never touched.
  [ -d "$RIG" ] || exit 0
  if [ -z "$(find "$RIG" -maxdepth 1 -name '*.pid' 2>/dev/null)" ]; then
    echo "rig: no pid files in $RIG; nothing to stop (a rig started before this version may still be running)"; exit 0
  fi
  descendants() { ps -A -o pid=,ppid= | awk -v root="$1" '{p[$1]=$2} END{for(i in p){x=i;while(x in p){if(p[x]==root){print i;break};x=p[x]}}}'; }
  victims=()
  for spec in fake.pid:fake app.pid:app; do
    f=$RIG/${spec%%:*}; kind=${spec#*:}
    [ -f "$f" ] || continue
    # `<pid> <start>`: the start time is what ps printed at launch. A bare pid, or a start time that no longer matches
    # (the pid was reused), is never trusted.
    line=$(head -n 1 "$f"); pid=${line%% *}; rec=${line#* }
    case "$pid" in ""|*[!0-9]*) continue;; esac
    [ "$rec" != "$line" ] && [ -n "$rec" ] || continue
    now=$(LC_ALL=C ps -p "$pid" -o lstart= 2>/dev/null | sed 's/^ *//;s/ *$//')
    [ -n "$now" ] && [ "$now" = "$rec" ] || continue
    # Whole argv tokens only (no substring matches): app = uvicorn, server:app, `--port <port>`; camera = `-config <dir>/fake.yaml`.
    ps -ww -p "$pid" -o command= 2>/dev/null | awk -v kind="$kind" -v port="$RIG_APP_PORT" -v cfg="$RIG/fake.yaml" '
      { n = split($0, t, " ")
        for (i = 1; i <= n; i++) {
          b = t[i]; sub(/.*\//, "", b)
          if (b == "uvicorn") u = 1
          if (t[i] == "server:app") sa = 1
          if (t[i] == "--port" && t[i+1] == port) pt = 1
          if (t[i] == "-config" && t[i+1] == cfg) cf = 1
        }
        if (kind == "app") exit !(u && sa && pt); else exit !cf }' || continue
    victims+=($pid $(descendants $pid))
  done
  for pid in $victims; do kill $pid 2>/dev/null; done
  for _ in {1..20}; do
    left=0; for pid in $victims; do kill -0 $pid 2>/dev/null && left=1; done
    [ $left = 0 ] && break; sleep 0.25
  done
  for pid in $victims; do kill -0 $pid 2>/dev/null && kill -9 $pid 2>/dev/null; done
  rm -f "$RIG/fake.pid" "$RIG/app.pid"; true;;
*) echo "usage: $0 start|serve|stop";;
esac
