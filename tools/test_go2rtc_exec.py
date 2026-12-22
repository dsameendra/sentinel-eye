"""Checks for H-4, exec path quoting in go2rtc.source_for (docs/mac/SPEC.md H-4, AC-004; plan U-08, U-87).

go2rtc splits an `exec:` source on whitespace with a shell-style splitter (no shell runs it), so the Mac app's data
dir (`Application Support`) breaks the unquoted string. With or without SENTINEL_APP_SECRET (U-87), source_for wraps
sys.executable, RELAY and SETTINGS_FILE in double quotes only when the path contains whitespace; a path containing
`"` or a newline raises ValueError, and desired_streams then omits that stream and logs without the path.

   .venv/bin/python3 tools/test_go2rtc_exec.py

Each case runs in a child interpreter (this file with --child) so the secret is read at a fresh import. The cases that
run the real go2rtc live in tools/mac_it_go2rtc_exec_space.py (macOS only; PLAN rule 3). Scratch dirs only; nothing
touches data/ or a recorder.
"""
import json
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

PASS = []


def check(name, ok, extra=""):
    PASS.append(bool(ok))
    extra = " ".join(str(extra).split())[:240]
    print(("PASS " if ok else "FAIL ") + name + (f"  [{extra}]" if extra and not ok else ""))


HERE = Path(__file__).resolve()
ROOT = HERE.parent.parent
APP = ROOT / "app"
SECRET = "u08-test-secret-" + "A1b2C3d4" * 4   # matches [A-Za-z0-9_-]{32,}; a test value, not a real one
PORTS = {"SENTINEL_API_PORT": "19011", "SENTINEL_RTSP_PORT": "19012", "SENTINEL_WEBRTC_PORT": "19013"}

# fixed fake paths for the string cases (nothing is executed there)
PY, RLY, SET = "/opt/py/python", "/opt/app/hikrelay.py", "/data/settings.json"
SP_PY, SP_RLY, SP_SET = "/a b/python", "/a b/hikrelay.py", "/a b/settings.json"
TAIL = "--channel-id c1 --kind {kind} --out {{output}}"


def golden(py, rly, st, kind, transcode=False):
    return f"exec:{py} {rly} stream --settings {st} " + TAIL.format(kind=kind) + (" --transcode" if transcode else "")


def child(mode):
    spec = json.loads(os.environ["U08_SPEC"])
    sys.path.insert(0, str(APP))
    import logging
    import io
    import contextlib
    import go2rtc
    from settings import Channel, Connection, Settings

    def settings(encrypted=True):
        return Settings(connection=Connection(host="10.0.0.5", username="admin", password="pw:/?#", encrypted=encrypted, key="k"),
                        channels=[Channel(id="c1", channel=1)])

    def patch(py, rly, st):
        sys.executable = py
        go2rtc.RELAY = Path(rly)
        go2rtc.SETTINGS_FILE = Path(st)

    out = {}
    if mode == "strings":
        for key, (py, rly, st) in spec["paths"].items():
            patch(py, rly, st)
            s = settings()
            ch = s.channels[0]
            res = {}
            for label, kind, tc in (("sub", "sub", False), ("main", "main", False), ("h264", "main", True)):
                try:
                    res[label] = go2rtc.source_for(s, ch, kind, tc)
                except ValueError as e:
                    res[label] = "ValueError"
                    res["msg"] = str(e)
                except Exception as e:   # noqa: BLE001
                    res[label] = "OTHER:" + type(e).__name__
            out[key] = res
        # an unencrypted recorder keeps its rtsp:// URLs whatever the secret and paths
        patch(SP_PY, SP_RLY, SP_SET)
        s = settings(encrypted=False)
        out["rtsp"] = {"main": go2rtc.source_for(s, s.channels[0], "main"),
                       "h264": go2rtc.source_for(s, s.channels[0], "main", True)}
        out["render_spaced"] = go2rtc.render_config(settings())
        out["base_config"] = go2rtc.BASE_CONFIG
    elif mode == "omit":
        py, rly, st = spec["paths"]["bad"]
        patch(py, rly, st)
        buf = io.StringIO()
        recs = []

        class H(logging.Handler):
            def emit(self, r):
                recs.append(r.getMessage())
        h = H()
        logging.getLogger().addHandler(h)
        logging.getLogger().setLevel(1)
        err = None
        streams = None
        rendered = None
        with contextlib.redirect_stdout(buf), contextlib.redirect_stderr(buf):
            try:
                streams = go2rtc.desired_streams(settings())
                rendered = go2rtc.render_config(settings())
            except Exception as e:   # noqa: BLE001
                err = type(e).__name__
        out = {"err": err, "streams": sorted(streams) if streams is not None else None,
               "printed": buf.getvalue(), "logged": "\n".join(recs),
               "rendered": rendered}
    print("RESULT:" + json.dumps(out))


