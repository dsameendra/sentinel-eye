"""macOS-only gap tests found by mutation for guardian.py (PLAN U-19, D-07). They pass on the current code.

   .venv/bin/python3 tools/mac_it_guardian_gaps.py

U19_RESOURCES=<dir> points the test at an alternative Resources/ (used to run it against scratch mutants).
The guardian is started through launch.py as in production, with this test as the "app" (its parent pid).
"""
import json
import os
import re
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
SCR = Path(tempfile.mkdtemp(prefix="u19-guardian-gaps-", dir=base if os.path.isdir(base) else None)).resolve()
GROUPS = []
REASON_RE = re.compile(r"^guardian: (pipe-eof|app-exit|signal|backend-exit); tearing down group (\d+)$")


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
import json, os, signal, sys, time
out, mode = sys.argv[1], sys.argv[2]
if mode == "slow":
    def hs(*a):
        time.sleep(1.0)
        open(os.path.join(out, "term.marker"), "w").write("slow-term")
        sys.exit(0)
    signal.signal(signal.SIGTERM, hs)
if mode in ("handler", "clean"):
    def h(*a):
        open(os.path.join(out, "term.marker"), "w").write("term")
        sys.exit(0)
    signal.signal(signal.SIGTERM, h)
    signal.signal(signal.SIGHUP, h)
    signal.signal(signal.SIGINT, h)
info = {"pid": os.getpid(), "ppid": os.getppid(), "pgid": os.getpgrp(),
        "term_default": signal.getsignal(signal.SIGTERM) == signal.SIG_DFL,
        "hup_default": signal.getsignal(signal.SIGHUP) == signal.SIG_DFL}
