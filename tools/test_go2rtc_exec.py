"""Checks for H-4, secret-gated exec path quoting in go2rtc.source_for (docs/mac/SPEC.md H-4, AC-004; plan U-08).

go2rtc splits an `exec:` source on whitespace with a shell-style splitter (no shell runs it), so the Mac app's data
dir (`Application Support`) breaks the unquoted string. With SENTINEL_APP_SECRET set, source_for wraps sys.executable,
RELAY and SETTINGS_FILE in double quotes only when the path contains whitespace; a path containing `"` or a newline
raises ValueError, and desired_streams then omits that stream and logs without the path. With the secret unset the
string is byte for byte today's, spaces or not.

   .venv/bin/python3 tools/test_go2rtc_exec.py

Each case runs in a child interpreter (this file with --child) so the secret is read at a fresh import. The end-to-end
cases run the real go2rtc (SENTINEL_GO2RTC, else bin/go2rtc in this checkout or the main checkout) on scratch ports
19011-19013 with a fake "python" script that records its argv. Scratch dirs only; nothing touches data/ or a recorder.
"""
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.request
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
    elif mode == "render":
        py, rly, st = spec["paths"]["p"]
        patch(py, rly, st)
        Path(spec["config"]).write_text(go2rtc.render_config(settings()))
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


def find_go2rtc():
    cands = [os.environ.get("SENTINEL_GO2RTC", ""), str(ROOT / "bin" / "go2rtc")]
    try:   # a linked worktree has no bin/: the main checkout does
        common = subprocess.run(["git", "-C", str(ROOT), "rev-parse", "--git-common-dir"], capture_output=True,
                                text=True).stdout.strip()
        cands.append(str(Path(common).resolve().parent / "bin" / "go2rtc"))
    except Exception:   # noqa: BLE001
        pass
    for c in cands:
        if c and os.access(c, os.X_OK):
            return c
    return None


FAKE = '#!/bin/sh\nprintf \'%s\\n\' "$@" > "$FAKE_MARKER"\nexit 1\n'


