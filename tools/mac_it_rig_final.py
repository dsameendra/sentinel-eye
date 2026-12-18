"""macOS integration checks for test_rig.sh / rig_env.sh behaviour pinned after the final mutation run (docs/mac/PLAN.md U-02).
macOS only (rule 3).

   .venv/bin/python3 tools/mac_it_rig_final.py

stop: only WHOLE argv tokens count (`xuvicorn`, `server:appx`, `--portx` never match); a pid file whose process fails the argv or
start-time check spares that process AND its children; a verified process's descendants are killed; a verified process that
ignores SIGTERM is SIGKILLed after the grace; pid files are removed afterwards. start/stop: the recorded start time is the
C-locale `ps -o lstart`, whatever locale `start` runs under, and `stop` works under any locale (run on a scratch copy with fake
go2rtc/uvicorn/python stand-ins, so nothing real starts). RIG_DIR guards: an unmarked dir under /tmp is refused (only the exact
legacy path /tmp/sentinel-rig is exempt), $HOME and a symlink are refused. rig_env.sh: RIG_GO2RTC_WEBRTC_PORT is validated like
the others and a 20-digit port is refused.
Scratch dirs, ports 197xx, decoys started here, pkill/pgrep/killall shimmed. Ends with "N/N passed".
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
scratch = Path(tempfile.mkdtemp(prefix="rigfinal-", dir=str(base)))
procs = []
APP = "19781"
PORTS = {"RIG_APP_PORT": APP, "RIG_CAM_API_PORT": "19782", "RIG_CAM_RTSP_PORT": "19783", "RIG_CAM_WEBRTC_PORT": "19784",
         "RIG_GO2RTC_API_PORT": "19785", "RIG_GO2RTC_RTSP_PORT": "19786", "RIG_GO2RTC_WEBRTC_PORT": "19787"}
installed = set(subprocess.run(["locale", "-a"], capture_output=True, text=True).stdout.split())


def run(argv, env=None, cwd=None, timeout=120):
    e = {k: v for k, v in os.environ.items() if not k.startswith("LC_") and k != "LANG"}
    e.update(env or {})
    return subprocess.run(list(map(str, argv)), capture_output=True, text=True, env=e, cwd=str(cwd or scratch), timeout=timeout)


def alive_pid(pid):
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True


def c_lstart(pid):
    return subprocess.run(["ps", "-p", str(pid), "-o", "lstart="], capture_output=True, text=True,
                          env={**os.environ, "LC_ALL": "C"}).stdout.strip()


def wait_exit(proc, secs):
    """True when our own child has exited (poll() reaps it; kill -0 would still succeed on a zombie)."""
    try:
        proc.wait(secs)
        return True
    except subprocess.TimeoutExpired:
        return False


def wait_dead(pid, secs):
    end = time.time() + secs
    while time.time() < end:
        if not alive_pid(pid):
            return True
        time.sleep(0.1)
    return not alive_pid(pid)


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
    penv = {"PATH": f"{shim}:{os.environ.get('PATH', '')}", **PORTS}

    # decoy: spawns a child (pid written to $CHILD_PIDFILE), optionally ignores SIGTERM
    decoy = scratch / "decoy.py"
    decoy.write_text(
        "import os, signal, subprocess, sys, time\n"
        "if os.environ.get('IGNORE_TERM') == '1':\n    signal.signal(signal.SIGTERM, signal.SIG_IGN)\n"
        "c = subprocess.Popen(['/bin/sleep', '300'])\n"
        "open(os.environ['CHILD_PIDFILE'], 'w').write(str(c.pid))\n"
        "while True:\n    time.sleep(1)\n")
    seq = [0]

    def scenario(pidfile, argv_tail, record, ignore_term=False, stop_env=None):
        seq[0] += 1
        rd = scratch / f"rig{seq[0]}"
        rd.mkdir()
        (rd / ".sentinel-rig").write_text("")
        cpf = scratch / f"child{seq[0]}"
        env = {**os.environ, "CHILD_PIDFILE": str(cpf), "IGNORE_TERM": "1" if ignore_term else "0"}
        d = subprocess.Popen([sys.executable, str(decoy), *[a.replace("@RIG@", str(rd)) for a in argv_tail]], env=env,
                             stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
        procs.append(d)
        for _ in range(50):
            if cpf.is_file() and cpf.read_text().strip():
                break
            time.sleep(0.1)
        child = int(cpf.read_text())
        procs.append(type("P", (), {"pid": child, "kill": lambda s: os.kill(child, 9), "wait": lambda s, t=0: None})())
        time.sleep(0.5)
        (rd / pidfile).write_text(record(d.pid))
        t0 = time.time()
        run([sb, "stop"], env={**penv, "RIG_DIR": str(rd), **(stop_env or {})}, cwd=work)
        return d, child, rd, time.time() - t0

    good = lambda pid: f"{pid} {c_lstart(pid)}\n"
    stale = lambda pid: f"{pid} Mon Jan  1 00:00:00 2001\n"
    full = ["uvicorn", "server:app", "--port", APP]

    d, ch, rd, _ = scenario("app.pid", full, good)
    check("S5: a verified process is stopped", wait_exit(d, 8))
    check("S5: ...and so are its descendants", wait_dead(ch, 8))
    check("S8: pid files are removed after stop", not list(rd.glob("*.pid")))

    d, ch, rd, took = scenario("app.pid", full, good, ignore_term=True)
    check("S7: a verified process that ignores SIGTERM is SIGKILLed after the grace", wait_exit(d, 12))
    check("S7: ...and its child is gone too", wait_dead(ch, 12))
    check("S7: ...which took at least the grace period (it was not killed at once)", took >= 2.0)

    for label, tail in (("xuvicorn instead of uvicorn", ["xuvicorn", "server:app", "--port", APP]),
                        ("server:appx instead of server:app", ["uvicorn", "server:appx", "--port", APP]),
                        ("--portx instead of --port", ["uvicorn", "server:app", "--portx", APP])):
        d, ch, rd, _ = scenario("app.pid", tail, good)
        time.sleep(0.5)
        check(f"S2: a decoy with {label} (substring of a longer token) survives", d.poll() is None)
        check(f"S2: ...and so does its child", alive_pid(ch))
        check("S8: its pid file is still removed", not (rd / "app.pid").exists())

    d, ch, rd, _ = scenario("app.pid", ["uvicorn", "--port", APP], good)
    time.sleep(0.5)
    check("S4: a decoy failing the argv check (no server:app) survives with its child", d.poll() is None and alive_pid(ch))
    d, ch, rd, _ = scenario("app.pid", full, stale)
    time.sleep(0.5)
    check("S4b: a decoy failing the start-time check survives with its child", d.poll() is None and alive_pid(ch))

    # ---- start / stop under other locales, on a scratch copy with stand-ins (nothing real starts)
    def stand_ins(root):
        (root / "bin").mkdir(parents=True, exist_ok=True)
        g = root / "bin" / "go2rtc"
        g.write_text("#!/bin/sh\nsleep 300 &\nwait\n")
        g.chmod(0o755)
        (root / ".venv" / "bin").mkdir(parents=True, exist_ok=True)
        py = root / ".venv" / "bin" / "python"
        py.write_text("#!/bin/sh\ncat > /dev/null\n")
        py.chmod(0o755)
        uv = root / ".venv" / "bin" / "uvicorn"
        uv.write_text(f"#!{sys.executable}\nimport http.server, sys\n"
                      "port = int(sys.argv[sys.argv.index('--port') + 1])\n"
                      "class H(http.server.BaseHTTPRequestHandler):\n"
                      "    def do_GET(self):\n        self.send_response(200)\n        self.send_header('Content-Length', '2')\n"
                      "        self.end_headers()\n        self.wfile.write(b'ok')\n"
                      "    def log_message(self, *a): pass\n"
                      "http.server.ThreadingHTTPServer(('127.0.0.1', port), H).serve_forever()\n")
        uv.chmod(0o755)
        (root / "app").mkdir(exist_ok=True)

    def start_stop(label, start_env, stop_env):
        seq[0] += 1
        rootdir = scratch / f"copy{seq[0]}"
        (rootdir / "tools").mkdir(parents=True)
        for n in ("test_rig.sh", "rig_env.sh"):
            shutil.copy(T / n, rootdir / "tools" / n)
        stand_ins(rootdir)
        rd = scratch / f"startrig{seq[0]}"
        e = {**penv, "RIG_DIR": str(rd)}
        r = run([rootdir / "tools" / "test_rig.sh", "start"], env={**e, **start_env}, cwd=work, timeout=90)
        pf = {n: (rd / f"{n}.pid").read_text().strip() if (rd / f"{n}.pid").is_file() else "" for n in ("fake", "app")}
        pids = {}
        for n, line in pf.items():
            parts = line.split(" ", 1)
            pids[n] = int(parts[0]) if parts[0].isdigit() else 0
            check(f"{label}: {n}.pid records the C-locale start time of the process",
                  len(parts) == 2 and pids[n] > 0 and parts[1] == c_lstart(pids[n]) and parts[1].split()[0] in
                  ("Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"))
        run([rootdir / "tools" / "test_rig.sh", "stop"], env={**e, **stop_env}, cwd=work)
        for n in ("fake", "app"):
            check(f"{label}: stop stops the {n} process", pids[n] > 0 and wait_dead(pids[n], 10))
        check(f"{label}: stop removes the pid files", not list(rd.glob("*.pid")))
        for n in ("fake", "app"):
            if pids[n] > 0 and alive_pid(pids[n]):
                os.kill(pids[n], 9)

    if "de_DE.UTF-8" in installed:
        start_stop("K1 start under LC_ALL=de_DE.UTF-8, stop under LC_ALL=C", {"LC_ALL": "de_DE.UTF-8"}, {"LC_ALL": "C"})
        start_stop("K2 start under LC_ALL=C, stop under LC_ALL=de_DE.UTF-8", {"LC_ALL": "C"}, {"LC_ALL": "de_DE.UTF-8"})
    else:
        print("skipped: locale de_DE.UTF-8 is not installed (K1, K2)")

    # ---- RIG_DIR guards (dry run)
    def dry(rigdir, env_extra=None):
        return run([rig, "start"], env={"RIG_DRY_RUN": "1", "RIG_DIR": str(rigdir), **PORTS, **(env_extra or {})})

    tmpd = Path(tempfile.mkdtemp(prefix="rigunmarked-", dir="/tmp"))
    try:
        (tmpd / "precious").write_text("keep")
        r = dry(tmpd)
        check("N2: an unmarked directory under /tmp is refused (the legacy exemption is exactly /tmp/sentinel-rig)",
              r.returncode != 0 and (tmpd / "precious").is_file())
        r = dry(str(tmpd) + "/")
        check("N2: the same with a trailing slash", r.returncode != 0)
    finally:
        shutil.rmtree(tmpd, ignore_errors=True)
    legacy = Path("/tmp/sentinel-rig")
    if legacy.is_dir() and not (legacy / ".sentinel-rig").exists():
        check("N2b: the legacy /tmp/sentinel-rig without a marker is accepted", dry(legacy).returncode == 0)
    else:
        print("skipped: N2b needs an existing unmarked /tmp/sentinel-rig, and the script has no override for that exact path "
              "(creating or editing the shared legacy directory from a test is not allowed)")
    check("N2d: $HOME is refused", dry(os.path.expanduser("~")).returncode != 0)
    check("N2d: $HOME with a trailing slash is refused", dry(os.path.expanduser("~") + "/").returncode != 0)
    real = scratch / "realmarked"
    real.mkdir()
    (real / ".sentinel-rig").write_text("")
    link = scratch / "linkrig"
    link.symlink_to(real)
    r = dry(link)
    check("N2e: a symlink RIG_DIR is refused even when it points at a marked directory", r.returncode != 0
          and bool((r.stdout + r.stderr).strip()))
    check("N2e: ...and the target is untouched", (real / ".sentinel-rig").is_file())

    # ---- rig_env.sh
    for v in ("08007", "70000", "8007", "1984", "80", "0x1F40", "+8007"):
        r = dry(scratch / "fresh", {"RIG_GO2RTC_WEBRTC_PORT": v})
        check(f"R3f: RIG_GO2RTC_WEBRTC_PORT={v!r} is refused", r.returncode != 0 and bool((r.stdout + r.stderr).strip()))
    check("R3f: RIG_GO2RTC_WEBRTC_PORT=19799 is accepted", dry(scratch / "fresh", {"RIG_GO2RTC_WEBRTC_PORT": "19799"}).returncode == 0)
    for var in ("RIG_APP_PORT", "RIG_GO2RTC_API_PORT"):
        r = dry(scratch / "fresh", {var: "12345678901234567890"})
        check(f"R2c: a 20-digit {var} is refused with a message", r.returncode != 0 and bool((r.stdout + r.stderr).strip()))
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
