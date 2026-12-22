"""Checks for H-10, secret-gated chained `_main_h264` source in go2rtc (docs/mac/SPEC.md SEC-d, AC-016; plan U-17).

With SENTINEL_APP_SECRET unset, source_for and render_config stay byte-identical to the post-U-100 golden (direct
`ffmpeg:rtsp://user:pass@host:port/path#video=h264` transcode source).

With SENTINEL_APP_SECRET set, the `_main_h264` transcode source for an unencrypted recorder chains from the internal
main stream name (`appsecret.internal_stream_name("<channel_id>_main")`, NOT the public name) and carries none of:
  - the DVR password (raw or URL-encoded)
  - the DVR host or username
  - the derived go2rtc API password
  - the derived go2rtc RTSP password (defensive check; unused under SEC-b rev 2)
  - the app secret
The `_main` and `_sub` sources keep their RTSP URLs inside the 0600 config for go2rtc's in-process producer.

   .venv/bin/python3 tools/test_go2rtc_chain.py

Each case runs in a fresh child interpreter (--child) so SENTINEL_APP_SECRET is read once at import.
Scratch data dir only; nothing touches data/ or a recorder.
"""
import json
import os
import re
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

SECRET = "u17-test-secret-" + "K9m2N4p6" * 4   # matches [A-Za-z0-9_-]{32,}; test value only
DVR_HOST = "192.0.2.10"
DVR_USER = "u"
DVR_PASS = "rigpass-7f3a"
SPECIAL_PASS = "rigpass-7f3a:@/?"
INTERNAL_HEX_RE = re.compile(r"^[0-9a-f]{32}$")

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


def _allowed_chained_values(internal_main: str, rtsp_port: int | None, hw_suffix: str = "") -> set[str]:
    """Both documented representations of the chained `_main_h264` source:
    - SPEC.md SEC-d / AC-016: ffmpeg:<internal_main>#video=h264<hw>
    - Explicit loopback RTSP URL: ffmpeg:rtsp://127.0.0.1:<rtsp_port>/<internal_main>#video=h264<hw>
    """
    vals = {f"ffmpeg:{internal_main}#video=h264{hw_suffix}"}
    if rtsp_port is not None:
        vals.add(f"ffmpeg:rtsp://127.0.0.1:{rtsp_port}/{internal_main}#video=h264{hw_suffix}")
    return vals


def _check_chained_source(label: str, val: str, public_main: str, internal_main: str,
                          rtsp_port: int | None, forbidden: dict[str, str], hw_suffix: str = ""):
    check(f"{label}: is a string starting with ffmpeg:", isinstance(val, str) and val.startswith("ffmpeg:"), repr(val))
    if not isinstance(val, str):
        return
    check(f"{label}: contains #video=h264{hw_suffix}", f"#video=h264{hw_suffix}" in val, repr(val))
    check(f"{label}: references internal main name {internal_main[:8]}...", internal_main in val, repr(val))
    check(f"{label}: does NOT contain public main name {public_main!r}", public_main not in val, repr(val))
    check(f"{label}: contains NO '@' userinfo", "@" not in val, repr(val))
    leaked = [name for name, token in forbidden.items() if token and token in val]
    check(f"{label}: contains NO secrets/credentials/DVR host", not leaked, f"leaked={leaked} val={val!r}")
    if val.startswith("ffmpeg:rtsp://"):
        expected_url_prefix = f"ffmpeg:rtsp://127.0.0.1:{rtsp_port}/{internal_main}#video=h264{hw_suffix}"
        check(f"{label}: explicit RTSP URL uses 127.0.0.1:{rtsp_port} and internal name",
              val == expected_url_prefix, f"got={val!r} expected={expected_url_prefix!r}")
    else:
        allowed = _allowed_chained_values(internal_main, rtsp_port, hw_suffix)
        check(f"{label}: matches chained source format", val in allowed, f"got={val!r} allowed={sorted(allowed)!r}")


