"""Watchdog survival when the go2rtc binary vanishes (docs/mac/PLAN.md U-05 red-team finding, 2026-12-18).

If the go2rtc executable disappears after start (an app update replacing the bundle, a cleaner, a moved folder), the
spawn raises OSError (FileNotFoundError). The decision: `_watchdog` and `sync` catch OSError from the spawn, log it and
carry on, so that the watchdog thread stays alive and retries on its normal cycle, and `sync()` never raises. When the
binary is back, the watchdog starts go2rtc again.

   .venv/bin/python3 tools/test_go2rtc_watchdog.py

Scenario (child interpreter, real timing: the watchdog cycle is 3 s, so the run takes about 20 s): start with a valid
fake go2rtc script (it records each launch and then sleeps), rename it away, kill the child, wait two watchdog cycles,
call sync(), restore the script, wait for the next cycle. `up()` is stubbed to True (no HTTP). Scratch data dir only;
nothing touches data/ and no real go2rtc runs.
"""
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

PASS = []


def check(name, ok, extra=""):
    PASS.append(bool(ok))
    extra = " ".join(str(extra).split())[:300]
    print(("PASS " if ok else "FAIL ") + name + (f"  [{extra}]" if extra and not ok else ""))


HERE = Path(__file__).resolve()
ROOT = HERE.parent.parent
APP = ROOT / "app"


def launches(marker):
    return [l for l in marker.read_text().split() if l] if marker.exists() else []


def wait_for(cond, secs):
    end = time.time() + secs
    while time.time() < end:
        if cond():
            return True
        time.sleep(0.25)
    return cond()


def child(fake, marker):
    sys.path.insert(0, str(APP))
    import go2rtc
    from settings import Settings
    fake, marker = Path(fake), Path(marker)
    gone = fake.with_name(fake.name + ".gone")
    res = {}
    before = set(threading.enumerate())
    g = go2rtc.Go2rtc(lambda: Settings())
    g.up = lambda: True
    try:
        g.start()
        wd = [t for t in threading.enumerate() if t not in before]
        res["watchdog_threads"] = len(wd)
        wait_for(lambda: len(launches(marker)) >= 1, 5)
        res["launches_at_start"] = len(launches(marker))
        first = g.proc

        os.rename(fake, gone)               # the binary vanishes
        first.kill()                        # and the child dies with it
        first.wait()
        time.sleep(7.5)                     # two watchdog cycles of 3 s
        res["watchdog_alive_after_vanish"] = bool(wd) and all(t.is_alive() for t in wd)
        res["launches_while_gone"] = len(launches(marker))

        err = []

        def do_sync():
            try:
                g.sync()
            except BaseException as e:      # noqa: BLE001 - the point is that nothing escapes
                err.append(type(e).__name__)
        t = threading.Thread(target=do_sync, daemon=True)
        t.start()
        t.join(15)
        res["sync_returned"] = not t.is_alive()
        res["sync_raised"] = err[0] if err else None
        res["watchdog_alive_after_sync"] = bool(wd) and all(t.is_alive() for t in wd)

        os.rename(gone, fake)               # the binary is back
        res["respawned"] = wait_for(lambda: len(launches(marker)) > res["launches_at_start"], 9)
        res["running_after_restore"] = g.proc is not None and g.proc.poll() is None
        res["watchdog_alive_at_end"] = bool(wd) and all(t.is_alive() for t in wd)
    finally:
        g.stop()
    print("RESULT:" + json.dumps(res))


def main():
    scratch = Path(tempfile.mkdtemp(prefix="g2rwd-", dir="/private/tmp" if Path("/private/tmp").is_dir() else None))
    (scratch / "data").mkdir()
    fake = scratch / "fake" / "go2rtc-fake"
    marker = scratch / "launches.log"
    fake.parent.mkdir()
    # `exec sleep` so killing the recorded pid kills the whole fake; the marker line is one launch.
    fake.write_text(f'#!/bin/sh\necho $$ >> "{marker}"\nexec sleep 300\n')
    fake.chmod(0o755)
    env = {k: v for k, v in os.environ.items() if not k.startswith("SENTINEL_")}
    env.update(SENTINEL_DATA=str(scratch / "data"), SENTINEL_GO2RTC=str(fake), PYTHONDONTWRITEBYTECODE="1")
    try:
        r = subprocess.run([sys.executable, str(HERE), "--child", str(fake), str(marker)], capture_output=True,
                           text=True, env=env, timeout=90, cwd=str(ROOT))
        line = [l for l in r.stdout.splitlines() if l.startswith("RESULT:")]
        res = json.loads(line[0][7:]) if line else {}
        tail = (r.stdout + r.stderr)[-500:]
        check("scenario ran to the end", bool(line), tail)
        check("start: one launch of the fake and one watchdog thread",
              res.get("launches_at_start") == 1 and res.get("watchdog_threads") == 1, str(res))
        check("binary gone, child killed: watchdog thread still alive after two cycles",
              res.get("watchdog_alive_after_vanish") is True, tail)
        check("binary gone: no launch is possible (nothing started)", res.get("launches_while_gone") == 1, str(res))
        check("binary gone: sync() returns", res.get("sync_returned") is True, str(res))
        check("binary gone: sync() does not raise", res.get("sync_returned") is True and res.get("sync_raised") is None,
              str(res.get("sync_raised")))
        check("after sync() the watchdog thread is still alive", res.get("watchdog_alive_after_sync") is True, str(res))
        check("binary restored: the watchdog starts go2rtc again", res.get("respawned") is True, str(res))
        check("binary restored: the new child is running", res.get("running_after_restore") is True, str(res))
        check("watchdog thread alive at the end", res.get("watchdog_alive_at_end") is True, str(res))
    finally:
        shutil.rmtree(scratch, ignore_errors=True)
    print(f"{sum(PASS)}/{len(PASS)} passed")
    sys.exit(0 if all(PASS) else 1)


if __name__ == "__main__":
    if len(sys.argv) > 3 and sys.argv[1] == "--child":
        child(sys.argv[2], sys.argv[3])
    else:
        main()