def run_child(mode, spec, secret, scratch):
    env = {k: v for k, v in os.environ.items() if not k.startswith("SENTINEL_")}
    env.update(SENTINEL_DATA=str(scratch / "data"), PYTHONDONTWRITEBYTECODE="1", U08_SPEC=json.dumps(spec), **PORTS)
    if secret:
        env["SENTINEL_APP_SECRET"] = SECRET
    r = subprocess.run([sys.executable, str(HERE), "--child", mode], capture_output=True, text=True, env=env,
                       timeout=120, cwd=str(ROOT))
    line = [l for l in r.stdout.splitlines() if l.startswith("RESULT:")]
    res = json.loads(line[0][7:]) if r.returncode == 0 and line else None
    return res, r.stdout + r.stderr


def main():
    scratch = Path(tempfile.mkdtemp(prefix="go2rtcexec-", dir="/private/tmp" if Path("/private/tmp").is_dir() else None))
    (scratch / "data").mkdir()
    try:
        run(scratch)
    finally:
        shutil.rmtree(scratch, ignore_errors=True)
    print(f"{sum(PASS)}/{len(PASS)} passed")
    sys.exit(0 if all(PASS) else 1)


def run(scratch):
    paths = {"nospace": [PY, RLY, SET], "spaced": [SP_PY, SP_RLY, SP_SET],
             "only_relay": [PY, SP_RLY, SET], "only_python": [SP_PY, RLY, SET], "only_settings": [PY, RLY, SP_SET],
             "tab": ["/a\tb/python", RLY, SET],
             "vtab": ["/a\x0bb/python", RLY, SET], "formfeed": [PY, "/a\x0cb/h.py", SET],
             "nbsp": [PY, RLY, "/a\u00a0b/s.json"], "emsp": ["/a\u2003b/python", RLY, SET],
             "special": ["/we ird $x;`id`/py", "/we ird $(touch INJ)/hikrelay.py", "/we ird 'q' \\z/settings.json"],
             "special_nospace": ["/a$x;b/py", "/a'b/h.py", "/a\\b/s.json"],
             "quote_python": ['/a "b/python', RLY, SET], "quote_relay": [PY, '/a"/hikrelay.py', SET],
             "quote_settings": [PY, RLY, '/x"y/settings.json'],
             "nl_python": ["/a\nb/python", RLY, SET], "nl_relay": [PY, "/a\nb/h.py", SET], "nl_settings": [PY, RLY, "/a\nb/s.json"],
             "cr_python": ["/a\rb/python", RLY, SET], "cr_relay": [PY, "/a\rb/h.py", SET], "cr_settings": [PY, RLY, "/a\rb/s.json"]}
    # red-team F1-F4: with the secret set, `#`, `{`, `}` and bytes that are not UTF-8 are refused like `"` and newline
    bad_kinds = {"wshash": "/a b#c/%s", "hash": "/a#b/%s", "brace": "/a{output}b/%s", "cbrace": "/a}b/%s",
                 "surrogate": "/a\udc80b/%s"}
    base_names = (PY.rsplit("/", 1)[1], RLY.rsplit("/", 1)[1], SET.rsplit("/", 1)[1])
    for kind, tpl in bad_kinds.items():
        for i, pos in enumerate(("python", "relay", "settings")):
            trip = [PY, RLY, SET]
            trip[i] = tpl % base_names[i]
            paths[f"bad_{kind}_{pos}"] = trip
    refused = [k for k in paths if k.startswith(("quote_", "nl_", "cr_", "bad_"))]
    spec = {"paths": paths}

    def trio(p, q=lambda x: x):
        py, rly, st = p
        return {"sub": golden(q(py), q(rly), q(st), "sub"), "main": golden(q(py), q(rly), q(st), "main"),
                "h264": golden(q(py), q(rly), q(st), "main", True)}

    def got(r, k):
        return {x: r[k][x] for x in ("sub", "main", "h264")}

    def dq(x):
        return f'"{x}"' if any(c.isspace() for c in x) else x

    # ---- secret UNSET: the same quoting and refusals (U-87); space-free strings are still main's
    un, out = run_child("strings", spec, False, scratch)
    check("unset: child ran", un is not None, out[-300:])
    if un:
        check("unset: space-free golden pinned from the current code",
              got(un, "nospace")["main"] == "exec:/opt/py/python /opt/app/hikrelay.py stream --settings /data/settings.json "
                                            "--channel-id c1 --kind main --out {output}"
              and got(un, "nospace")["h264"].endswith("--out {output} --transcode"), got(un, "nospace"))
        for k in paths:
            if k in refused:
                check(f"unset: {k}: ValueError for every kind", all(un[k][x] == "ValueError" for x in ("sub", "main", "h264")), un[k])
            else:
                check(f"unset: {k}: only paths with whitespace are wrapped", got(un, k) == trio(paths[k], dq), got(un, k))
        exp = un["base_config"] + "\nstreams:\n" + "".join(
            f"  c1_{n}: {json.dumps(trio(paths['spaced'], dq)[t])}\n" for n, t in (("sub", "sub"), ("main", "main"), ("main_h264", "h264"))
        ) + "preload:\n  c1_sub: video\n"
        check("unset: render_config carries the quoted strings", un["render_spaced"] == exp, un["render_spaced"])

    # ---- secret SET
    st, out = run_child("strings", spec, True, scratch)
    check("set: child ran", st is not None, out[-300:])
    if not st:
        return
    check("set: space-free paths give today's string exactly (incl. $ ; ' \\ in names)",
          all(got(st, k) == trio(paths[k]) for k in ("nospace", "special_nospace")), got(st, "special_nospace"))
    check("set: AC-004 string for /a b/python, /a b/hikrelay.py, /a b/settings.json",
          st["spaced"]["main"] == 'exec:"/a b/python" "/a b/hikrelay.py" stream --settings "/a b/settings.json" '
                                  '--channel-id c1 --kind main --out {output}', st["spaced"]["main"])
    check("set: sub and transcode variants quoted the same way", got(st, "spaced") == trio(paths["spaced"], dq)
          and st["spaced"]["h264"].endswith("--out {output} --transcode"), got(st, "spaced"))
    for k in ("only_relay", "only_python", "only_settings", "tab", "vtab", "formfeed", "nbsp", "emsp", "special"):
        check(f"set: {k}: only paths with whitespace are wrapped, verbatim (no escaping)", got(st, k) == trio(paths[k], dq), got(st, k))
    for k in refused:
        check(f"set: {k}: ValueError for every kind, message omits the path",
              all(st[k][x] == "ValueError" for x in ("sub", "main", "h264")) and
              not any(c in st[k].get("msg", "") for c in (paths[k][0], paths[k][1], paths[k][2]) if len(c) > 2),
              st[k])
    import yaml
    parsed = yaml.safe_load(st["render_spaced"])
    prev_secret = os.environ.get("SENTINEL_APP_SECRET")
    try:
        os.environ["SENTINEL_APP_SECRET"] = SECRET
        sys.path.insert(0, str(APP))
        import appsecret
        internal = appsecret.internal_stream_name
        internal_main = internal("c1_main")
        exp_streams = {internal(f"c1_{n}"): trio(paths["spaced"], dq)[t]
                       for n, t in (("sub", "sub"), ("main", "main"), ("main_h264", "h264"))}
        exp_preload = {internal("c1_sub"): "video"}
    finally:
        if prev_secret is None:
            os.environ.pop("SENTINEL_APP_SECRET", None)
        else:
            os.environ["SENTINEL_APP_SECRET"] = prev_secret
    check("set: unencrypted recorder keeps main rtsp:// and chains h264 via internal stream name",
          st["rtsp"]["main"] == un["rtsp"]["main"]
          and st["rtsp"]["main"].startswith("rtsp://")
          and st["rtsp"]["h264"].startswith(f"ffmpeg:{internal_main}#video=h264"), st["rtsp"])
    check("set: render_config carries the quoted strings",
          isinstance(parsed, dict) and parsed.get("streams") == exp_streams and parsed.get("preload") == exp_preload,
          st["render_spaced"])

    # ---- desired_streams omits an unquotable stream and does not log the path
    omit_cases = []
    for kind, tpl in bad_kinds.items():
        for i, pos in enumerate(("python", "relay", "settings")):
            trip = [PY, RLY, SET]
            trip[i] = tpl.replace("/a", "/LEAKTOKEN9", 1) % base_names[i]
            omit_cases.append((f"{kind} {pos}", trip))
    for k, bad in omit_cases:
        r, out = run_child("omit", {"paths": {"bad": bad}}, True, scratch)
        check(f"set: bad {k} path: desired_streams omits the channel's streams, no exception",
              r is not None and r["err"] is None and r["streams"] == [], r or out[-300:])
        if r:
            check(f"set: bad {k} path: nothing printed or logged contains the path",
                  "LEAKTOKEN9" not in r["printed"] + r["logged"] + (r["rendered"] or "") and "streams: {}" in (r["rendered"] or ""),
                  (r["printed"] + r["logged"])[:200])
    for k, bad in (("python", ["/LEAKTOKEN9 \"x/python", RLY, SET]), ("relay", [PY, "/LEAKTOKEN9\nx/h.py", SET]),
                   ("settings", [PY, RLY, "/LEAKTOKEN9 \"x/s.json"])):
        r, out = run_child("omit", {"paths": {"bad": bad}}, True, scratch)
        check(f"set: bad {k} path: desired_streams omits the channel's streams, no exception",
              r is not None and r["err"] is None and r["streams"] == [], r or out[-300:])
        if r:
            check(f"set: bad {k} path: nothing printed or logged contains the path",
                  "LEAKTOKEN9" not in r["printed"] + r["logged"] + (r["rendered"] or "") and "streams: {}" in (r["rendered"] or ""),
                  (r["printed"] + r["logged"])[:200])


if __name__ == "__main__":
    if len(sys.argv) > 2 and sys.argv[1] == "--child":
        child(sys.argv[2])
    else:
        main()
