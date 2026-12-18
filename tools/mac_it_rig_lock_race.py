"""macOS integration check for the stale-lock takeover race in tools/rig_lock.sh (docs/mac/PLAN.md U-02, review finding).
macOS only by rule 3 (the lock helper's caller-pid semantics are checked with BSD tools).

   .venv/bin/python3 tools/mac_it_rig_lock_race.py

Interface pinned here: test-only env var RIG_LOCK_TEST_PAUSE_AFTER_STALE_READ=<seconds>; when set, `rig_lock.sh acquire`
sleeps that long right after it has read a DEAD pid from the lock and before it takes the lock over. Scenario: the lock
holds a dead pid; process A reads it and pauses; meanwhile process B takes the lock over and stays alive; when A resumes it
must NOT steal B's live lock: A exits 75, the lock's pid is still B's, B is still alive.
Each "process" is a bash wrapper (its pid is what the script records as the caller, $PPID). Scratch dirs only; never data/.
Ends with an "N/N passed" line (the macOS CI loop relies on it).
"""
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path

PASS = []


def check(name, ok):
    print(("PASS " if ok else "FAIL ") + name)
    PASS.append(bool(ok))


def finish():
    print(f"{sum(PASS)}/{len(PASS)} passed")
    sys.exit(0 if PASS and all(PASS) else 1)


if sys.platform != "darwin":
    print("SKIP: macOS only")
    print("0/0 passed")
    sys.exit(0)

ROOT = Path(__file__).resolve().parent.parent
LK = ROOT / "tools" / "rig_lock.sh"
scratch = Path(tempfile.mkdtemp(prefix="riglockrace-", dir="/private/tmp/claude-501"
                                if Path("/private/tmp/claude-501").is_dir() else "/private/tmp"))
wrappers = []

# The wrapper runs acquire, records its exit code in $1, then stays alive (so its pid is a live lock holder) for $2 s.
WRAP = '"$0" acquire; echo $? > "$1"; sleep "$2"'


def start(tag, extra_env, hold):
    rcf = scratch / f"{tag}.rc"
    env = {**os.environ, "SENTINEL_RIG_LOCK": str(scratch / "lock"), **extra_env}
    p = subprocess.Popen(["bash", "-c", WRAP, str(LK), str(rcf), str(hold)], env=env, cwd=str(ROOT),
                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
    wrappers.append(p)
    return p, rcf


def wait_rc(rcf, timeout):
    end = time.time() + timeout
    while time.time() < end:
        if rcf.is_file() and rcf.read_text().strip():
            return int(rcf.read_text().strip())
        time.sleep(0.05)
    return None


try:
    if not LK.is_file():
        check("tools/rig_lock.sh exists", False)
        finish()
    lock = scratch / "lock"
    dead = subprocess.Popen(["/usr/bin/true"])
    dead.wait()
    lock.mkdir()
    (lock / "pid").write_text(str(dead.pid) + "\n")

    pa, rca = start("A", {"RIG_LOCK_TEST_PAUSE_AFTER_STALE_READ": "4"}, 1)
    time.sleep(1.0)  # A has read the dead pid and is paused (if the hook is honoured)
    paused = rca.read_text().strip() == "" if rca.exists() else True
    check("hook honoured: A is still paused (has not finished) 1 s after starting", paused)
    pb, rcb = start("B", {}, 25)
    rb = wait_rc(rcb, 3)
    check("B takes over the stale lock while A is paused (exit 0)", rb == 0)
    check("lock records B's pid", (lock / "pid").is_file() and (lock / "pid").read_text().strip() == str(pb.pid))
    ra = wait_rc(rca, 10)
    check("A, on resuming, does not steal B's live lock: exit 75", ra == 75)
    check("lock pid is still B's after A resumed",
          (lock / "pid").is_file() and (lock / "pid").read_text().strip() == str(pb.pid))
    check("B is still alive and holds the lock", pb.poll() is None and lock.is_dir())
finally:
    for p in wrappers:
        try:
            os.killpg(p.pid, signal.SIGKILL)
        except OSError:
            pass
        p.wait()
    shutil.rmtree(scratch, ignore_errors=True)
finish()
