"""macOS integration checks for the rig safety rules found by the U-02 red-team (docs/mac/PLAN.md U-02). macOS only (rule 3).

   .venv/bin/python3 tools/mac_it_rig_safety.py

Decisions pinned here:
 1. test_rig.sh start/stop only ever deletes a RIG_DIR holding a `.sentinel-rig` marker file. A directory that exists
    WITHOUT the marker is refused (non-zero exit, a message, files intact), except the legacy default /tmp/sentinel-rig.
    RIG_DIR "/", $HOME, or a relative path is refused. A directory that does not exist is allowed.
 2. rig_env.sh / test_rig.sh refuse the real-install ports 8007, 1984, 8554, 8555 for any RIG_* port (non-zero + message).
 3. `stop` kills only what the rig started, by pid files in RIG_DIR: a decoy `uvicorn ... --port <RIG_APP_PORT>` listener and
    a decoy `go2rtc -config <other dir>/go2rtc.yaml` that the rig did not start must survive; RIG_DIR=".*" matches nothing.
 4. rig_lock.sh: a live pid the user cannot signal (pid 1) is NOT taken over (acquire exits 75); `release` only removes the
    lock when its pid equals the caller's ($PPID), otherwise non-zero with the lock intact.
Safety of this test: start/stop that could delete or kill run only from COPIES of the scripts inside a scratch directory,
with pkill/pgrep/killall replaced by logging shims on PATH, ports 189xx only, decoys started here. `start` is only ever run
with RIG_DRY_RUN=1. Never the real install, never data/. Ends with an "N/N passed" line (the macOS CI loop relies on it).
"""
import os
import shutil
import signal
import socket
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
T = ROOT / "tools"
base = Path("/private/tmp/claude-501") if Path("/private/tmp/claude-501").is_dir() else Path("/private/tmp")
scratch = Path(tempfile.mkdtemp(prefix="rigsafety-", dir=str(base)))
procs = []
APP, API, RTSP, WRTC = "18981", "18982", "18983", "18984"
PORTS = {"RIG_APP_PORT": APP, "RIG_CAM_API_PORT": API, "RIG_CAM_RTSP_PORT": RTSP, "RIG_CAM_WEBRTC_PORT": WRTC}


def run(argv, env=None, cwd=None, timeout=60):
    e = dict(os.environ)
    e.update(env or {})
    return subprocess.run(list(map(str, argv)), capture_output=True, text=True, env=e, cwd=str(cwd or scratch), timeout=timeout)


def alive(p):
    return p.poll() is None


