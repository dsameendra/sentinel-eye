"""macOS integration checks for the stricter rig rules from the U-02 red-team recheck (docs/mac/PLAN.md U-02). macOS only (rule 3).

   .venv/bin/python3 tools/mac_it_rig_strict.py

Pinned:
 1. Every RIG_*_PORT must match ^[1-9][0-9]{0,4}$ and lie in 1024-65535, and must not be 8007, 1984, 8554 or 8555. Anything else
    ("08007", " 8007", "8007 ", "+8007", "0008554", "08555", "1984.0", "0x1F40", "80", "70000", ...) exits non-zero with a
    message, both for `RIG_DRY_RUN=1 test_rig.sh start` and when rig_env.sh is sourced. "18950" is accepted.
 2. `test_rig.sh stop` kills a recorded pid only when its argv contains the expected WHOLE tokens (app.pid: the tokens `--port`
    then <RIG_APP_PORT>; fake.pid: the token <RIG_DIR>/fake.yaml) AND its start time matches the one recorded in the pid file.
    PID FILE FORMAT PINNED HERE (the test-author's choice; the old format was the bare pid): a single line
        <pid> <start>
    where <start> is exactly what `ps -p <pid> -o lstart=` prints for that process (e.g. "Fri Dec 18 10:00:00 2026").
    A bare-pid file, or a start time that does not match the live process (pid reuse), is never killed.
Safety: decoys are processes started here, ports 189xx, scratch dirs only, pkill/pgrep/killall replaced by logging shims, `start`
only with RIG_DRY_RUN=1. Ends with "N/N passed".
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
T = ROOT / "tools"
base = Path("/private/tmp/claude-501") if Path("/private/tmp/claude-501").is_dir() else Path("/private/tmp")
scratch = Path(tempfile.mkdtemp(prefix="rigstrict-", dir=str(base)))
procs = []
APP, API, RTSP, WRTC = "18981", "18982", "18983", "18984"
PORTS = {"RIG_APP_PORT": APP, "RIG_CAM_API_PORT": API, "RIG_CAM_RTSP_PORT": RTSP, "RIG_CAM_WEBRTC_PORT": WRTC}


def run(argv, env=None, cwd=None, timeout=90):
    e = dict(os.environ)
    e.update(env or {})
    return subprocess.run(list(map(str, argv)), capture_output=True, text=True, env=e, cwd=str(cwd or scratch), timeout=timeout)


def alive(p):
    return p.poll() is None


def lstart(pid):
    return subprocess.run(["ps", "-p", str(pid), "-o", "lstart="], capture_output=True, text=True).stdout.strip()


try:
    rig = T / "test_rig.sh"
    if not rig.is_file() or "RIG_DRY_RUN" not in rig.read_text():
        check("tools/test_rig.sh supports RIG_DRY_RUN (nothing else is run)", False)
        finish()
    fresh = scratch / "fresh"

    # ---- 1. port parsing
    bad = ["08007", " 8007", "8007 ", "+8007", "0008554", "08555", "1984.0", "0x1F40", "80", "70000", "1023", "65536",
           "-1", "abc", "8007\n", "18 950"]
    for v in bad:
        r = run([rig, "start"], env={"RIG_DRY_RUN": "1", "RIG_DIR": str(fresh), **PORTS, "RIG_APP_PORT": v})
        check(f"RIG_APP_PORT={v!r} is refused by test_rig.sh (non-zero + message)", r.returncode != 0 and bool((r.stdout + r.stderr).strip()))
    for v in ("08007", "0x1F40", "70000", "1984.0"):
        r = run([rig, "start"], env={"RIG_DRY_RUN": "1", "RIG_DIR": str(fresh), **PORTS, "RIG_CAM_RTSP_PORT": v})
        check(f"RIG_CAM_RTSP_PORT={v!r} is refused by test_rig.sh", r.returncode != 0 and bool((r.stdout + r.stderr).strip()))
    for v in ("08007", " 8007", "8007 ", "+8007", "0x1F40", "80", "70000"):
        r = run(["bash", "-c", 'source "$0" || exit 97; echo reached', T / "rig_env.sh"], env={**PORTS, "RIG_APP_PORT": v})
        check(f"sourcing rig_env.sh with RIG_APP_PORT={v!r} fails with a message", r.returncode != 0 and "reached" not in r.stdout
              and bool((r.stdout + r.stderr).strip()))
    for v in ("18950", "1024", "65535"):
        r = run([rig, "start"], env={"RIG_DRY_RUN": "1", "RIG_DIR": str(fresh), **PORTS, "RIG_APP_PORT": v})
        check(f"RIG_APP_PORT={v!r} is accepted (dry run exits 0)", r.returncode == 0)
    r = run(["bash", "-c", 'source "$0" || exit 97; echo reached', T / "rig_env.sh"], env={**PORTS, "RIG_APP_PORT": "18950"})
    check("sourcing rig_env.sh with RIG_APP_PORT=18950 works", r.returncode == 0 and "reached" in r.stdout)

    # ---- 2. stop: whole tokens and start time
    sandbox = scratch / "sandbox"
    (sandbox / "tools").mkdir(parents=True)
    for n in ("test_rig.sh", "rig_lock.sh", "rig_env.sh", "fetch_go2rtc.sh"):
        if (T / n).is_file():
            shutil.copy(T / n, sandbox / "tools" / n)
    shim = scratch / "shim"
    shim.mkdir()
    for n in ("pkill", "pgrep", "killall"):
        f = shim / n
        f.write_text("#!/bin/sh\nexit 1\n")
        f.chmod(0o755)
    penv = {"PATH": f"{shim}:{os.environ.get('PATH', '')}", **PORTS}
    sb = sandbox / "tools" / "test_rig.sh"
    decoy = scratch / "decoy.py"
    decoy.write_text("import time\ntime.sleep(300)\n")
    work = scratch / "work"
    work.mkdir()
    seq = [0]

    def scenario(pidfile, argv_tail, record):
        """Start a decoy with `argv_tail`, write <rigdir>/<pidfile> by `record(pid)`, run stop; return (decoy, rigdir)."""
        seq[0] += 1
        rd = scratch / f"rig{seq[0]}"
        rd.mkdir()
        (rd / ".sentinel-rig").write_text("")
        d = subprocess.Popen([sys.executable, str(decoy), *[a.replace("@RIG@", str(rd)) for a in argv_tail]],
                             stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
        procs.append(d)
        time.sleep(0.8)
        (rd / pidfile).write_text(record(d.pid))
        run([sb, "stop"], env={**penv, "RIG_DIR": str(rd)}, cwd=work)
        time.sleep(0.8)
        return d, rd

    good = lambda pid: f"{pid} {lstart(pid)}\n"
    stale = lambda pid: f"{pid} Mon Jan  1 00:00:00 2001\n"

    d, _ = scenario("app.pid", ["uvicorn", "--app-dir", "app", "server:app", "--port", APP], good)
    check("control: a decoy matching every token with the right start time is stopped", not alive(d))
    d, _ = scenario("fake.pid", ["fakecam", "-config", "@RIG@/fake.yaml"], good)
    check("control: a decoy with the <RIG_DIR>/fake.yaml token and the right start time is stopped", not alive(d))

    d, _ = scenario("app.pid", ["uvicorn", "server:app", "--port", APP + "0"], good)
    check("a decoy with `--port <RIG_APP_PORT>0` (prefix of the token) in app.pid survives stop", alive(d))
    d, _ = scenario("fake.pid", ["fakecam", "-config", "x@RIG@/fake.yaml.bak"], good)
    check("a decoy whose argv has <RIG_DIR>/fake.yaml only inside a longer token (fake.pid) survives stop", alive(d))
    d, _ = scenario("fake.pid", ["fakecam", "-config", "@RIG@/fake.yaml.bak"], good)
    check("a decoy with <RIG_DIR>/fake.yaml as the prefix of a longer token survives stop", alive(d))
    d, _ = scenario("app.pid", ["uvicorn", "server:app", "--port", APP], stale)
    check("a decoy matching every token but with a non-matching recorded start time survives stop (pid reuse)", alive(d))
    d, _ = scenario("fake.pid", ["fakecam", "-config", "@RIG@/fake.yaml"], stale)
    check("the same for fake.pid with a non-matching recorded start time", alive(d))
    d, _ = scenario("app.pid", ["uvicorn", "server:app", "--port", APP], lambda pid: f"{pid}\n")
    check("a bare-pid file (no recorded start time) is never trusted: the decoy survives", alive(d))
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
