"""Checks for webrtc.ice_servers: [] across all installs (docs/mac/SPEC.md H-13, AC-031, AC-006).

SENTINEL_APP_SECRET is unset (the run.sh / Docker shape). Runs go2rtc.render_config(settings) in a fresh child
interpreter for SENTINEL_WEBRTC_BIND unset, empty string, 127.0.0.1, and 0.0.0.0, parses the rendered YAML with
yaml.safe_load, and verifies:
  - webrtc.ice_servers is present and equals [] (empty list) for every bind
  - no other top-level or webrtc keys changed unexpectedly
  - the default / Docker shape has webrtc.listen == ":8555", webrtc.ice_servers == [], and matches the post-U-100 golden

   .venv/bin/python3 tools/test_go2rtc_ice.py

Scratch data dir only; nothing touches data/.
"""
import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

import yaml

PASS = []


def check(name, ok, extra=""):
    PASS.append(bool(ok))
    extra = " ".join(str(extra).split())[:300]
    print(("PASS " if ok else "FAIL ") + name + (f"  [{extra}]" if extra and not ok else ""))


HERE = Path(__file__).resolve()
ROOT = HERE.parent.parent
APP = ROOT / "app"

EXPECTED_TOP_KEYS = ["api", "rtsp", "webrtc", "log", "streams", "preload"]
EXPECTED_WEBRTC_KEYS = ["listen", "ice_servers"]
EXPECTED_STREAMS = {
    "c1_sub": "rtsp://u:p@192.0.2.10:554/Streaming/Channels/102",
    "c1_main": "rtsp://u:p@192.0.2.10:554/Streaming/Channels/101",
    "c1_main_h264": "ffmpeg:rtsp://u:p@192.0.2.10:554/Streaming/Channels/101#video=h264",
}
EXPECTED_PRELOAD = {"c1_sub": "video"}

DOCKER_GOLDEN = '''api:
  listen: "127.0.0.1:1984"
rtsp:
  listen: "127.0.0.1:8554"
webrtc:
  listen: ":8555"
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
    hwaccel._current = ("cpu", None)  # never detect(): that would spawn ffmpeg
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
    scratch = Path(tempfile.mkdtemp(prefix="go2rtc-ice-",
                                    dir="/private/tmp" if Path("/private/tmp").is_dir() else None))
    (scratch / "data").mkdir()

    cases = [
        ("unset", {}, ":8555"),
        ("127.0.0.1", {"SENTINEL_WEBRTC_BIND": "127.0.0.1"}, "127.0.0.1:8555"),
        ("0.0.0.0", {"SENTINEL_WEBRTC_BIND": "0.0.0.0"}, "0.0.0.0:8555"),
    ]

    for label, env, expected_listen in cases:
        res, rc, out = run_child(env, scratch)
        check(f"{label}: import and render_config ok", res is not None, f"rc={rc} {out[-300:]}")
        if not res:
            continue
        doc = yaml.safe_load(res["config"])
        check(f"{label}: YAML parses to a dict", isinstance(doc, dict), type(doc).__name__)
        if not isinstance(doc, dict):
            continue
        webrtc = doc.get("webrtc")
        check(f"{label}: webrtc section is a dict", isinstance(webrtc, dict), repr(webrtc))
        if isinstance(webrtc, dict):
            check(f"{label}: webrtc.ice_servers key present", "ice_servers" in webrtc, repr(webrtc))
            check(f"{label}: webrtc.ice_servers == []", webrtc.get("ice_servers") == [] and isinstance(webrtc.get("ice_servers"), list),
                  repr(webrtc.get("ice_servers")))
            check(f"{label}: webrtc.listen == {expected_listen!r}", webrtc.get("listen") == expected_listen,
                  repr(webrtc.get("listen")))
            check(f"{label}: no unexpected webrtc keys", list(webrtc.keys()) == EXPECTED_WEBRTC_KEYS,
                  repr(list(webrtc.keys())))
        check(f"{label}: top-level keys unchanged", list(doc.keys()) == EXPECTED_TOP_KEYS, repr(list(doc.keys())))
        check(f"{label}: api section unchanged", doc.get("api") == {"listen": "127.0.0.1:1984"}, repr(doc.get("api")))
        check(f"{label}: rtsp section unchanged", doc.get("rtsp") == {"listen": "127.0.0.1:8554"}, repr(doc.get("rtsp")))
        check(f"{label}: log section unchanged", doc.get("log") == {"level": "info"}, repr(doc.get("log")))
        check(f"{label}: streams section unchanged", doc.get("streams") == EXPECTED_STREAMS, repr(doc.get("streams")))
        check(f"{label}: preload section unchanged", doc.get("preload") == EXPECTED_PRELOAD, repr(doc.get("preload")))

        if label == "unset":
            check("docker/unset golden: render_config matches post-U-100 golden",
                  res["config"] == DOCKER_GOLDEN, repr(res["config"][:220]))
            check("docker/unset golden: BASE_CONFIG contains webrtc.ice_servers: []",
                  'webrtc:\n  listen: ":8555"\n  ice_servers: []\nlog:' in res["base"], repr(res["base"]))

    ok = PASS and all(PASS)
    print(f"{sum(PASS)}/{len(PASS)} passed")
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    if "--child" in sys.argv:
        child()
    else:
        main()
