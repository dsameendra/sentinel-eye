"""Red-team follow-ups for the ffmpeg/ffprobe path hook (docs/mac/SPEC.md H-1, AC-001), companion to test_binpath.py.

 A. SENTINEL_FFMPEG / SENTINEL_FFPROBE containing any whitespace are rejected at import with the same message as other
    bad values ("<VAR> must be an absolute path to an executable"), non-zero exit, no traceback, value not echoed.
    Why: go2rtc 1.9.14 splits its ffmpeg exec string on whitespace (fork/exec .../sp: no such file) and quoting breaks
    its version probe; the Mac supervisor passes a space-free symlink.
 B. When thumbnails' ffmpeg call fails (non-zero exit) or the binary is missing, the error text it produces (what
    server.py puts in a 503 body) is non-empty and does not contain the configured binary path.
 C. SENTINEL_FFMPEG="" behaves as unset (bare "ffmpeg", no ffmpeg: block); " " exits non-zero with the message and no
    traceback; same for SENTINEL_FFPROBE.

   .venv/bin/python3 tools/test_binpath_redteam.py

Child interpreters read the environment at a fresh import; fake executables; scratch SENTINEL_DATA; never data/.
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
    print(("PASS " if ok else "FAIL ") + name + (f"  [{extra}]" if extra else ""))


HERE = Path(__file__).resolve()
ROOT = HERE.parent.parent
APP = ROOT / "app"
MSG = "must be an absolute path to an executable"
GOLDEN_CONFIG_HEAD = 'api:\n  listen: "127.0.0.1:1984"'


def child(mode):
    sys.path.insert(0, str(APP))
    extra = {}
    import hwaccel
    hwaccel._current = ("cpu", None)
    import binpath
    if mode == "values":
        extra["ffmpeg"], extra["ffprobe"] = binpath.FFMPEG, binpath.FFPROBE
    elif mode == "config":
        import go2rtc
        from settings import Channel, Connection, Settings
        s = Settings(connection=Connection(host="192.0.2.10", username="u", password="p"),
                     channels=[Channel(id="c1", channel=1)])
        extra["config"] = go2rtc.render_config(s)
    else:   # thumb_fail / thumb_missing
        import coverage
        import db
        import hikrelay as h
        import playback_session as psess
        import thumbnails
        frame = psess.Frame(0, True, b"\x00\x00\x00\x01\x65x", {"time_source": "rtp", "codec": "h264"}, False)

        class FakeReader:
            def __init__(self, *a, **k):
                import queue
                self.q = queue.Queue()
                self.q.put(frame)

            def start(self):
                pass

            def stop(self):
                pass
        psess.PlaybackReader = FakeReader
        psess.calibration_for_time = lambda ch, t: 0.0
        coverage.not_recorded = lambda *a, **k: False
        db.write = lambda *a, **k: None
        h.conn_of = lambda s: {}
        h.playback_path = lambda ch, o: "/x"
        if mode == "thumb_missing":
            os.remove(os.environ["SENTINEL_FFMPEG"])
        ev = dict(id="evt1", channel="c1", start_utc="2026-01-01T00:00:00+00:00", end_utc="2026-01-01T00:00:04+00:00")
        try:
            extra["returned"] = repr(thumbnails._generate(ev, {}, "", 0))
        except Exception as e:
            extra["error"] = str(e)
            extra["error_repr"] = repr(e)
            extra["error_type"] = type(e).__name__
    print("RESULT:" + json.dumps(extra))


def clean_env(scratch, **kw):
    env = {k: v for k, v in os.environ.items() if not k.startswith("SENTINEL_") and k not in ("FFMPEG", "FFPROBE")}
    env.update(SENTINEL_DATA=str(scratch / "data"), PYTHONDONTWRITEBYTECODE="1", HIKRELAY_FFLOG="error")
    env.update(kw)
    return env


def run_child(mode, env, scratch):
    r = subprocess.run([sys.executable, str(HERE), "--child", mode], capture_output=True, text=True, env=env,
                       timeout=120, cwd=str(ROOT))
    line = [l for l in r.stdout.splitlines() if l.startswith("RESULT:")]
    if r.returncode != 0 or not line:
        return None, (r.stdout + r.stderr)[-500:]
    return json.loads(line[0][7:]), ""


def fake(path, body="exit 0\n"):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("#!/bin/sh\n" + body)
    path.chmod(0o755)


def main():
    scratch = Path(tempfile.mkdtemp(prefix="se-binpath-rt-"))
    try:
        # ---------------- A: whitespace rejected
        spdir = scratch / "sp ace-qx9" / "bin"
        fake(spdir / "ffm-secret")
        fake(scratch / "ok dir-qx9" / "ffmpeg-with sp-qx9")
        fake(scratch / "plain-qx9" / "ffm-tab\tqx9")
        fake(scratch / "plain-qx9" / "ffm-trail-qx9 ")
        fake(scratch / "plain-qx9" / "ffm-nl\nqx9")
        cases = {
            "space in directory": str(spdir / "ffm-secret"),
            "space in file name": str(scratch / "ok dir-qx9" / "ffmpeg-with sp-qx9"),
            "tab in name": str(scratch / "plain-qx9" / "ffm-tab\tqx9"),
            "trailing space": str(scratch / "plain-qx9" / "ffm-trail-qx9 "),
            "newline in name": str(scratch / "plain-qx9" / "ffm-nl\nqx9"),
        }
        for var in ("SENTINEL_FFMPEG", "SENTINEL_FFPROBE"):
            for label, val in cases.items():
                r = subprocess.run([sys.executable, "-c", "import sys; sys.path.insert(0, 'app'); import binpath"],
                                   capture_output=True, text=True, env=clean_env(scratch, **{var: val}),
                                   cwd=str(ROOT), timeout=60)
                out = r.stdout + r.stderr
                check(f"A {var} ({label}): exits non-zero, no traceback", r.returncode != 0 and "Traceback" not in out,
                      f"rc={r.returncode} {out[-160:]!r}")
                check(f"A {var} ({label}): message '{var} {MSG}'", f"{var} {MSG}" in out, out[-160:])
                check(f"A {var} ({label}): value not echoed", "qx9" not in out and "ffm-secret" not in out
                      and "sp ace" not in out, "value echoed")

        # ---------------- C: empty is unset, blank is rejected
        for var, tool in (("SENTINEL_FFMPEG", "ffmpeg"), ("SENTINEL_FFPROBE", "ffprobe")):
            res, err = run_child("values", clean_env(scratch, **{var: ""}), scratch)
            check(f'C {var}="" behaves as unset (bare names)', res and res["ffmpeg"] == "ffmpeg"
                  and res["ffprobe"] == "ffprobe", err or res)
            r = subprocess.run([sys.executable, "-c", "import sys; sys.path.insert(0, 'app'); import binpath"],
                               capture_output=True, text=True, env=clean_env(scratch, **{var: " "}),
                               cwd=str(ROOT), timeout=60)
            out = r.stdout + r.stderr
            check(f'C {var}=" ": exits non-zero with message, no traceback',
                  r.returncode != 0 and f"{var} {MSG}" in out and "Traceback" not in out, f"rc={r.returncode} {out[-160:]!r}")
        res, err = run_child("config", clean_env(scratch, SENTINEL_FFMPEG=""), scratch)
        check('C SENTINEL_FFMPEG="": render_config has no ffmpeg: block',
              res and res["config"].startswith(GOLDEN_CONFIG_HEAD) and "\nffmpeg:" not in res["config"], err)

        # ---------------- B: thumbnail errors never carry the binary path
        bad = scratch / "bin-qx9z" / "ffmpeg-failing"
        fake(bad, 'echo "boom" >&2\nexit 1\n')
        gone = scratch / "bin-qx9z" / "ffmpeg-vanishing"
        fake(gone)
        for mode, binp, label in (("thumb_fail", bad, "ffmpeg exits non-zero"), ("thumb_missing", gone, "binary is missing")):
            env = clean_env(scratch, SENTINEL_FFMPEG=str(binp))
            res, err = run_child(mode, env, scratch)
            msg = (res or {}).get("error")
            check(f"B thumbnails ({label}): produces an error", res is not None and msg is not None,
                  err or (res and res.get("returned")))
            check(f"B thumbnails ({label}): error message is non-empty", bool(msg and msg.strip()), repr(msg))
            full = (res or {}).get("error_repr", "") + (msg or "")
            check(f"B thumbnails ({label}): error does not contain the ffmpeg path",
                  res is not None and str(binp) not in full and binp.name not in full and "qx9z" not in full,
                  "path leaked: " + full[:160])
    finally:
        shutil.rmtree(scratch, ignore_errors=True)
    print(f"\n{sum(PASS)}/{len(PASS)} passed")
    sys.exit(0 if all(PASS) else 1)


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "--child":
        child(sys.argv[2])
    else:
        main()