def child(mode):
    sys.path.insert(0, str(APP))
    import hwaccel
    hwaccel._current = ("cpu", None)   # never detect(): that would spawn ffmpeg
    import appsecret
    import go2rtc
    from settings import CHANNEL_ZERO_ID, Channel, Connection, Settings

    def make_settings(password=DVR_PASS, encrypted=False, channels=None, channel_zero=False):
        if channels is None:
            channels = [Channel(id="c1", channel=1)]
        return Settings(
            connection=Connection(host=DVR_HOST, username=DVR_USER, password=password,
                                  encrypted=encrypted, key="k" if encrypted else "",
                                  channel_zero=channel_zero),
            channels=channels,
        )

    out = {"secret_enabled": appsecret.enabled()}

    if mode == "unset_golden":
        s_doc = make_settings(password="p")
        out["docker_config"] = go2rtc.render_config(s_doc)
        s = make_settings(password=DVR_PASS)
        ch = s.channels[0]
        out["sub"] = go2rtc.source_for(s, ch, "sub")
        out["main"] = go2rtc.source_for(s, ch, "main")
        out["h264"] = go2rtc.source_for(s, ch, "main", transcode=True)
        s_enc = make_settings(password=DVR_PASS, encrypted=True)
        out["enc_h264"] = go2rtc.source_for(s_enc, s_enc.channels[0], "main", transcode=True)

    elif mode == "unset_loopback":
        s = make_settings(password=DVR_PASS)
        out["config"] = go2rtc.render_config(s)

    elif mode == "secret_set":
        creds = appsecret.go2rtc_credentials()
        go2rtc._active_rtsp_port = 28554
        s = make_settings(password=DVR_PASS, channels=[
            Channel(id="c1", channel=1),
            Channel(id="c2", channel=2),
        ])
        cfg_text = go2rtc.render_config(s)
        ch1, ch2 = s.channels[0], s.channels[1]
        out["config"] = cfg_text
        out["rtsp_port"] = go2rtc._active_rtsp_port
        out["forbidden_ports"] = sorted(go2rtc.FORBIDDEN_PORTS)
        out["src_c1_sub"] = go2rtc.source_for(s, ch1, "sub")
        out["src_c1_main"] = go2rtc.source_for(s, ch1, "main")
        out["src_c1_h264"] = go2rtc.source_for(s, ch1, "main", transcode=True)
        out["src_c2_h264"] = go2rtc.source_for(s, ch2, "main", transcode=True)
        out["internal"] = {
            "c1_sub": appsecret.internal_stream_name("c1_sub"),
            "c1_main": appsecret.internal_stream_name("c1_main"),
            "c1_main_h264": appsecret.internal_stream_name("c1_main_h264"),
            "c2_sub": appsecret.internal_stream_name("c2_sub"),
            "c2_main": appsecret.internal_stream_name("c2_main"),
            "c2_main_h264": appsecret.internal_stream_name("c2_main_h264"),
        }
        out["api_password"] = creds.api_password
        out["rtsp_password"] = creds.rtsp_password

        # Encrypted recorder must remain exec: ... --transcode
        s_enc = make_settings(password=DVR_PASS, encrypted=True)
        out["enc_h264"] = go2rtc.source_for(s_enc, s_enc.channels[0], "main", transcode=True)

        # Custom main_path must not leak into chained _main_h264
        s_custom = make_settings(password=DVR_PASS, channels=[
            Channel(id="c1", channel=1, main_path="/Custom/Main/Path"),
        ])
        out["custom_h264"] = go2rtc.source_for(s_custom, s_custom.channels[0], "main", transcode=True)

        # Password with URL-special characters must not leak raw or quoted
        s_special = make_settings(password=SPECIAL_PASS)
        out["special_h264"] = go2rtc.source_for(s_special, s_special.channels[0], "main", transcode=True)

        # Hardware acceleration suffix must be preserved after #video=h264
        hwaccel._current = ("videotoolbox", None)
        out["hw_suffix"] = hwaccel.go2rtc_hardware("videotoolbox")
        out["hw_h264"] = go2rtc.source_for(s, ch1, "main", transcode=True)

        # Channel zero
        hwaccel._current = ("cpu", None)
        s_zero = make_settings(password=DVR_PASS, channels=[Channel(id="c1", channel=1)], channel_zero=True)
        zero_doc = yaml.safe_load(go2rtc.render_config(s_zero))
        out["zero_streams"] = zero_doc.get("streams") or {}
        out["zero_id"] = CHANNEL_ZERO_ID
        out["internal"]["zero_main"] = appsecret.internal_stream_name(f"{CHANNEL_ZERO_ID}_main")
        out["internal"]["zero_main_h264"] = appsecret.internal_stream_name(f"{CHANNEL_ZERO_ID}_main_h264")

    print("RESULT:" + json.dumps(out))


