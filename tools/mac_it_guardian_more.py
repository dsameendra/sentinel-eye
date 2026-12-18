"""macOS-only review-finding checks for guardian.py (PLAN U-19, D-07), additional to tools/mac_it_guardian.py (frozen).

(3) The grace period applies to the whole group, not only to the direct child: the backend exits at once, but a grandchild that
    handles SIGTERM by sleeping 1 s, writing a "graceful" marker and exiting must receive TERM and finish within the grace
    period (marker exists) instead of being SIGKILLed immediately; a grandchild that ignores TERM is still KILLed afterwards.
(4) A backend command that does not exist: non-zero exit, exactly one stderr line starting "guardian: cannot start backend",
    no traceback, nothing left running.

   .venv/bin/python3 tools/mac_it_guardian_more.py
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
RES_SRC = ROOT / "mac" / "SentinelEye" / "Resources"
PY = sys.executable
base = "/private/tmp/claude-501"
SCR = Path(tempfile.mkdtemp(prefix="u19-guardian-more-", dir=base if os.path.isdir(base) else None)).resolve()
GROUPS = []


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
        time.sleep(0.1)
    return pred()


BACKEND = r'''
import json, os, subprocess, sys
out = sys.argv[1]
py = sys.executable
graceful = ("import signal,sys,time\n"
            "def h(*a):\n    time.sleep(1.0); open(%r,'w').write('graceful'); sys.exit(0)\n"
            "signal.signal(signal.SIGTERM, h)\nprint('ready', flush=True)\ntime.sleep(300)\n") % os.path.join(out, "graceful.marker")
stubborn = ("import signal,time\nsignal.signal(signal.SIGTERM, signal.SIG_IGN)\nprint('ready', flush=True)\ntime.sleep(300)\n")
gs = []
for code in (graceful, stubborn):
    p = subprocess.Popen([py, "-I", "-B", "-c", code], stdout=subprocess.PIPE, text=True)
    assert p.stdout.readline().strip() == "ready"
    gs.append(p.pid)
json.dump({"graceful": gs[0], "stubborn": gs[1]}, open(os.path.join(out, "pids.tmp"), "w"))
os.rename(os.path.join(out, "pids.tmp"), os.path.join(out, "pids.json"))
sys.exit(0)    # backend exits at once; its grandchildren are still running in the group
'''

try:
    have = (RES_SRC / "guardian.py").is_file() and (RES_SRC / "launch.py").is_file()
    check("Resources/guardian.py and launch.py exist", have)
    if have:
        RES = SCR / "Resources"
        (RES / "app").mkdir(parents=True)
        shutil.copy(RES_SRC / "guardian.py", RES / "guardian.py")
        shutil.copy(RES_SRC / "launch.py", RES / "launch.py")
        (SCR / "backend.py").write_text(BACKEND)
        env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "HOME": str(SCR)}

        def run_guardian(grace, cmd, hold_secs=None):
            r, w = os.pipe()          # this test is the "app"; the write end stays open
            p = subprocess.Popen([PY, "-I", "-B", str(RES / "launch.py"), "script", "guardian.py", str(os.getpid()),
                                  str(grace), "--", *cmd], stdin=r, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                 env=env, start_new_session=True, text=True)
            os.close(r)
            GROUPS.append(p.pid)
            return p, w

        # ------------------------------------------------------------ (3) grace for the whole group
        out = SCR / "grace"
        out.mkdir()
        t0 = time.time()
        p, w = run_guardian(5, [PY, "-I", "-B", str(SCR / "backend.py"), str(out)])
        up = wait_for(lambda: (out / "pids.json").exists(), 15)
        check("(3) backend tree started", up)
        if up:
            pids = json.loads((out / "pids.json").read_text())
            gone = wait_for(lambda: p.poll() is not None and not group_alive(p.pid) and not alive(pids["graceful"]) and not alive(pids["stubborn"]), 15)
            err = p.communicate(timeout=20)[1] if p.poll() is not None or gone else ""
            check("(3) whole group gone within 15 s", gone, f"{time.time() - t0:.1f}s")
            check("(3) the TERM-handling grandchild finished gracefully (marker written), not SIGKILLed at once",
                  (out / "graceful.marker").exists())
            check("(3) the TERM-ignoring grandchild was still killed", not alive(pids["stubborn"]))
            check("(3) reason reported as backend-exit", "guardian: backend-exit" in err, err[-150:].replace("\n", "|"))
        os.close(w)

        # ------------------------------------------------------------ (4) backend command that does not exist
        r, w = os.pipe()
        q = subprocess.Popen([PY, "-I", "-B", str(RES / "launch.py"), "script", "guardian.py", str(os.getpid()), "1", "--",
                              str(SCR / "no-such-backend-zz")], stdin=r, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                             env=env, start_new_session=True, text=True)
        os.close(r)
        GROUPS.append(q.pid)
        try:
            so, se = q.communicate(timeout=30)
        except subprocess.TimeoutExpired:
            q.kill()
            so, se = q.communicate()
            se = "TIMEOUT " + se
        os.close(w)
        lines = [l for l in se.splitlines() if l.startswith("guardian: cannot start backend")]
        check("(4) non-zero exit", q.returncode not in (0, None), f"rc={q.returncode}")
        check("(4) exactly one stderr line starting 'guardian: cannot start backend'", len(lines) == 1, repr(se[-200:]))
        check("(4) no traceback", "Traceback" not in se and "Traceback" not in so)
        check("(4) nothing left running", wait_for(lambda: q.poll() is not None and not group_alive(q.pid), 5))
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