def e2e(go2rtc_bin, scratch, label, secret, dirname, expect_run):
    """Render the config with the real code (paths under `dirname`), start the real go2rtc, request the stream."""
    base = scratch / label
    d = base / dirname
    d.mkdir(parents=True)
    fake = d / "python"
    fake.write_text(FAKE)
    fake.chmod(0o755)
    relay, st = d / "hikrelay.py", d / "settings.json"
    relay.write_text("")
    st.write_text("{}")
    cfg = base / "go2rtc.yaml"
    work = base / "cwd"
    work.mkdir()
    marker = base / "marker.txt"
    res, out = run_child("render", {"paths": {"p": [str(fake), str(relay), str(st)]}, "config": str(cfg)}, secret, scratch)
    if res is None:
        check(f"{label}: render the config", False, out[-300:])
        return
    env = {"PATH": "/usr/bin:/bin", "FAKE_MARKER": str(marker), "HOME": str(base)}
    log = open(base / "go2rtc.log", "wb")
    p = subprocess.Popen([go2rtc_bin, "-config", str(cfg)], stdout=log, stderr=subprocess.STDOUT, env=env, cwd=str(work))
    try:
        api = f"http://127.0.0.1:{PORTS['SENTINEL_API_PORT']}"
        up = False
        for _ in range(60):
            try:
                urllib.request.urlopen(api + "/api/streams", timeout=1).read()
                up = True
                break
            except Exception:   # noqa: BLE001
                time.sleep(0.1)
        check(f"{label}: go2rtc started on the scratch ports", up, (base / "go2rtc.log").read_text()[-300:])
        if not up:
            return
        try:   # the request starts the exec: source; it ends in an error because the fake script exits at once
            urllib.request.urlopen(api + "/api/stream.mp4?src=c1_main", timeout=5).read(10)
        except Exception:   # noqa: BLE001
            pass
        for _ in range(60):
            if marker.exists():
                break
            time.sleep(0.1)
        time.sleep(0.3)
    finally:
        p.terminate()
        try:
            p.wait(5)
        except subprocess.TimeoutExpired:
            p.kill()
        log.close()
    ran = marker.exists()
    if expect_run:
        check(f"{label}: the script under the odd path ran", ran, (base / "go2rtc.log").read_text()[-300:])
        if ran:
            args = marker.read_text().split("\n")[:-1]
            want = [str(relay), "stream", "--settings", str(st), "--channel-id", "c1", "--kind", "main", "--out"]
            check(f"{label}: argv arrives whole (relay, stream, --settings, settings path, ...)",
                  args[:9] == want and len(args) == 10 and args[9].startswith(f"rtsp://127.0.0.1:{PORTS['SENTINEL_RTSP_PORT']}/"),
                  args)
    else:
        check(f"{label}: unquoted spaced path does not run (today's behaviour, unchanged)", not ran)
    inj = [str(x) for x in scratch.rglob("INJ*")]
    check(f"{label}: no injected command ran", not inj, inj)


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
             "special": ["/we ird $x;`id`/py", "/we ird $(touch INJ)/hikrelay.py", "/we ird 'q' \\z/settings.json"],
             "special_nospace": ["/a$x;b/py", "/a'b/h.py", "/a\\b/s.json"],
             "quote_python": ['/a "b/python', RLY, SET], "quote_relay": [PY, '/a"/hikrelay.py', SET],
             "quote_settings": [PY, RLY, '/x"y/settings.json'],
             "nl_python": ["/a\nb/python", RLY, SET], "nl_relay": [PY, "/a\nb/h.py", SET], "nl_settings": [PY, RLY, "/a\nb/s.json"]}
    refused = [k for k in paths if k.startswith(("quote_", "nl_"))]
    spec = {"paths": paths}

    def trio(p, q=lambda x: x):
        py, rly, st = p
        return {"sub": golden(q(py), q(rly), q(st), "sub"), "main": golden(q(py), q(rly), q(st), "main"),
                "h264": golden(q(py), q(rly), q(st), "main", True)}

    def got(r, k):
        return {x: r[k][x] for x in ("sub", "main", "h264")}

    def dq(x):
        return f'"{x}"' if any(c.isspace() for c in x) else x

    # ---- secret UNSET: byte for byte today's, spaces or not
    un, out = run_child("strings", spec, False, scratch)
    check("unset: child ran", un is not None, out[-300:])
    if un:
        check("unset: space-free golden pinned from the current code",
              got(un, "nospace")["main"] == "exec:/opt/py/python /opt/app/hikrelay.py stream --settings /data/settings.json "
                                            "--channel-id c1 --kind main --out {output}"
              and got(un, "nospace")["h264"].endswith("--out {output} --transcode"), got(un, "nospace"))
        for k in paths:
            check(f"unset: {k} paths are today's unquoted string, never refused", got(un, k) == trio(paths[k]), got(un, k))
        exp = un["base_config"] + "\nstreams:\n" + "".join(
            f"  c1_{n}: {json.dumps(trio(paths['spaced'])[t])}\n" for n, t in (("sub", "sub"), ("main", "main"), ("main_h264", "h264"))
        ) + "preload:\n  c1_sub: video\n"
        check("unset: render_config with spaced paths is today's text", un["render_spaced"] == exp, un["render_spaced"])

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
    for k in ("only_relay", "only_python", "only_settings", "tab", "special"):
        check(f"set: {k}: only paths with whitespace are wrapped, verbatim (no escaping)", got(st, k) == trio(paths[k], dq), got(st, k))
    for k in refused:
        check(f"set: {k}: ValueError for every kind, message omits the path",
              all(st[k][x] == "ValueError" for x in ("sub", "main", "h264")) and
              not any(c in st[k].get("msg", "") for c in (paths[k][0], paths[k][1], paths[k][2]) if len(c) > 2),
              st[k])
    check("set: unencrypted recorder's rtsp:// strings unchanged by the secret", st["rtsp"] == un["rtsp"] and
          st["rtsp"]["main"].startswith("rtsp://"), st["rtsp"])
    exp = st["base_config"] + "\nstreams:\n" + "".join(
        f"  c1_{n}: {json.dumps(trio(paths['spaced'], dq)[t])}\n" for n, t in (("sub", "sub"), ("main", "main"), ("main_h264", "h264"))
    ) + "preload:\n  c1_sub: video\n"
    check("set: render_config carries the quoted strings", st["render_spaced"] == exp, st["render_spaced"])

    # ---- desired_streams omits an unquotable stream and does not log the path
    for k, bad in (("python", ["/LEAKTOKEN9 \"x/python", RLY, SET]), ("relay", [PY, "/LEAKTOKEN9\nx/h.py", SET]),
                   ("settings", [PY, RLY, "/LEAKTOKEN9 \"x/s.json"])):
        r, out = run_child("omit", {"paths": {"bad": bad}}, True, scratch)
        check(f"set: bad {k} path: desired_streams omits the channel's streams, no exception",
              r is not None and r["err"] is None and r["streams"] == [], r or out[-300:])
        if r:
            check(f"set: bad {k} path: nothing printed or logged contains the path",
                  "LEAKTOKEN9" not in r["printed"] + r["logged"] + (r["rendered"] or "") and "streams: {}" in (r["rendered"] or ""),
                  (r["printed"] + r["logged"])[:200])

    # ---- end to end with the real go2rtc
    g2 = find_go2rtc()
    check("go2rtc binary available for the end-to-end cases", g2 is not None)
    if g2:
        e2e(g2, scratch, "e2e set, `sp ace` dir", True, "sp ace", True)
        e2e(g2, scratch, "e2e set, $ ; ` ' \\ ( ) in the dir name", True,
            "we ird $x; `touch INJ2` $(touch INJ) 'q' \\z", True)
        e2e(g2, scratch, "e2e unset, `sp ace` dir", False, "sp ace", False)


if __name__ == "__main__":
    if len(sys.argv) > 2 and sys.argv[1] == "--child":
        child(sys.argv[2])
    else:
        main()