json.dump(info, open(os.path.join(out, "info.tmp"), "w"))
os.rename(os.path.join(out, "info.tmp"), os.path.join(out, "info.json"))
time.sleep(300)
'''

try:
    have = (SRC / "guardian.py").is_file() and (SRC / "launch.py").is_file()
    check("guardian.py and launch.py exist", have, str(SRC))
    if have:
        RES = SCR / "Resources"
        (RES / "app").mkdir(parents=True)
        shutil.copy(SRC / "guardian.py", RES / "guardian.py")
        shutil.copy(SRC / "launch.py", RES / "launch.py")
        (SCR / "backend.py").write_text(BACKEND)
        env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "HOME": str(SCR)}

        def start(tag, mode, grace, leader=True, app_pid=None, cmd=None):
            out = SCR / tag
            out.mkdir()
            r, w = os.pipe()
            errf = open(out / "err.txt", "w")
            c = cmd if cmd is not None else [PY, "-I", "-B", str(SCR / "backend.py"), str(out), mode]
            p = subprocess.Popen([PY, "-I", "-B", str(RES / "launch.py"), "script", "guardian.py",
                                  str(app_pid if app_pid is not None else os.getpid()), str(grace), "--", *c],
                                 stdin=r, stdout=subprocess.DEVNULL, stderr=errf, env=env, start_new_session=leader)
            os.close(r)
            errf.close()
            GROUPS.append(p.pid)
            info = None
            if wait_for(lambda: (out / "info.json").exists() or p.poll() is not None, 15) and (out / "info.json").exists():
                info = json.loads((out / "info.json").read_text())
            return p, w, out, info

        def finished(p, info, t=15):
            return wait_for(lambda: p.poll() is not None and not group_alive(p.pid) and not (info and alive(info["pid"])), t)

        def err(out):
            return (out / "err.txt").read_text()

        # ---- SIGHUP / SIGINT to the guardian pid only: graceful TERM reaches the backend, reason "signal"
        for nm, sig in (("SIGHUP", signal.SIGHUP), ("SIGINT", signal.SIGINT)):
            p, w, out, info = start("sig_" + nm, "handler", 5)
            check(f"{nm}: backend started", info is not None)
            if info:
                os.kill(p.pid, sig)
                gone = finished(p, info)
                check(f"{nm} to the guardian alone: whole group gone", gone)
                check(f"{nm}: backend received a graceful TERM (marker written)", (out / "term.marker").exists())
                check(f"{nm}: reason is 'signal'", "guardian: signal;" in err(out), err(out)[-120:])
            os.close(w)

        # ---- backend without a handler: default dispositions (SIG_IGN not inherited), dies well under the grace period
        p, w, out, info = start("plain", "plain", 10)
        check("plain backend started", info is not None)
        if info:
            check("backend sees SIGTERM and SIGHUP at SIG_DFL (the guardian's no-op handlers are not inherited as SIG_IGN)",
                  info["term_default"] and info["hup_default"], str(info))
            t0 = time.time()
            os.close(w)
            gone = finished(p, info, 8)
            dt = time.time() - t0
            check("backend with no TERM handler: whole group gone well under the 10 s grace", gone and dt < 5, f"{dt:.1f}s")
            lines = err(out).splitlines()
            m = REASON_RE.match(lines[0]) if lines else None
            check("reason line matches '^guardian: <reason>; tearing down group <pid>$'", bool(m), repr(lines[:1]))
            check("reason is pipe-eof and the group number is the guardian pid", bool(m) and m.group(1) == "pipe-eof" and int(m.group(2)) == p.pid)

        # ---- bytes on the pipe are not EOF
        p, w, out, info = start("bytes", "plain", 10)
        check("bytes scenario: backend started", info is not None)
        if info:
            os.write(w, b"hello, not eof\n")
            time.sleep(2.0)
            check("bytes written to the stdin pipe do not tear anything down (2 s later all alive)",
                  p.poll() is None and alive(info["pid"]) and "tearing down" not in err(out))
            os.close(w)
            check("EOF afterwards does tear it down", finished(p, info, 10))
            check("...with reason pipe-eof", "guardian: pipe-eof;" in err(out), err(out)[-100:])

        # ---- grace 10 + backend that exits cleanly on TERM -> guardian is gone in about 2 s, not 10
        p, w, out, info = start("quick", "clean", 10)
        check("quick scenario: backend started", info is not None)
        if info:
            t0 = time.time()
            os.close(w)
            ok = wait_for(lambda: p.poll() is not None, 8)
            dt = time.time() - t0
            check("grace 10, backend exits at once on TERM: guardian exits within ~2 s", ok and dt < 4, f"{dt:.1f}s")
            check("...and the group is empty", finished(p, info, 5))

        # ---- a backend that needs ~1 s to finish its TERM handler gets the grace period (the wait loop must not stop early)
        p, w, out, info = start("slow", "slow", 6)
        check("slow-term backend started", info is not None)
        if info:
            os.close(w)
            check("slow TERM handler completes inside the grace period (marker written)", finished(p, info, 15) and (out / "term.marker").exists())

        # ---- nonexistent backend: exactly one fixed line
        p, w, out, info = start("nobackend", "x", 1, cmd=[str(SCR / "no-such-backend-zz")])
        p.wait(timeout=30)
        os.close(w)
        check("nonexistent backend: stderr is exactly 'guardian: cannot start backend'", err(out) == "guardian: cannot start backend\n", repr(err(out)[:200]))
        check("nonexistent backend: non-zero exit", p.returncode not in (0, None), f"rc={p.returncode}")

        # ---- argument errors: one usage line, non-zero, no traceback
        def argcheck(name, args, exact):
            q = subprocess.run([PY, "-I", "-B", str(RES / "launch.py"), "script", "guardian.py", *args], env=env,
                               capture_output=True, text=True, timeout=30, stdin=subprocess.DEVNULL, start_new_session=True)
            lines = [l for l in q.stderr.splitlines() if l.strip()]
            check(f"{name}: non-zero, exactly one fixed 'guardian: ' line, no traceback",
                  q.returncode != 0 and len(lines) == 1 and lines[0] == exact and "Traceback" not in q.stderr,
                  f"rc={q.returncode} {q.stderr[:150]!r}")
        argcheck("`--` with no command", [str(os.getpid()), "1", "--"], "guardian: no command given")
        argcheck("non-integer app pid", ["abc", "1", "--", "/usr/bin/true"], "guardian: usage: APP_PID GRACE_SECONDS -- CMD [ARGS...]")
        argcheck("non-numeric grace", [str(os.getpid()), "soon", "--", "/usr/bin/true"], "guardian: usage: APP_PID GRACE_SECONDS -- CMD [ARGS...]")
        argcheck("no `--` separator", [str(os.getpid()), "1"], "guardian: usage: APP_PID GRACE_SECONDS -- CMD [ARGS...]")
        argcheck("no arguments", [], "guardian: usage: APP_PID GRACE_SECONDS -- CMD [ARGS...]")

        # ---- started from a non-leader (no new session): the guardian becomes its own group leader
        p, w, out, info = start("leader", "plain", 1, leader=False)
        check("non-leader scenario: backend started", info is not None)
        if info:
            check("guardian became a group leader (getpgid == pid, different from this test's group)",
                  os.getpgid(p.pid) == p.pid and p.pid != os.getpgrp(), f"pgid={os.getpgid(p.pid)} pid={p.pid}")
            check("backend is in the guardian's group", info["pgid"] == p.pid and info["ppid"] == p.pid, str(info))
            os.close(w)
            check("teardown works from there too", finished(p, info, 12))
finally:
    for gp in GROUPS:
        try:
            os.killpg(gp, signal.SIGKILL)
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
