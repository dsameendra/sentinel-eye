"""Checks for U-85, the chained `_main_h264` source for every install (docs/mac/SPEC.md SEC-d; M-009; PLAN U-85).

With no SENTINEL_APP_SECRET (run.sh, Docker) the transcode source of an unencrypted recorder must read go2rtc's own
`<channel_id>_main` stream (`ffmpeg:<channel_id>_main#video=h264<hardware>`), not the recorder. go2rtc starts ffmpeg
with that string on its command line, so the recorder password must not be in it, and the recorder serves one main
session instead of two. `_sub` and `_main` keep their RTSP URLs (go2rtc reads those itself). Encrypted recorders and
the secret-set (internal name) form are unchanged; they are controls here.

   .venv/bin/python3 tools/test_go2rtc_chain_all.py

The process-level checks (real go2rtc, `ps` scan, session count) are in tools/mac_it_go2rtc_chain_all.py.
Each case runs in a fresh child interpreter (--child) so the environment is read at import. Scratch data dir only;
nothing touches data/ or a recorder.
"""
import json
import os
import shutil
import subprocess
import sys
import tempfile
import urllib.parse
from pathlib import Path

import yaml

PASS = []


def check(name, ok, extra=""):
    PASS.append(bool(ok))
    extra = " ".join(str(extra).split())[:260]
    print(("PASS " if ok else "FAIL ") + name + (f"  [{extra}]" if extra and not ok else ""))


HERE = Path(__file__).resolve()
ROOT = HERE.parent.parent
APP = ROOT / "app"

SECRET = "u85-test-secret-" + "Q7w8E9r0" * 4   # matches [A-Za-z0-9_-]{32,}; test value only
DVR_HOST = "192.0.2.10"   # TEST-NET-1: nothing is contacted
DVR_USER = "dvruser"
DVR_PASS = "rigpass-7f3a"
SPECIAL_PASS = "rigpass-7f3a:@/?#"
MAIN_URL = f"rtsp://{DVR_USER}:{DVR_PASS}@{DVR_HOST}:554/Streaming/Channels/101"
SUB_URL = f"rtsp://{DVR_USER}:{DVR_PASS}@{DVR_HOST}:554/Streaming/Channels/102"

GOLDEN = f'''api:
  listen: "127.0.0.1:1984"
rtsp:
  listen: "127.0.0.1:8554"
webrtc:
  listen: ":8555"
  ice_servers: []
log:
  level: info

streams:
  c1_sub: "{SUB_URL}"
  c1_main: "{MAIN_URL}"
  c1_main_h264: "ffmpeg:c1_main#video=h264"
preload:
  c1_sub: video
'''


def child(mode):
    sys.path.insert(0, str(APP))
    import hwaccel
    hwaccel._current = ("cpu", None)   # never detect(): that would spawn ffmpeg
    import appsecret
    import go2rtc
    from settings import CHANNEL_ZERO_ID, Channel, Connection, Settings

    def make(password=DVR_PASS, encrypted=False, channels=None, channel_zero=False):
        return Settings(
            connection=Connection(host=DVR_HOST, username=DVR_USER, password=password, encrypted=encrypted,
                                  key="k" if encrypted else "", channel_zero=channel_zero),
            channels=channels or [Channel(id="c1", channel=1)],
        )

    def h264(s, i=0):
        return go2rtc.source_for(s, s.channels[i], "main", transcode=True)

    out = {"secret_enabled": appsecret.enabled(), "zero_id": CHANNEL_ZERO_ID}
    if mode == "unset":
        one = make()
        out["golden"] = go2rtc.render_config(one)
        out["sub"] = go2rtc.source_for(one, one.channels[0], "sub")
        out["main"] = go2rtc.source_for(one, one.channels[0], "main")
        out["h264"] = h264(one)

        two = make(channels=[Channel(id="c1", channel=1), Channel(id="c2", channel=2)], channel_zero=True)
        out["two"] = yaml.safe_load(go2rtc.render_config(two)).get("streams") or {}
        out["two_h264"] = [h264(two, 0), h264(two, 1)]

        custom = make(channels=[Channel(id="c1", channel=1, main_path="/Custom/Main/Path")])
        out["custom"] = yaml.safe_load(go2rtc.render_config(custom)).get("streams") or {}
        out["custom_h264"] = h264(custom)

        special = make(password=SPECIAL_PASS)
        out["special_h264"] = h264(special)

        enc = make(encrypted=True)
        out["enc_h264"] = h264(enc)

        hwaccel._current = ("videotoolbox", None)
        out["hw_suffix"] = hwaccel.go2rtc_hardware("videotoolbox")
        out["hw_h264"] = h264(one)
        out["hw_render"] = (yaml.safe_load(go2rtc.render_config(one)).get("streams") or {}).get("c1_main_h264")
    elif mode == "ports":
        one = make()
        out["config"] = go2rtc.render_config(one)
    elif mode == "secret":
        one = make()
        out["h264"] = h264(one)
        out["internal_main"] = appsecret.internal_stream_name("c1_main")
    print("RESULT:" + json.dumps(out))