def run_child(mode, secret, scratch, env_extra=None):
    env = {k: v for k, v in os.environ.items() if not k.startswith("SENTINEL_")}
    env.update(SENTINEL_DATA=str(scratch / "data"), PYTHONDONTWRITEBYTECODE="1")
    if secret:
        env["SENTINEL_APP_SECRET"] = SECRET
    if env_extra:
        env.update(env_extra)
    r = subprocess.run([sys.executable, str(HERE), "--child", mode], capture_output=True, text=True,
                       env=env, timeout=120, cwd=str(ROOT))
    line = [l for l in r.stdout.splitlines() if l.startswith("RESULT:")]
    res = json.loads(line[0][7:]) if r.returncode == 0 and line else None
    return res, r.returncode, r.stdout + r.stderr


def run(scratch):
    # ---- 1. Secret UNSET: byte-identical to post-U-100 output
    un, rc, out = run_child("unset_golden", False, scratch)
    check("unset: child ran", un is not None and un["secret_enabled"] is False, f"rc={rc} {out[-300:]}")
    if un:
        check("unset: render_config is byte-identical to post-U-100 DOCKER_GOLDEN",
              un["docker_config"] == DOCKER_GOLDEN, repr(un["docker_config"][:260]))
        check("unset: source_for sub unchanged",
              un["sub"] == f"rtsp://{DVR_USER}:{DVR_PASS}@{DVR_HOST}:554/Streaming/Channels/102", repr(un["sub"]))
        check("unset: source_for main unchanged",
              un["main"] == f"rtsp://{DVR_USER}:{DVR_PASS}@{DVR_HOST}:554/Streaming/Channels/101", repr(un["main"]))
        check("unset: source_for main_h264 is direct DVR ffmpeg URL (post-U-100)",
              un["h264"] == f"ffmpeg:rtsp://{DVR_USER}:{DVR_PASS}@{DVR_HOST}:554/Streaming/Channels/101#video=h264",
              repr(un["h264"]))
        check("unset: encrypted source_for keeps exec: ... --transcode",
              un["enc_h264"].startswith("exec:") and un["enc_h264"].endswith("--out {output} --transcode"),
              repr(un["enc_h264"]))

    ul, rc, out = run_child("unset_loopback", False, scratch, {"SENTINEL_WEBRTC_BIND": "127.0.0.1"})
    check("unset loopback: child ran", ul is not None, f"rc={rc} {out[-300:]}")
    if ul:
        doc = yaml.safe_load(ul["config"])
        check("unset loopback: webrtc.listen == 127.0.0.1:8555 and ice_servers == []",
              isinstance(doc, dict) and doc.get("webrtc") == {"listen": "127.0.0.1:8555", "ice_servers": []},
              repr(doc.get("webrtc") if isinstance(doc, dict) else doc))
        check("unset loopback: c1_main_h264 stays direct DVR ffmpeg URL",
              isinstance(doc, dict) and doc.get("streams", {}).get("c1_main_h264") ==
              f"ffmpeg:rtsp://{DVR_USER}:{DVR_PASS}@{DVR_HOST}:554/Streaming/Channels/101#video=h264",
              repr(doc.get("streams") if isinstance(doc, dict) else doc))

    # ---- 2. Secret SET: chained `_main_h264` on internal main name, no secrets
    st, rc, out = run_child("secret_set", True, scratch)
    check("set: child ran", st is not None and st["secret_enabled"] is True, f"rc={rc} {out[-300:]}")
    if not st:
        return

    doc = yaml.safe_load(st["config"])
    check("set: render_config parses as YAML dict", isinstance(doc, dict), type(doc).__name__)
    if not isinstance(doc, dict):
        return

    rtsp_listen = doc.get("rtsp", {}).get("listen", "")
    m = re.fullmatch(r"127\.0\.0\.1:(\d+)", str(rtsp_listen))
    rtsp_port = int(m.group(1)) if m else None
    check("set: rtsp.listen uses loopback port 127.0.0.1:<port>",
          rtsp_port is not None and 1 <= rtsp_port <= 65535 and rtsp_port not in st["forbidden_ports"],
          repr(rtsp_listen))
    check("set: rtsp.listen matches active configured port", rtsp_port == st["rtsp_port"],
          f"listen={rtsp_listen!r} active={st['rtsp_port']!r}")

    internal = st["internal"]
    for pub_name in ("c1_sub", "c1_main", "c1_main_h264", "c2_sub", "c2_main", "c2_main_h264"):
        iname = internal[pub_name]
        check(f"set: internal name for {pub_name} is 32 lowercase hex and hides public name",
              bool(INTERNAL_HEX_RE.match(iname)) and pub_name not in iname, repr(iname))

    forbidden = {
        "dvr_password": DVR_PASS,
        "dvr_host": DVR_HOST,
        "dvr_user": f"{DVR_USER}:",
        "api_password": st["api_password"],
        "rtsp_password": st["rtsp_password"],
        "app_secret": SECRET,
    }
    forbidden_special = dict(forbidden)
    forbidden_special["special_password_raw"] = SPECIAL_PASS
    forbidden_special["special_password_quoted"] = urllib.parse.quote(SPECIAL_PASS, safe="")

    streams = doc.get("streams") or {}
    check("set: streams[internal(c1_sub)] keeps in-process DVR RTSP URL",
          streams.get(internal["c1_sub"]) == f"rtsp://{DVR_USER}:{DVR_PASS}@{DVR_HOST}:554/Streaming/Channels/102",
          repr(streams.get(internal["c1_sub"])))
    check("set: streams[internal(c1_main)] keeps in-process DVR RTSP URL",
          streams.get(internal["c1_main"]) == f"rtsp://{DVR_USER}:{DVR_PASS}@{DVR_HOST}:554/Streaming/Channels/101",
          repr(streams.get(internal["c1_main"])))

    # Main chained source assertions on rendered YAML
    _check_chained_source(
        "set: render_config c1_main_h264",
        streams.get(internal["c1_main_h264"]),
        "c1_main",
        internal["c1_main"],
        rtsp_port,
        forbidden,
    )

    # source_for direct call assertions
    _check_chained_source(
        "set: source_for c1 main transcode",
        st["src_c1_h264"],
        "c1_main",
        internal["c1_main"],
        rtsp_port,
        forbidden,
    )
    check("set: source_for matches render_config for c1_main_h264",
          st["src_c1_h264"] == streams.get(internal["c1_main_h264"]),
          f"source_for={st['src_c1_h264']!r} render={streams.get(internal['c1_main_h264'])!r}")

    # Second channel isolation
    _check_chained_source(
        "set: render_config c2_main_h264",
        streams.get(internal["c2_main_h264"]),
        "c2_main",
        internal["c2_main"],
        rtsp_port,
        forbidden,
    )
    check("set: c2_main_h264 does NOT reference c1 internal main name",
          internal["c1_main"] not in str(streams.get(internal["c2_main_h264"])),
          repr(streams.get(internal["c2_main_h264"])))
    check("set: source_for c2 matches render_config",
          st["src_c2_h264"] == streams.get(internal["c2_main_h264"]),
          f"source_for={st['src_c2_h264']!r} render={streams.get(internal['c2_main_h264'])!r}")

    # Encrypted recorder remains exec: ... --transcode
    check("set: encrypted source_for keeps exec: ... --transcode",
          st["enc_h264"].startswith("exec:") and st["enc_h264"].endswith("--out {output} --transcode"),
          repr(st["enc_h264"]))

    # Custom main_path must not appear in chained _main_h264
    _check_chained_source(
        "set: custom main_path c1_main_h264",
        st["custom_h264"],
        "c1_main",
        internal["c1_main"],
        rtsp_port,
        forbidden,
    )
    check("set: custom main_path is NOT leaked into chained source",
          "/Custom/Main/Path" not in st["custom_h264"], repr(st["custom_h264"]))

    # Special characters in DVR password must not leak raw or URL-encoded
    _check_chained_source(
        "set: special-char password c1_main_h264",
        st["special_h264"],
        "c1_main",
        internal["c1_main"],
        rtsp_port,
        forbidden_special,
    )

    # Hardware accel suffix preservation
    _check_chained_source(
        "set: hwaccel videotoolbox c1_main_h264",
        st["hw_h264"],
        "c1_main",
        internal["c1_main"],
        rtsp_port,
        forbidden,
        hw_suffix=st["hw_suffix"],
    )

    # Channel zero
    zero_streams = st["zero_streams"]
    zero_pub_main = f"{st['zero_id']}_main"
    if internal["zero_main_h264"] in zero_streams:
        _check_chained_source(
            "set: channel_zero main_h264",
            zero_streams[internal["zero_main_h264"]],
            zero_pub_main,
            internal["zero_main"],
            rtsp_port,
            forbidden,
        )
    else:
        check("set: channel_zero main_h264 present in render_config", False, repr(sorted(zero_streams)))


def main():
    scratch = Path(tempfile.mkdtemp(
        prefix="go2rtc-chain-",
        dir="/private/tmp" if Path("/private/tmp").is_dir() else None,
    ))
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
