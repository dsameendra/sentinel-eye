"""Thumbnail errors must not chain the ffmpeg path (docs/mac/SPEC.md H-1, AC-001; red-team decision B).

Companion to test_binpath_redteam.py, which only inspects str/repr. A chained exception (the CalledProcessError argv or
the FileNotFoundError filename) would still print the configured binary path in a full traceback, so for both failure
modes (non-zero exit, missing binary) the error from thumbnails._generate must have no path or unique dir marker in
"".join(traceback.format_exception(e)), __cause__ None and __suppress_context__ True.

   .venv/bin/python3 tools/test_binpath_chain.py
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
            import traceback
            extra["error"] = str(e)
            extra["tb"] = "".join(traceback.format_exception(e))
            extra["cause_none"] = e.__cause__ is None
            extra["suppress"] = e.__suppress_context__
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
    scratch = Path(tempfile.mkdtemp(prefix="se-binpath-ch-"))
    try:
        bad = scratch / "bin-chq7k" / "ffmpeg-failing"
        fake(bad, 'echo "boom" >&2\nexit 1\n')
        gone = scratch / "bin-chq7k" / "ffmpeg-vanishing"
        fake(gone)
        for mode, binp, label in (("thumb_fail", bad, "ffmpeg exits non-zero"), ("thumb_missing", gone, "binary is missing")):
            res, err = run_child(mode, clean_env(scratch, SENTINEL_FFMPEG=str(binp)), scratch)
            ok = res is not None and "tb" in res
            check(f"thumbnails ({label}): raises an error", ok, err or (res and res.get("returned")))
            tb = (res or {}).get("tb", "")
            check(f"thumbnails ({label}): traceback has no binary path or dir marker",
                  ok and str(binp) not in tb and binp.name not in tb and "chq7k" not in tb, tb[-300:])
            check(f"thumbnails ({label}): __cause__ is None", ok and res["cause_none"])
            check(f"thumbnails ({label}): __suppress_context__ is True", ok and res["suppress"])
    finally:
        shutil.rmtree(scratch, ignore_errors=True)
    print(f"\n{sum(PASS)}/{len(PASS)} passed")
    sys.exit(0 if all(PASS) else 1)


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "--child":
        child(sys.argv[2])
    else:
        main()