def run_child(mode, secret, scratch, env_extra=None):
    env = {k: v for k, v in os.environ.items() if not k.startswith("SENTINEL_")}
    env.update(SENTINEL_DATA=str(scratch / "data"), PYTHONDONTWRITEBYTECODE="1")
    if secret:
        env["SENTINEL_APP_SECRET"] = SECRET
    env.update(env_extra or {})
    r = subprocess.run([sys.executable, str(HERE), "--child", mode], capture_output=True, text=True, env=env,
                       timeout=120, cwd=str(ROOT))
    line = [l for l in r.stdout.splitlines() if l.startswith("RESULT:")]
    res = json.loads(line[0][7:]) if r.returncode == 0 and line else None
    return res, r.stdout + r.stderr


def leaks(value, password=DVR_PASS):
    """Which recorder details appear in a source string that go2rtc will put on a command line."""
    tokens = {"password": password, "quoted password": urllib.parse.quote(password, safe=""), "user": DVR_USER,
              "host": DVR_HOST, "userinfo @": "@"}
    return [name for name, t in tokens.items() if t in str(value)]


def run(scratch):
    un, out = run_child("unset", False, scratch)
    check("unset: child ran", un is not None and un["secret_enabled"] is False, out[-300:])
    if un:
        check("unset: source_for main transcode is ffmpeg:c1_main#video=h264",
              un["h264"] == "ffmpeg:c1_main#video=h264", un["h264"])
        check("unset: transcode source carries no recorder password, user or host", not leaks(un["h264"]),
              leaks(un["h264"]))
        check("unset: render_config is the chained golden", un["golden"] == GOLDEN, un["golden"])
        check("control: sub and main keep their recorder RTSP URLs", un["sub"] == SUB_URL and un["main"] == MAIN_URL,
              (un["sub"], un["main"]))
        streams = yaml.safe_load(un["golden"]).get("streams") or {}
        with_pw = sorted(k for k, v in streams.items() if DVR_PASS in v)
        check("unset: the password is only in the streams go2rtc reads itself (_sub, _main)",
              with_pw == ["c1_main", "c1_sub"], with_pw)
        main_refs = [k for k, v in streams.items() if "/Streaming/Channels/101" in v]
        check("unset: the recorder main stream is opened by one source only (one session fewer)",
              main_refs == ["c1_main"], main_refs)

        two, zero = un["two"], un["zero_id"]
        for cid in ("c1", "c2", zero):
            val = two.get(f"{cid}_main_h264")
            check(f"unset: {cid}_main_h264 chains from its own {cid}_main", val == f"ffmpeg:{cid}_main#video=h264", val)
            check(f"unset: the stream {cid}_main_h264 reads is defined and is the recorder source",
                  str(two.get(f"{cid}_main", "")).startswith("rtsp://"), sorted(two))
        check("unset: source_for matches render_config for both channels",
              un["two_h264"] == [two.get("c1_main_h264"), two.get("c2_main_h264")], (un["two_h264"], two))

        custom = un["custom"]
        check("unset: a custom main_path stays in c1_main and is not repeated in the transcode source",
              "/Custom/Main/Path" in custom.get("c1_main", "") and un["custom_h264"] == "ffmpeg:c1_main#video=h264"
              and custom.get("c1_main_h264") == "ffmpeg:c1_main#video=h264", (un["custom_h264"], custom))
        check("unset: a password with URL-special characters is not in the transcode source, raw or encoded",
              un["special_h264"] == "ffmpeg:c1_main#video=h264" and not leaks(un["special_h264"], SPECIAL_PASS),
              un["special_h264"])
        check("control: hardware acceleration has a go2rtc suffix to preserve", bool(un["hw_suffix"]), un["hw_suffix"])
        want_hw = f"ffmpeg:c1_main#video=h264{un['hw_suffix']}"
        check("unset: hardware suffix is kept on the chained source", un["hw_h264"] == want_hw
              and un["hw_render"] == want_hw, (un["hw_h264"], un["hw_render"]))
        check("control: encrypted recorder keeps exec: ... --transcode",
              un["enc_h264"].startswith("exec:") and un["enc_h264"].endswith("--out {output} --transcode"),
              un["enc_h264"])

    ports, out = run_child("ports", False, scratch,
                           {"SENTINEL_RTSP_PORT": "19612", "SENTINEL_WEBRTC_BIND": "127.0.0.1"})
    check("ports: child ran", ports is not None, out[-300:])
    if ports:
        doc = yaml.safe_load(ports["config"])
        val = (doc.get("streams") or {}).get("c1_main_h264")
        check("control: non-default RTSP port is where go2rtc listens",
              doc.get("rtsp", {}).get("listen") == "127.0.0.1:19612", doc.get("rtsp"))
        check("unset: chained source is by stream name whatever the RTSP port and WebRTC bind",
              val == "ffmpeg:c1_main#video=h264", val)

    st, out = run_child("secret", True, scratch)
    check("secret set: child ran", st is not None and st["secret_enabled"] is True, out[-300:])
    if st:
        check("control: secret set still chains from the internal name, not the public one",
              st["h264"] == f"ffmpeg:{st['internal_main']}#video=h264" and "c1_main" not in st["h264"], st["h264"])


def main():
    scratch = Path(tempfile.mkdtemp(prefix="go2rtc-chain-all-",
                                    dir="/private/tmp" if Path("/private/tmp").is_dir() else None))
    (scratch / "data").mkdir()
    try:
        run(scratch)
    finally:
        shutil.rmtree(scratch, ignore_errors=True)
    print(f"{sum(PASS)}/{len(PASS)} passed")
    sys.exit(0 if PASS and all(PASS) else 1)


if __name__ == "__main__":
    if len(sys.argv) > 2 and sys.argv[1] == "--child":
        child(sys.argv[2])
    else:
        main()
