"""Checks for U-87, H-4 exec path quoting for every install (docs/mac/SPEC.md H-4, AC-004; PLAN U-87).

The quoting and refusal rules that U-08 applied only with SENTINEL_APP_SECRET set now apply without it too: a path
holding any whitespace is double-quoted verbatim; a path holding `"`, newline, CR, `#`, `{`, `}` or bytes that are not
UTF-8 raises ValueError without the path, and desired_streams omits that channel's streams and logs nothing. Space-free
strings stay byte-identical to what `main` produced.

   .venv/bin/python3 tools/test_go2rtc_exec_all.py

The real-go2rtc cases are in tools/mac_it_go2rtc_exec_space.py (macOS only). Each case runs in a child interpreter
(--child) with no app secret unless the case says so. Nothing is executed at the fake paths; scratch dirs only.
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
SECRET = "u87-test-secret-" + "T5y6U7i8" * 4   # matches [A-Za-z0-9_-]{32,}; a test value, not a real one

PY, RLY, SET = "/opt/py/python", "/opt/app/hikrelay.py", "/data/settings.json"
NAMES = ("python", "hikrelay.py", "settings.json")
TAIL = "--channel-id {cid} --kind {kind} --out {{output}}"
KINDS = (("sub", "sub", False), ("main", "main", False), ("h264", "main", True))


def golden(py, rly, st, kind, transcode=False, cid="c1"):
    return (f"exec:{py} {rly} stream --settings {st} " + TAIL.format(cid=cid, kind=kind)
            + (" --transcode" if transcode else ""))


def child(mode):
    spec = json.loads(os.environ["U87_SPEC"])
    sys.path.insert(0, str(APP))
    import contextlib
    import io
    import logging
    import hwaccel
    hwaccel._current = ("cpu", None)   # never detect(): that would spawn ffmpeg
    import go2rtc
    from settings import Channel, Connection, Settings

    def settings(encrypted=True):
        return Settings(connection=Connection(host="10.0.0.5", username="admin", password="pw:/?#", encrypted=encrypted,
                                              key="k" if encrypted else ""),
                        channels=[Channel(id="c1", channel=1), Channel(id="c2", channel=2)])

    def patch(py, rly, st):
        sys.executable = py
        go2rtc.RELAY = Path(rly)
        go2rtc.SETTINGS_FILE = Path(st)

    out = {}
    if mode == "strings":
        for key, (py, rly, st) in spec["paths"].items():
            patch(py, rly, st)
            s = settings()
            res = {}
            for label, kind, tc in KINDS:
                try:
                    res[label] = go2rtc.source_for(s, s.channels[0], kind, tc)
                except ValueError as e:
                    res[label] = "ValueError"
                    res.setdefault("msgs", []).append(str(e))
                except Exception as e:   # noqa: BLE001
                    res[label] = "OTHER:" + type(e).__name__
            out[key] = res
        patch(*spec["paths"]["spaced"])
        out["render_spaced"] = go2rtc.render_config(settings())
        patch(*spec["paths"]["nospace"])
        out["render_nospace"] = go2rtc.render_config(settings())
        out["base_config"] = go2rtc.BASE_CONFIG
    elif mode == "omit":
        patch(*spec["paths"]["bad"])
        buf, recs = io.StringIO(), []

        class H(logging.Handler):
            def emit(self, r):
                recs.append(r.getMessage())
        logging.getLogger().addHandler(H())
        logging.getLogger().setLevel(1)
        err = streams = rendered = rtsp = None
        said = None
        with contextlib.redirect_stdout(buf), contextlib.redirect_stderr(buf):
            try:
                streams = go2rtc.desired_streams(settings())
                rendered = go2rtc.render_config(settings())
                said = [buf.getvalue(), list(recs)]   # before the unencrypted control below
                rtsp = go2rtc.desired_streams(settings(encrypted=False))
            except Exception as e:   # noqa: BLE001
                err = type(e).__name__
        out = {"err": err, "streams": sorted(streams) if streams is not None else None, "rendered": rendered,
               "rtsp": {k: str(v).split("://")[0] for k, v in (rtsp or {}).items()},
               "printed": said[0] if said else None, "logged": said[1] if said else None}
    print("RESULT:" + json.dumps(out))


def run_child(mode, spec, secret, scratch):
    env = {k: v for k, v in os.environ.items() if not k.startswith("SENTINEL_")}
    env.update(SENTINEL_DATA=str(scratch / "data"), PYTHONDONTWRITEBYTECODE="1", U87_SPEC=json.dumps(spec))
    if secret:
        env["SENTINEL_APP_SECRET"] = SECRET
    r = subprocess.run([sys.executable, str(HERE), "--child", mode], capture_output=True, text=True, env=env,
                       timeout=120, cwd=str(ROOT))
    line = [l for l in r.stdout.splitlines() if l.startswith("RESULT:")]
    res = json.loads(line[0][7:]) if r.returncode == 0 and line else None
    return res, r.stdout + r.stderr


def quoted(x):
    return f'"{x}"' if any(c.isspace() for c in x) else x


def trio(paths, q=quoted):
    py, rly, st = (q(p) for p in paths)
    return {label: golden(py, rly, st, kind, tc) for label, kind, tc in KINDS}


def got(res, key):
    return {label: res[key].get(label) for label, _, _ in KINDS}


def run(scratch):
    spaced = ["/a b/python", "/a b/hikrelay.py", "/a b/settings.json"]
    paths = {"nospace": [PY, RLY, SET], "special_nospace": ["/a$x;b/py", "/a'b/h.py", "/a\\b/s.json"],
             "spaced": spaced,
             "only_python": ["/a b/python", RLY, SET], "only_relay": [PY, "/a b/hikrelay.py", SET],
             "only_settings": [PY, RLY, "/Users/x/Library/Application Support/SentinelEye/settings.json"],
             "tab": ["/a\tb/python", RLY, SET], "vtab": ["/a\x0bb/python", RLY, SET],
             "formfeed": [PY, "/a\x0cb/h.py", SET], "nbsp": [PY, RLY, "/a\u00a0b/s.json"],
             "emsp": ["/a\u2003b/python", RLY, SET],
             "special": ["/we ird $x;`id`/py", "/we ird $(touch INJ)/hikrelay.py",
                         "/we ird 'q' \\z/settings.json"]}
    # each forbidden character, and a path that is not UTF-8, in each of the three positions
    bad_kinds = {"double quote": '/LEAKTOKEN9"b', "newline": "/LEAKTOKEN9\nb", "carriage return": "/LEAKTOKEN9\rb",
                 "hash": "/LEAKTOKEN9#b", "open brace": "/LEAKTOKEN9{b", "close brace": "/LEAKTOKEN9}b",
                 "invalid UTF-8": "/LEAKTOKEN9\udc80b"}
    bad = {}
    for kind, d in bad_kinds.items():
        for i, pos in enumerate(("python", "relay", "settings")):
            trip = [PY, RLY, SET]
            trip[i] = f"{d}/{NAMES[i]}"
            bad[(kind, pos)] = trip
    bad[("hash with a space", "settings")] = [PY, RLY, "/LEAKTOKEN9 a#c/settings.json"]
    bad[("template {output}", "relay")] = [PY, "/LEAKTOKEN9{output}/hikrelay.py", SET]
    for (kind, pos), trip in bad.items():
        paths[f"bad {kind} {pos}"] = trip

    un, out = run_child("strings", {"paths": paths}, False, scratch)
    check("unset: child ran", un is not None, out[-300:])
    if un:
        check("control: space-free string is main's, pinned",
              un["nospace"]["main"] == "exec:/opt/py/python /opt/app/hikrelay.py stream --settings /data/settings.json "
                                       "--channel-id c1 --kind main --out {output}", un["nospace"])
        check("control: space-free sub and transcode strings are main's",
              got(un, "nospace") == trio(paths["nospace"], str), got(un, "nospace"))
        check("control: space-free paths with $ ; ' \\ are unquoted and unchanged",
              got(un, "special_nospace") == trio(paths["special_nospace"], str), got(un, "special_nospace"))
        check("unset: AC-004 string for /a b/python, /a b/hikrelay.py, /a b/settings.json",
              un["spaced"]["main"] == 'exec:"/a b/python" "/a b/hikrelay.py" stream --settings "/a b/settings.json" '
                                      '--channel-id c1 --kind main --out {output}', un["spaced"]["main"])
        for k in ("spaced", "only_python", "only_relay", "only_settings", "tab", "vtab", "formfeed", "nbsp", "emsp",
                  "special"):
            check(f"unset: {k}: only the paths with whitespace are wrapped, verbatim, for sub, main and transcode",
                  got(un, k) == trio(paths[k]), got(un, k))
        for (kind, pos), trip in bad.items():
            res = un[f"bad {kind} {pos}"]
            check(f"unset: {kind} in the {pos} path: ValueError for every stream, message without the path",
                  all(res.get(label) == "ValueError" for label, _, _ in KINDS)
                  and not any("LEAKTOKEN9" in m for m in res.get("msgs", [])), res)
        for key, p in (("render_spaced", spaced), ("render_nospace", paths["nospace"])):
            lines = [f"  {cid}_{name}: {json.dumps(golden(*(quoted(x) for x in p), kind, tc, cid))}"
                     for cid in ("c1", "c2") for name, kind, tc in
                     (("sub", "sub", False), ("main", "main", False), ("main_h264", "main", True))]
            exp = un["base_config"] + "\nstreams:\n" + "\n".join(lines) + "\npreload:\n  c1_sub: video\n  c2_sub: video\n"
            label = "unset: render_config quotes spaced paths" if key == "render_spaced" \
                else "control: render_config with space-free paths is main's text"
            check(label, un[key] == exp, un[key])

    st, out = run_child("strings", {"paths": paths}, True, scratch)
    check("secret set: child ran", st is not None, out[-300:])
    if st and un:
        diff = [k for k in paths if got(st, k) != got(un, k)]
        check("the app secret makes no difference to exec strings or refusals", not diff, diff)

    # desired_streams: an unquotable path omits the exec streams, without a word about the path
    for (kind, pos), trip in bad.items():
        r, out = run_child("omit", {"paths": {"bad": trip}}, False, scratch)
        check(f"unset: {kind} in the {pos} path: desired_streams omits the channels' streams, no exception",
              r is not None and r["err"] is None and r["streams"] == [], r or out[-300:])
        ran = r is not None and r["err"] is None
        check(f"unset: {kind} in the {pos} path: nothing is printed or logged at all",
              ran and r["printed"] == "" and r["logged"] == [], (r["printed"], r["logged"]) if r else out[-200:])
        check(f"unset: {kind} in the {pos} path: the rendered config has no streams and not the path",
              ran and "streams: {}" in r["rendered"] and "LEAKTOKEN9" not in r["rendered"],
              r["rendered"][-200:] if ran else out[-200:])
        if kind == "hash":
            check(f"control: {kind} in the {pos} path: an unencrypted recorder keeps all its streams",
                  ran and set(r["rtsp"]) == {f"{c}_{n}" for c in ("c1", "c2") for n in ("sub", "main", "main_h264")}
                  and r["rtsp"]["c1_main"] == "rtsp", r["rtsp"] if r else out[-200:])


def main():
    scratch = Path(tempfile.mkdtemp(prefix="go2rtc-exec-all-",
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