try:
    rig = T / "test_rig.sh"
    if not rig.is_file() or "RIG_DRY_RUN" not in rig.read_text():
        check("tools/test_rig.sh supports RIG_DRY_RUN (nothing else is run: it would start a real rig)", False)
        finish()

    def dry(rigdir, extra=None, cwd=None, sub="start"):
        return run([rig, sub], env={"RIG_DRY_RUN": "1", "RIG_DIR": str(rigdir), **PORTS, **(extra or {})}, cwd=cwd)

    # ---- 1. RIG_DIR safety (dry run, scratch dirs only)
    unmarked = scratch / "unmarked"
    unmarked.mkdir()
    (unmarked / "precious.txt").write_text("keep")
    r = dry(unmarked)
    check("existing RIG_DIR without .sentinel-rig is refused (non-zero)", r.returncode != 0)
    check("the refusal prints a message", bool((r.stdout + r.stderr).strip()) and r.returncode != 0)
    check("the unmarked directory and its file are left intact", (unmarked / "precious.txt").read_text() == "keep")
    marked = scratch / "marked"
    marked.mkdir()
    (marked / ".sentinel-rig").write_text("")
    check("a RIG_DIR holding the .sentinel-rig marker is accepted (0)", dry(marked).returncode == 0)
    check("a RIG_DIR that does not exist is accepted (0)", dry(scratch / "fresh").returncode == 0)
    check("the legacy default /tmp/sentinel-rig is accepted (0)", dry("/tmp/sentinel-rig").returncode == 0)
    for label, d in (("/", "/"), ("$HOME", os.path.expanduser("~")), ("a relative path", "relrig")):
        rr = dry(d)
        check(f"RIG_DIR={label} is refused (non-zero with a message)", rr.returncode != 0 and bool((rr.stdout + rr.stderr).strip()))

    # ---- 2. real-install ports refused
    for var in PORTS:
        for bad in ("8007", "1984", "8554", "8555"):
            rr = dry(scratch / "fresh", extra={var: bad})
            check(f"{var}={bad} (real install port) is refused by test_rig.sh", rr.returncode != 0 and bool((rr.stdout + rr.stderr).strip()))
    envsh = T / "rig_env.sh"
    for bad in ("8007", "1984", "8554", "8555"):
        rr = run(["bash", "-c", 'source "$0" || exit 97; echo reached', envsh], env={**PORTS, "RIG_APP_PORT": bad})
        check(f"sourcing rig_env.sh with RIG_APP_PORT={bad} fails with a message and does not continue",
              rr.returncode != 0 and "reached" not in rr.stdout and bool((rr.stdout + rr.stderr).strip()))
    rr = run(["bash", "-c", 'source "$0" || exit 97; echo reached', envsh], env=PORTS)
    check("sourcing rig_env.sh with 189xx ports works", rr.returncode == 0 and "reached" in rr.stdout)

    # ---- 3. stop kills only what the rig started (copies of the scripts, shimmed pkill/pgrep/killall)
    sandbox = scratch / "sandbox"
    (sandbox / "tools").mkdir(parents=True)
    for n in ("test_rig.sh", "rig_lock.sh", "rig_env.sh", "fetch_go2rtc.sh"):
        if (T / n).is_file():
            shutil.copy(T / n, sandbox / "tools" / n)
    shim = scratch / "shim"
    shim.mkdir()
    shimlog = scratch / "shim.log"
    for n in ("pkill", "pgrep", "killall"):
        f = shim / n
        f.write_text(f'#!/bin/sh\necho "{n} $*" >> "{shimlog}"\nexit 1\n')
        f.chmod(0o755)
    penv = {"PATH": f"{shim}:{os.environ.get('PATH', '')}", **PORTS}
    work = scratch / "work"
    work.mkdir()
    (work / ".canary").write_text("keep")
    (work / "visible").write_text("keep")

    decoys = scratch / "decoys"
    decoys.mkdir()
    (decoys / "other").mkdir()
    (decoys / "other" / "go2rtc.yaml").write_text("api:\n  listen: ':18999'\n")
    (decoys / "uv.py").write_text("import socket, sys, time\ns = socket.socket()\ns.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)\n"
                                  "s.bind(('127.0.0.1', int(sys.argv[-1])))\ns.listen(1)\ntime.sleep(300)\n")
    (decoys / "go2rtc").write_text("#!/usr/bin/env python3\nimport time\ntime.sleep(300)\n")
    (decoys / "go2rtc").chmod(0o755)
    uv = subprocess.Popen([sys.executable, str(decoys / "uv.py"), "uvicorn", "--app-dir", "app", "server:app", "--port", APP],
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
    g2 = subprocess.Popen([str(decoys / "go2rtc"), "-config", str(decoys / "other" / "go2rtc.yaml")],
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
    procs += [uv, g2]
    time.sleep(1.0)
    check("decoys are running before stop", alive(uv) and alive(g2))

    rigdir = scratch / "rigdir"
    rigdir.mkdir()
    (rigdir / ".sentinel-rig").write_text("")
    sb = sandbox / "tools" / "test_rig.sh"
    r = run([sb, "stop"], env={**penv, "RIG_DIR": str(rigdir)}, cwd=work, timeout=90)
    time.sleep(0.5)
    check("stop leaves the decoy `uvicorn ... --port <RIG_APP_PORT>` alive (not started by the rig)", alive(uv))
    check("stop leaves the decoy `go2rtc -config <other dir>/go2rtc.yaml` alive", alive(g2))
    log = shimlog.read_text() if shimlog.is_file() else ""
    check("stop does not kill by name pattern (no pkill/killall/pgrep calls)", log.strip() == "")

    # stop on an existing directory without the marker refuses and leaves it alone
    um2 = scratch / "unmarked2"
    um2.mkdir()
    (um2 / "precious.txt").write_text("keep")
    r = run([sb, "stop"], env={**penv, "RIG_DIR": str(um2)}, cwd=work, timeout=90)
    check("stop with an unmarked RIG_DIR refuses (non-zero)", r.returncode != 0)
    check("stop with an unmarked RIG_DIR leaves its files", (um2 / "precious.txt").is_file())

    # RIG_DIR=".*" must not match anything
    shimlog.write_text("")
    r = run([sb, "stop"], env={**penv, "RIG_DIR": ".*"}, cwd=work, timeout=90)
    time.sleep(0.5)
    log = shimlog.read_text()
    check('RIG_DIR=".*": no pkill/killall/pgrep pattern is built from it', ".*" not in log)
    check('RIG_DIR=".*": both decoys survive', alive(uv) and alive(g2))
    check('RIG_DIR=".*": files in the working directory (incl. dotfiles) are untouched',
          (work / ".canary").is_file() and (work / "visible").is_file())

    # ---- 4. rig_lock.sh ownership and unsignalable holders
    lk = T / "rig_lock.sh"
    lock = scratch / "lock"
    lenv = {"SENTINEL_RIG_LOCK": str(lock)}
    lock.mkdir()
    (lock / "pid").write_text("1\n")
    r = run([lk, "acquire"], env=lenv)
    check("a lock held by pid 1 (live, not signalable) is not taken over: acquire exits 75", r.returncode == 75)
    check("the lock still names pid 1", (lock / "pid").is_file() and (lock / "pid").read_text().strip() == "1")
    shutil.rmtree(lock)
    holder = subprocess.Popen(["/bin/sleep", "60"])
    procs.append(holder)
    lock.mkdir()
    (lock / "pid").write_text(f"{holder.pid}\n")
    r = run([lk, "release"], env=lenv)
    check("release by a caller that is not the holder exits non-zero", r.returncode != 0)
    check("that release leaves the lock intact", lock.is_dir() and (lock / "pid").read_text().strip() == str(holder.pid))
    lock.mkdir(exist_ok=True)
    (lock / "pid").write_text(f"{os.getpid()}\n")
    r = run([lk, "release"], env=lenv)
    check("release by the holder (caller pid) removes the lock", r.returncode == 0 and not lock.exists())
finally:
    for p in procs:
        try:
            os.killpg(p.pid, signal.SIGKILL)
        except OSError:
            try:
                p.kill()
            except OSError:
                pass
        try:
            p.wait(5)
        except Exception:
            pass
    shutil.rmtree(scratch, ignore_errors=True)
finish()
