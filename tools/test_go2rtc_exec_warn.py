"""Checks for the one-line warning when H-4 refuses an exec path (docs/mac/SPEC.md H-4, AC-004; follow-up to U-87).

With Stream Encryption on, a path go2rtc cannot take drops every encrypted stream, so `Go2rtc._spawn` says so once, with
no path in the line. desired_streams stays silent (status() calls it on every poll).

   .venv/bin/python3 tools/test_go2rtc_exec_warn.py

go2rtc is never run: `_popen`, `up` and the RTSP listener check are replaced. Each case runs in a child interpreter
(--child). Scratch data dir only; nothing touches data/ or a recorder.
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
    extra = " ".join(str(extra).split())[:300]
    print(("PASS " if ok else "FAIL ") + name + (f"  [{extra}]" if extra and not ok else ""))


HERE = Path(__file__).resolve()
ROOT = HERE.parent.parent
APP = ROOT / "app"
SECRET = "u87-warn-secret-" + "A1s2D3f4" * 4   # matches [A-Za-z0-9_-]{32,}; a test value, not a real one
LINE = ("go2rtc: encrypted live view is off: an install or data path has a character go2rtc cannot take "
        '(" # { } or a line break)\n')
GOOD = ["/opt/py/python", "/opt/app/hikrelay.py", "/data/settings.json"]
SPACED = ["/a b/python", "/a b/hikrelay.py", "/a b/settings.json"]


def child():
    spec = json.loads(os.environ["WARN_SPEC"])
    sys.path.insert(0, str(APP))
    import contextlib
    import io
    import hwaccel
    hwaccel._current = ("cpu", None)   # never detect(): that would spawn ffmpeg
    import go2rtc
    from settings import Channel, Connection, Settings

    class Proc:
        pid = 4242

        def poll(self):
            return None

        def terminate(self):
            pass

        kill = terminate

        def wait(self, timeout=None):
            return 0

    out = {}
    for key, case in spec.items():
        sys.executable, relay, settings_file = case["paths"]
        go2rtc.RELAY, go2rtc.SETTINGS_FILE = Path(relay), Path(settings_file)
        s = Settings(connection=Connection(host="10.0.0.5", username="admin", password="pw", key="k",
                                           encrypted=case.get("encrypted", True)),
                     channels=[Channel(id="c1", channel=1)])
        g = go2rtc.Go2rtc(lambda: s)
        launches = []
        g._popen = lambda log, umask=None: launches.append(1) or Proc()
        g.up = lambda: True
        g._verify_rtsp_listener = lambda port, pid, is_up=False: not case.get("squatted")
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf), contextlib.redirect_stderr(buf):
            g._spawn()
        spawned = buf.getvalue()
        quiet = io.StringIO()
        with contextlib.redirect_stdout(quiet), contextlib.redirect_stderr(quiet):
            go2rtc.desired_streams(s)
            g._get = lambda path, timeout=3: {}
            g.status()
        g.stop()
        out[key] = {"spawn": spawned, "quiet": quiet.getvalue(), "launches": len(launches)}
    print("RESULT:" + json.dumps(out))


def run_child(spec, secret, scratch):
    env = {k: v for k, v in os.environ.items() if not k.startswith("SENTINEL_")}
    env.update(SENTINEL_DATA=str(scratch / "data"), PYTHONDONTWRITEBYTECODE="1", WARN_SPEC=json.dumps(spec))
    if secret:
        env["SENTINEL_APP_SECRET"] = SECRET
    r = subprocess.run([sys.executable, str(HERE), "--child"], capture_output=True, text=True, env=env, timeout=120,
                       cwd=str(ROOT))
    line = [l for l in r.stdout.splitlines() if l.startswith("RESULT:")]
    res = json.loads(line[0][7:]) if r.returncode == 0 and line else None
    return res, r.stdout + r.stderr


def run(scratch):
    bad = {}
    for kind, d in {"double quote": '/LEAKTOKEN9"b', "newline": "/LEAKTOKEN9\nb", "carriage return": "/LEAKTOKEN9\rb",
                    "hash": "/LEAKTOKEN9#b", "open brace": "/LEAKTOKEN9{b", "close brace": "/LEAKTOKEN9}b",
                    "invalid UTF-8": "/LEAKTOKEN9\udc80b"}.items():
        for i, pos in enumerate(("python", "relay", "settings")):
            paths = list(GOOD)
            paths[i] = f"{d}/{Path(GOOD[i]).name}"
            bad[f"{kind} in the {pos} path"] = {"paths": paths}
    hashed = bad["hash in the settings path"]["paths"]

    for secret in (False, True):
        mode = "secret set" if secret else "unset"
        spec = dict(bad)
        spec["good"] = {"paths": GOOD}
        spec["spaced"] = {"paths": SPACED}
        spec["unencrypted"] = {"paths": hashed, "encrypted": False}
        if secret:
            spec["squatted"] = {"paths": hashed, "squatted": True}
        res, out = run_child(spec, secret, scratch)
        check(f"{mode}: child ran", res is not None, out[-400:])
        if not res:
            continue
        for key in bad:
            got = res[key]["spawn"]
            check(f"{mode}: {key}: spawn prints exactly the one line, without the path", got == LINE, got)
            check(f"{mode}: {key}: go2rtc is still started (other streams and the API stay)",
                  res[key]["launches"] == 1, res[key]["launches"])
        for key in ("good", "spaced", "unencrypted"):
            check(f"{mode}: {key}: spawn prints nothing", res[key]["spawn"] == "", res[key]["spawn"])
        noisy = {k: v["quiet"] for k, v in res.items() if v["quiet"]}
        check(f"{mode}: desired_streams and status() stay silent", not noisy, noisy)
        if secret:
            got = res["squatted"]["spawn"]
            check("secret set: the line is printed once however many times spawn retries",
                  res["squatted"]["launches"] == 5 and got.count(LINE) == 1 and "LEAKTOKEN9" not in got, got)


def main():
    scratch = Path(tempfile.mkdtemp(prefix="go2rtc-exec-warn-",
                                    dir="/private/tmp" if Path("/private/tmp").is_dir() else None))
    (scratch / "data").mkdir()
    try:
        run(scratch)
    finally:
        shutil.rmtree(scratch, ignore_errors=True)
    print(f"{sum(PASS)}/{len(PASS)} passed")
    sys.exit(0 if PASS and all(PASS) else 1)


if __name__ == "__main__":
    if len(sys.argv) > 1 and sys.argv[1] == "--child":
        child()
    else:
        main()
