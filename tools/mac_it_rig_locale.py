"""macOS integration check: `test_rig.sh stop` must not depend on the locale (U-02 final review). macOS only (rule 3).

   .venv/bin/python3 tools/mac_it_rig_locale.py

`ps -o lstart` prints the date in the caller's locale ("ven. 18 déc." under fr_FR, "Fr. 18 Dez." under de_DE, "Fri Dec 18" under C).
Pinned: the start time recorded in <RIG_DIR>/*.pid is the C-locale text (`LC_ALL=C ps -p PID -o lstart=`), and `stop` compares it
in the C locale whatever LC_ALL / LC_TIME / LANG it runs under, so a recorded decoy is stopped under every locale. (A pid file
written by `start` under another locale cannot be produced here without starting a real rig; `start` must use the same C-locale
call, which this test covers from the reading side.) Also: a marked RIG_DIR without any *.pid file makes `stop` print a line
containing "no pid files" and exit 0.
Scratch dirs, ports 189xx, decoys started here, pkill/pgrep/killall shimmed; never the real install. Ends with "N/N passed".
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
scratch = Path(tempfile.mkdtemp(prefix="riglocale-", dir=str(base)))
procs = []
APP = "18981"
PORTS = {"RIG_APP_PORT": APP, "RIG_CAM_API_PORT": "18982", "RIG_CAM_RTSP_PORT": "18983", "RIG_CAM_WEBRTC_PORT": "18984"}
installed = set(subprocess.run(["locale", "-a"], capture_output=True, text=True).stdout.split())


def run(argv, env=None, cwd=None, timeout=90):
    e = {k: v for k, v in os.environ.items() if not k.startswith("LC_") and k != "LANG"}
    e.update(env or {})
    return subprocess.run(list(map(str, argv)), capture_output=True, text=True, env=e, cwd=str(cwd or scratch), timeout=timeout)


def c_lstart(pid):
    return subprocess.run(["ps", "-p", str(pid), "-o", "lstart="], capture_output=True, text=True,
                          env={**os.environ, "LC_ALL": "C"}).stdout.strip()


try:
    rig = T / "test_rig.sh"
    if not rig.is_file() or "RIG_DRY_RUN" not in rig.read_text():
        check("tools/test_rig.sh supports RIG_DRY_RUN (nothing else is run)", False)
        finish()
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
    sb = sandbox / "tools" / "test_rig.sh"
    work = scratch / "work"
    work.mkdir()
    decoy = scratch / "decoy.py"
    decoy.write_text("import time\ntime.sleep(300)\n")
    penv = {"PATH": f"{shim}:{os.environ.get('PATH', '')}", **PORTS}
    seq = [0]

    def stop_under(locenv, label):
        seq[0] += 1
        rd = scratch / f"rig{seq[0]}"
        rd.mkdir()
        (rd / ".sentinel-rig").write_text("")
        d = subprocess.Popen([sys.executable, str(decoy), "uvicorn", "server:app", "--port", APP],
                             stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
        procs.append(d)
        time.sleep(0.8)
        (rd / "app.pid").write_text(f"{d.pid} {c_lstart(d.pid)}\n")
        run([sb, "stop"], env={**penv, "RIG_DIR": str(rd), **locenv}, cwd=work)
        time.sleep(0.8)
        check(f"a recorded decoy is stopped when `stop` runs under {label}", d.poll() is not None)

    stop_under({"LC_ALL": "C"}, "LC_ALL=C")
    for loc in ("fr_FR.UTF-8", "de_DE.UTF-8"):
        if loc not in installed:
            print(f"skipped: locale {loc} is not installed")
            continue
        stop_under({"LC_ALL": loc}, f"LC_ALL={loc}")
        stop_under({"LC_TIME": loc}, f"LC_TIME={loc}")
        stop_under({"LANG": loc}, f"LANG={loc}")

    # a marked directory without pid files
    rd = scratch / "emptyrig"
    rd.mkdir()
    (rd / ".sentinel-rig").write_text("")
    r = run([sb, "stop"], env={**penv, "RIG_DIR": str(rd)}, cwd=work)
    check('stop in a marked RIG_DIR with no *.pid files prints a line containing "no pid files"', "no pid files" in r.stdout + r.stderr)
    check("...and exits 0", r.returncode == 0)
    check("...and leaves the directory and its marker alone", (rd / ".sentinel-rig").is_file())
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
