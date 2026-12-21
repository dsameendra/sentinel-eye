"""Checks for the WebRTC bind hook (docs/mac/SPEC.md H-6, AC-006) without a recorder or a real go2rtc.

SENTINEL_WEBRTC_BIND is an IPv4 literal. `go2rtc.render_config` then writes `webrtc:\\n  listen: "<ip>:<port>"` where it
used to write `listen: ":<port>"`. Unset (or the empty string) the whole config is byte-identical to today's. 0.0.0.0
and a LAN address are accepted. Anything that is not an IPv4 literal (localhost, ::1, 1.2.3.4.5, "a b", ...) makes
`import go2rtc` exit with a message that names SENTINEL_WEBRTC_BIND and does not echo the value. Only the one `listen`
line changes; api/rtsp lines and everything after stay as they were.

   .venv/bin/python3 tools/test_webrtc_bind.py

Each case runs in a child interpreter (this file with --child) so the environment is read at a fresh import.
Scratch data dir only; nothing touches data/.
"""
import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

PASS = []


def check(name, ok, extra=""):
    PASS.append(bool(ok))
    extra = " ".join(str(extra).split())[:160]
    print(("PASS " if ok else "FAIL ") + name + (f"  [{extra}]" if extra and not ok else ""))


HERE = Path(__file__).resolve()
ROOT = HERE.parent.parent
APP = ROOT / "app"


# Golden taken from the code before the hook (a string literal on purpose). `{L}` is the webrtc listen value.
def golden(listen, port_api=1984, port_rtsp=8554):
    return f'''api:
  listen: "127.0.0.1:{port_api}"
rtsp:
  listen: "127.0.0.1:{port_rtsp}"
webrtc:
  listen: "{listen}"
  ice_servers: []
log:
  level: info

streams:
  c1_sub: "rtsp://u:p@192.0.2.10:554/Streaming/Channels/102"
  c1_main: "rtsp://u:p@192.0.2.10:554/Streaming/Channels/101"
  c1_main_h264: "ffmpeg:rtsp://u:p@192.0.2.10:554/Streaming/Channels/101#video=h264"
preload:
  c1_sub: video
'''


def child():
    sys.path.insert(0, str(APP))
    import hwaccel
    hwaccel._current = ("cpu", None)   # never detect(): that would spawn ffmpeg
    import go2rtc
    from settings import Channel, Connection, Settings
    s = Settings(connection=Connection(host="192.0.2.10", username="u", password="p"),
                 channels=[Channel(id="c1", channel=1)])
    print("RESULT:" + json.dumps({"config": go2rtc.render_config(s), "base": go2rtc.BASE_CONFIG}))


def run_child(env_extra, scratch):
    env = {k: v for k, v in os.environ.items() if not k.startswith("SENTINEL_")}
    env.update(SENTINEL_DATA=str(scratch / "data"), PYTHONDONTWRITEBYTECODE="1")
    env.update(env_extra)
    r = subprocess.run([sys.executable, str(HERE), "--child"], capture_output=True, text=True, env=env,
                       timeout=120, cwd=str(ROOT))
    line = [l for l in r.stdout.splitlines() if l.startswith("RESULT:")]
    res = json.loads(line[0][7:]) if r.returncode == 0 and line else None
    return res, r.returncode, r.stdout + r.stderr


def main():
    scratch = Path(tempfile.mkdtemp(prefix="webrtcbind-", dir="/private/tmp" if Path("/private/tmp").is_dir() else None))
    (scratch / "data").mkdir()

    # ---- unset and empty: byte-identical to today
    for label, env in (("unset", {}), ("empty string", {"SENTINEL_WEBRTC_BIND": ""})):
        res, rc, out = run_child(env, scratch)
        check(f"{label}: import ok", res is not None, out[-300:])
        if res:
            check(f"{label}: render_config is today's, listen \":8555\"", res["config"] == golden(":8555"))
            check(f"{label}: BASE_CONFIG webrtc block is exactly today's",
                  'webrtc:\n  listen: ":8555"\n  ice_servers: []\nlog:' in res["base"])

    # ---- accepted values
    for label, val, want in (("loopback", "127.0.0.1", "127.0.0.1:8555"), ("all interfaces", "0.0.0.0", "0.0.0.0:8555"),
                             ("LAN address", "192.168.1.50", "192.168.1.50:8555"),
                             ("another LAN address", "10.20.30.40", "10.20.30.40:8555")):
        res, rc, out = run_child({"SENTINEL_WEBRTC_BIND": val}, scratch)
        check(f"{label} ({val}): import ok", res is not None, out[-300:])
        if res:
            check(f"{label} ({val}): listen is \"{want}\", rest of the config unchanged", res["config"] == golden(want),
                  res["config"][:160])
            check(f"{label} ({val}): BASE_CONFIG carries the address", f'listen: "{want}"' in res["base"])

    # the port part still follows SENTINEL_WEBRTC_PORT (and the other ports are untouched)
    res, rc, out = run_child({"SENTINEL_WEBRTC_BIND": "127.0.0.1", "SENTINEL_WEBRTC_PORT": "18955",
                              "SENTINEL_API_PORT": "18954", "SENTINEL_RTSP_PORT": "18953"}, scratch)
    check("loopback with custom ports: 127.0.0.1:18955, api and rtsp lines keep their own ports",
          bool(res) and res["config"] == golden("127.0.0.1:18955", 18954, 18953), out[-200:])
    res, rc, out = run_child({"SENTINEL_WEBRTC_PORT": "18955"}, scratch)
    check("unset with custom port: \":18955\"", bool(res) and res["config"] == golden(":18955"), out[-200:])

    # ---- invalid values: exit at import, name the variable, never echo the value
    bad = {"hostname": "localhost", "IPv6 loopback": "::1", "five octets": "1.2.3.4.5", "contains a space": "a b",
           "octet out of range": "256.1.1.1", "short form": "127.1", "leading space": " 127.0.0.1",
           "trailing newline": "127.0.0.1\n", "with port": "127.0.0.1:8555", "CIDR": "10.0.0.0/8",
           "words": "zzqq-not-an-ip", "interface name": "en0"}
    for label, val in bad.items():
        res, rc, out = run_child({"SENTINEL_WEBRTC_BIND": val}, scratch)
        check(f"invalid ({label}): import exits non-zero", res is None and rc != 0, f"rc={rc}")
        check(f"invalid ({label}): message names SENTINEL_WEBRTC_BIND", "SENTINEL_WEBRTC_BIND" in out, out[-200:])
        stripped = val.strip()
        check(f"invalid ({label}): value is not echoed", stripped not in out.replace("SENTINEL_WEBRTC_BIND", ""),
              out[-200:])
        check(f"invalid ({label}): a clean exit message, not a traceback", "Traceback" not in out, out[-200:])

    ok = all(PASS)
    print(f"{sum(PASS)}/{len(PASS)} passed")
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    if "--child" in sys.argv:
        child()
    else:
        main()
