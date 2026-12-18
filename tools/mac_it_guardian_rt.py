"""macOS-only red-team checks for guardian.py (PLAN U-19, D-07).

A guardian whose stderr is a pipe with no reader (Python ignores SIGPIPE, so a write raises BrokenPipeError) must still tear
the whole group down: the reason line is best effort, the teardown is not.
  (1a) stderr pipe closed at the far end, then the stdin pipe is closed: backend and group dead within the grace period (+ slack).
  (1b) same with a nonexistent backend command: the guardian exits non-zero without hanging and leaves nothing running.

   .venv/bin/python3 tools/mac_it_guardian_rt.py
U19_RESOURCES=<dir> points at an alternative Resources/ (scratch mutants).
"""
import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path

if sys.platform != "darwin":
    print("SKIP: macOS only (kqueue)")
    sys.exit(0)

RESULTS = []


def check(name, ok, extra=""):
    RESULTS.append(bool(ok))
    print(("PASS " if ok else "FAIL ") + name + (f"  [{extra}]" if extra else ""), flush=True)


ROOT = Path(__file__).resolve().parent.parent
SRC = Path(os.environ.get("U19_RESOURCES") or ROOT / "mac" / "SentinelEye" / "Resources")
PY = sys.executable
base = "/private/tmp/claude-501"
SCR = Path(tempfile.mkdtemp(prefix="u19-guardian-rt-", dir=base if os.path.isdir(base) else None)).resolve()
GROUPS = []
GRACE = 3


def alive(pid):
    if pid <= 0:
        return False
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    return True


def group_alive(g):
    try:
        os.killpg(g, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    return True


def wait_for(pred, t):
    end = time.time() + t
    while time.time() < end:
        if pred():
            return True
        time.sleep(0.05)
    return pred()


BACKEND = r'''
import json, os, subprocess, sys, time
out = sys.argv[1]
gc = subprocess.Popen(["/bin/sleep", "300"])
json.dump({"pid": os.getpid(), "gc": gc.pid}, open(os.path.join(out, "info.tmp"), "w"))
os.rename(os.path.join(out, "info.tmp"), os.path.join(out, "info.json"))
time.sleep(300)
'''

try:
    have = (SRC / "guardian.py").is_file() and (SRC / "launch.py").is_file()
    check("guardian.py and launch.py exist", have)
    if have:
        RES = SCR / "Resources"
        (RES / "app").mkdir(parents=True)
        shutil.copy(SRC / "guardian.py", RES / "guardian.py")
        shutil.copy(SRC / "launch.py", RES / "launch.py")
        (SCR / "backend.py").write_text(BACKEND)
        env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "HOME": str(SCR)}

        def start(tag, cmd):
            out = SCR / tag
            out.mkdir()
            sr, sw = os.pipe()       # guardian's stdin
            er, ew = os.pipe()       # guardian's stderr
            os.close(er)             # nobody will ever read it: writes raise BrokenPipeError
            p = subprocess.Popen([PY, "-I", "-B", str(RES / "launch.py"), "script", "guardian.py", str(os.getpid()), str(GRACE), "--", *cmd],
                                 stdin=sr, stdout=subprocess.DEVNULL, stderr=ew, env=env, start_new_session=True)
            os.close(sr)
            os.close(ew)
            GROUPS.append(p.pid)
            return p, sw, out

        # ---- (1a) running backend, dead stderr, stdin closed
        p, w, out = start("a", [PY, "-I", "-B", str(SCR / "backend.py"), str(SCR / "a")])
        up = wait_for(lambda: (out / "info.json").exists(), 15)
        check("(1a) backend started", up)
        if up:
            info = json.loads((out / "info.json").read_text())
            t0 = time.time()
            os.close(w)
            gone = wait_for(lambda: p.poll() is not None and not group_alive(p.pid) and not alive(info["pid"]) and not alive(info["gc"]), GRACE + 12)
            check("(1a) with a dead stderr, closing stdin still kills the backend and its whole group", gone, f"{time.time() - t0:.1f}s")
            check("(1a) ...within the grace period plus 5 s", gone and time.time() - t0 < GRACE + 5, f"{time.time() - t0:.1f}s")
        else:
            os.close(w)

        # ---- (1b) nonexistent backend, dead stderr
        p, w, out = start("b", [str(SCR / "no-such-backend-zz")])
        try:
            rc = p.wait(timeout=20)
            hung = False
        except subprocess.TimeoutExpired:
            rc, hung = None, True
        check("(1b) nonexistent backend + dead stderr: guardian exits (no hang)", not hung)
        check("(1b) ...with a non-zero status", rc not in (0, None), f"rc={rc}")
        check("(1b) ...and nothing is left in its group", wait_for(lambda: not group_alive(p.pid), 5))
        os.close(w)
finally:
    for g in GROUPS:
        try:
            os.killpg(g, signal.SIGKILL)
        except (ProcessLookupError, PermissionError):
            pass
    time.sleep(0.3)
    ps = subprocess.run(["/bin/ps", "-axo", "pid=,command="], capture_output=True, text=True).stdout
    left = [l for l in ps.splitlines() if str(SCR) in l and "ps -axo" not in l]
    check("nothing from this test is left running", not left, "; ".join(left)[:200])
    shutil.rmtree(SCR, ignore_errors=True)

ok = sum(RESULTS)
print(f"{ok}/{len(RESULTS)} passed")
sys.exit(0 if ok == len(RESULTS) else 1)
