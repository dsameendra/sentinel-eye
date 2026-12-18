"""macOS-only integration test for the productised guardian (PLAN U-19, SPEC 1.1/1.6/SEC-e, D-07, AC-018, AC-105, AC-007).

The guardian (mac/SentinelEye/Resources/guardian.py) is the one process the app supervises. Launched as
`python -I -B Resources/launch.py script guardian.py APP_PID GRACE -- CMD...` as the leader of its own process group, with
stdin = the read end of a pipe whose write end the app holds, it runs CMD (the backend) in that group and tears the WHOLE
group down (TERM, grace, KILL) on: pipe EOF, the app pid exiting, SIGTERM/SIGINT/SIGHUP, or the backend exiting. It reports
the reason on stderr as `guardian: <reason>; ...` with reason one of pipe-eof, app-exit, signal, backend-exit.

Pinned interface (see the U-19 freeze notes):
  * argv: `APP_PID GRACE_SECONDS -- CMD [ARGS...]`; guardian.main(argv=None) reads sys.argv[1:] when argv is None.
  * guardian.build_child_env(environ) -> dict is pure (does not mutate its argument) and returns only allow-listed keys
    (SPEC 1.6) plus SENTINEL_APP_MODE=1; the child gets exactly that dict, stdin=/dev/null, no inherited fds above 2.
  * after the child is spawned the guardian removes SENTINEL_APP_SECRET from its own os.environ; teardown goes through
    os.killpg (the test hooks it to look at os.environ at teardown time).
  * `umask 077` before spawning the child.
The fake backend (tools below, written to a scratch dir) spawns grandchildren; the real backend is never started.

   .venv/bin/python3 tools/mac_it_guardian.py

Scratch dirs under /private/tmp/claude-501 only; never data/; never a recorder. Ends with an "N/N passed" line.
"""
import importlib.util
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
SECRET = "Zk3-canary-secret-0123456789abcdefghijklmno"   # 43 chars, grep-able canary
assert len(SECRET) == 43
WITHIN = 15.0

FAKE_BACKEND = r'''
import json, os, select, signal, subprocess, sys, time, fcntl
out, mode = sys.argv[1], sys.argv[2]
py = sys.executable
r, _, _ = select.select([0], [], [], 0)
stdin_eof = bool(r) and os.read(0, 1) == b""
fds = []
for fd in range(3, 256):
    try:
        fcntl.fcntl(fd, fcntl.F_GETFD)
        fds.append(fd)
    except OSError:
        pass
open(os.path.join(out, "created.txt"), "w").write("x")
os.mkdir(os.path.join(out, "created_dir"))
gc_sleep = subprocess.Popen(["/bin/sleep", "300"])
code = ("import signal,subprocess,sys,time\n"
        "signal.signal(signal.SIGTERM, signal.SIG_IGN)\n"
        "p = subprocess.Popen(['/bin/sleep','300'])\n"
        "sys.stdout.write(str(p.pid)+'\\n'); sys.stdout.flush()\n"
        "time.sleep(300)\n")
gc_stubborn = subprocess.Popen([py, "-I", "-B", "-c", code], stdout=subprocess.PIPE)
great = int(gc_stubborn.stdout.readline())
env = dict(os.environ)
json.dump(env, open(os.path.join(out, "env.json"), "w"))
tmp = os.path.join(out, "pids.tmp")
json.dump({"backend": os.getpid(), "grandchildren": [gc_sleep.pid, gc_stubborn.pid, great],
           "stdin_eof": stdin_eof, "extra_fds": fds}, open(tmp, "w"))
os.rename(tmp, os.path.join(out, "pids.json"))
if mode == "exit-soon":
    time.sleep(1.0)
    sys.exit(3)
time.sleep(300)
'''

FAKE_APP = r'''
import os, subprocess, sys
fd, errfile = int(sys.argv[1]), sys.argv[2]
cmd = [str(os.getpid()) if a == "APP_PID" else a for a in sys.argv[sys.argv.index("--") + 1:]]
g = subprocess.Popen(cmd, stdin=fd, stderr=open(errfile, "ab"), stdout=open(errfile + ".out", "ab"),
                     start_new_session=True, close_fds=True)
os.close(fd)
print("guardian", g.pid, flush=True)
rc = g.wait()
print("guardian-exit", rc, flush=True)
import time
time.sleep(300)
'''

DRIVER = r'''
import os, sys
res, marker = sys.argv[1], sys.argv[2]
sys.path.insert(0, res)
import guardian
real = os.killpg
def hooked(pgid, sig):
    if not os.path.exists(marker):
        open(marker, "w").write("secret_in_own_environ=%s\n" % ("SENTINEL_APP_SECRET" in os.environ))
    return real(pgid, sig)
os.killpg = hooked
guardian.main(sys.argv[3:])
'''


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


def group_alive(pgid):
    if not pgid or pgid <= 1:
        return False
    try:
        os.killpg(pgid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    return True


def wait_for(pred, timeout):
    end = time.time() + timeout
    while time.time() < end:
        if pred():
            return True
        time.sleep(0.1)
    return pred()


base = "/private/tmp/claude-501"
SCR = Path(tempfile.mkdtemp(prefix="u19-guardian-", dir=base if os.path.isdir(base) else None)).resolve()
RES = SCR / "Resources"
RES.mkdir()
(RES / "app").mkdir()
(SCR / "fake_backend.py").write_text(FAKE_BACKEND)
(SCR / "fake_app.py").write_text(FAKE_APP)
(SCR / "driver.py").write_text(DRIVER)
HAVE_SRC = (RES_SRC / "guardian.py").is_file() and (RES_SRC / "launch.py").is_file()
check("Resources/guardian.py and Resources/launch.py exist in the source tree", HAVE_SRC, str(RES_SRC))
if HAVE_SRC:
    shutil.copy(RES_SRC / "guardian.py", RES / "guardian.py")
    shutil.copy(RES_SRC / "launch.py", RES / "launch.py")

ALLOWED = ["SENTINEL_DATA", "SENTINEL_API_PORT", "SENTINEL_RTSP_PORT", "SENTINEL_WEBRTC_PORT", "SENTINEL_WEBRTC_BIND",
           "SENTINEL_FFMPEG", "SENTINEL_FFPROBE", "SENTINEL_GO2RTC", "SENTINEL_VERSION", "SENTINEL_APP_SECRET",
           "SENTINEL_APP_MODE", "PATH", "HOME", "TMPDIR", "LANG"]
GOOD_ENV = {
    "SENTINEL_DATA": str(SCR / "data"), "SENTINEL_API_PORT": "19984", "SENTINEL_RTSP_PORT": "19554",
    "SENTINEL_WEBRTC_PORT": "19555", "SENTINEL_WEBRTC_BIND": "127.0.0.1",
    "SENTINEL_FFMPEG": "/private/tmp/sp-free/ffmpeg", "SENTINEL_FFPROBE": "/private/tmp/sp-free/ffprobe",
    "SENTINEL_GO2RTC": str(RES / "bin" / "go2rtc"), "SENTINEL_VERSION": "9.9.9", "SENTINEL_APP_SECRET": SECRET,
    "SENTINEL_APP_MODE": "1", "PATH": str(RES / "bin"), "HOME": str(SCR), "TMPDIR": str(SCR), "LANG": "en_US.UTF-8",
}
JUNK_ENV = {
    "PYTHONPATH": "/evil", "PYTHONHOME": "/evil-home", "PYTHONDONTWRITEBYTECODE": "1", "TZ": "Asia/Colombo",
    "SENTINEL_ADMIN_PASSWORD": "pw-canary", "SENTINEL_ADMIN_USER": "root", "SENTINEL_HWACCEL": "cpu",
    "SENTINEL_HWACCEL_RESOLVED": "cpu", "HIKRELAY_FFLOG": "1", "SENTINEL_DATA_DIR": "/elsewhere", "DVR_PASS": "dvr-canary",
    "DVR_HOST": "10.0.0.2", "SENTINEL_MODE": "x", "SENTINEL_GPU": "1", "SOME_RANDOM_VAR": "keep-me-out",
}
STARTED_GROUPS = []
ALL_OUT = []   # captured outputs, grepped for the secret


def guardian_cmd(grace, app_pid_placeholder, backend_cmd):
    return [PY, "-I", "-B", str(RES / "launch.py"), "script", "guardian.py", app_pid_placeholder, str(grace), "--", *backend_cmd]


def run_scenario(name, trigger, mode="run", grace=1, env=None, driver=False):
    """Start fake app -> guardian -> fake backend tree, fire `trigger`, return a dict of observations."""
    out = SCR / name
    out.mkdir()
    errfile = out / "guardian.err"
    r, w = os.pipe()
    environ = env if env is not None else {**GOOD_ENV, **JUNK_ENV}
    backend = [PY, "-I", "-B", str(SCR / "fake_backend.py"), str(out), mode]
    holder = {}
    if driver:
        marker = out / "driver.marker"
        gcmd = [PY, "-I", "-B", str(SCR / "driver.py"), str(RES), str(marker), "APP_PID", str(grace), "--", *backend]
    else:
        gcmd = guardian_cmd(grace, "APP_PID", backend)
    app = subprocess.Popen([PY, "-I", "-B", str(SCR / "fake_app.py"), str(r), str(errfile), "--", *gcmd],
                           pass_fds=(r,), env=environ, stdout=subprocess.PIPE, text=True)
    os.close(r)
    line = app.stdout.readline().split()
    gpid = int(line[1]) if len(line) == 2 and line[0] == "guardian" else None
    holder["app"], holder["gpid"] = app, gpid
    if gpid:
        STARTED_GROUPS.append(gpid)
    pidfile = out / "pids.json"
    wait_for(lambda: pidfile.exists() or not gpid or not alive(gpid), 10)
    up = pidfile.exists()
    obs = {"started": up, "gpid": gpid, "out": out, "errfile": errfile}
    pids = json.loads(pidfile.read_text()) if up else {}
    obs["pids"] = pids
    if up:
        tree = [pids["backend"], *pids["grandchildren"]]
        obs["pgids"] = [os.getpgid(p) for p in tree]
        obs["leader"] = os.getpgid(gpid) == gpid
    if up:
        trigger(app, w, gpid, pids)
    obs["gone"] = wait_for(lambda: not group_alive(gpid) and not any(alive(p) for p in ([pids["backend"], *pids["grandchildren"]] if pids else [])), WITHIN)
    obs["guardian_dead"] = wait_for(lambda: not alive(gpid), 2) if gpid else False
    time.sleep(0.2)
    obs["stderr"] = errfile.read_text() if errfile.exists() else ""
    obs["stdout"] = (Path(str(errfile) + ".out").read_text() if Path(str(errfile) + ".out").exists() else "")
    obs["driver_marker"] = (out / "driver.marker").read_text() if (out / "driver.marker").exists() else None
    ALL_OUT.extend([obs["stderr"], obs["stdout"]])
    try:
        os.close(w)
    except OSError:
        pass
    for p in (app,):
        try:
            p.kill()
            p.wait(timeout=5)
        except Exception:
            pass
    return obs


def reason_ok(obs, reason):
    return f"guardian: {reason}" in obs["stderr"]


def tree_checks(label, obs, reason):
    check(f"{label}: guardian started the backend tree", obs["started"], obs["stderr"][-200:])
    if not obs["started"]:
        return
    check(f"{label}: guardian leads its own process group", obs.get("leader"))
    check(f"{label}: backend and all grandchildren are in the guardian's group",
          all(p == obs["gpid"] for p in obs["pgids"]), str(obs["pgids"]))
    check(f"{label}: whole group gone within {WITHIN:.0f} s", obs["gone"])
    check(f"{label}: guardian itself gone", obs["guardian_dead"])
    check(f"{label}: reason reported as '{reason}'", reason_ok(obs, reason), obs["stderr"][-200:].replace("\n", "|"))


def kill_group_cleanup():
    for g in STARTED_GROUPS:
        try:
            os.killpg(g, signal.SIGKILL)
        except (ProcessLookupError, PermissionError):
            pass


try:
    # ---------------------------------------------------------------- pure function (import the shipped module)
    if HAVE_SRC:
        spec = importlib.util.spec_from_file_location("guardian_under_test", RES / "guardian.py")
        gmod = importlib.util.module_from_spec(spec)
        try:
            spec.loader.exec_module(gmod)
            have_fn = hasattr(gmod, "build_child_env")
            check("guardian.py imports without side effects and has build_child_env", have_fn)
        except BaseException as e:   # noqa: BLE001
            gmod, have_fn = None, False
            check("guardian.py imports without side effects and has build_child_env", False, repr(e))
        if have_fn:
            before = {**GOOD_ENV, **JUNK_ENV}
            snap = dict(before)
            built = gmod.build_child_env(before)
            check("build_child_env does not mutate its argument", before == snap)
            check("build_child_env keeps only allow-listed keys (+ APP_MODE)", set(built) <= set(ALLOWED), str(sorted(set(built) - set(ALLOWED))))
            check("build_child_env drops PYTHON*, TZ, DVR_*, SENTINEL_HWACCEL*, ADMIN, unknown",
                  not any(k in built for k in JUNK_ENV))
            check("build_child_env passes every allow-listed value through unchanged",
                  all(built.get(k) == v for k, v in GOOD_ENV.items()))
            minimal = gmod.build_child_env({"PATH": "/x", "PYTHONPATH": "/evil"})
            check("build_child_env sets SENTINEL_APP_MODE=1 even when the app did not", minimal.get("SENTINEL_APP_MODE") == "1")
            check("build_child_env does not invent other keys", set(minimal) == {"PATH", "SENTINEL_APP_MODE"}, str(minimal))
            forced = gmod.build_child_env({"SENTINEL_APP_MODE": "0", "PATH": "/x"})
            check("build_child_env forces SENTINEL_APP_MODE to 1", forced.get("SENTINEL_APP_MODE") == "1")

    # ---------------------------------------------------------------- (a) pipe EOF
    def t_eof(app, w, gpid, pids):
        os.close(w)
    o = run_scenario("pipe_eof", t_eof)
    tree_checks("pipe EOF", o, "pipe-eof")
    if o["started"]:
        check("pipe EOF: child stdin is /dev/null (not the app pipe)", o["pids"].get("stdin_eof") is True)
        check("pipe EOF: child inherited no fds above 2", o["pids"].get("extra_fds") == [], str(o["pids"].get("extra_fds")))

    # ---------------------------------------------------------------- (b) app pid exits (write end still open elsewhere)
    def t_app(app, w, gpid, pids):
        app.kill()
        app.wait()
    o = run_scenario("app_exit", t_app)
    tree_checks("app exit", o, "app-exit")

    # ---------------------------------------------------------------- (c) signals
    for sname, sig in (("SIGTERM", signal.SIGTERM), ("SIGINT", signal.SIGINT), ("SIGHUP", signal.SIGHUP)):
        def t_sig(app, w, gpid, pids, sig=sig):
            os.kill(gpid, sig)
        o = run_scenario("sig_" + sname, t_sig)
        tree_checks(sname, o, "signal")

    # ---------------------------------------------------------------- (d) backend exits by itself
    o = run_scenario("backend_exit", lambda app, w, gpid, pids: None, mode="exit-soon")
    tree_checks("backend exit", o, "backend-exit")

    # ---------------------------------------------------------------- stubborn descendant: TERM ignored -> KILL after grace
    def t_stub(app, w, gpid, pids):
        os.close(w)
    t0 = time.time()
    o = run_scenario("stubborn", t_stub, grace=1)
    check("stubborn grandchild (ignores TERM) is killed after the grace period", o["gone"], f"{time.time() - t0:.1f}s total")

    # ---------------------------------------------------------------- umask 077 + env allow-list, as seen by the child
    def t_env(app, w, gpid, pids):
        pass
    o = run_scenario("env", lambda app, w, gpid, pids: os.close(w))
    if o["started"]:
        out = o["out"]
        f_mode = oct((out / "created.txt").stat().st_mode & 0o777)
        d_mode = oct((out / "created_dir").stat().st_mode & 0o777)
        check("umask 077: file created by the backend is 0600", f_mode == "0o600", f_mode)
        check("umask 077: directory created by the backend is 0700", d_mode == "0o700", d_mode)
        env = json.loads((out / "env.json").read_text())
        env = {k: v for k, v in env.items() if not k.startswith("__CF")}
        check("child env has only allow-listed keys", set(env) <= set(ALLOWED), str(sorted(set(env) - set(ALLOWED))))
        check("child env has none of PYTHON*, TZ, DVR_*, HWACCEL, ADMIN, unknown", not any(k in env for k in JUNK_ENV))
        check("child sees SENTINEL_APP_MODE=1", env.get("SENTINEL_APP_MODE") == "1")
        check("child sees SENTINEL_APP_SECRET (the backend pops it itself)", env.get("SENTINEL_APP_SECRET") == SECRET)
        check("child sees SENTINEL_FFMPEG unchanged", env.get("SENTINEL_FFMPEG") == GOOD_ENV["SENTINEL_FFMPEG"])
        check("child sees SENTINEL_FFPROBE unchanged", env.get("SENTINEL_FFPROBE") == GOOD_ENV["SENTINEL_FFPROBE"])
        check("child env values equal the app's for every allow-listed key", all(env.get(k) == v for k, v in GOOD_ENV.items()))
    else:
        check("env scenario produced a backend", False)

    # ---------------------------------------------------------------- APP_MODE added when the app forgot it
    no_mode = {k: v for k, v in GOOD_ENV.items() if k != "SENTINEL_APP_MODE"}
    o = run_scenario("env_nomode", lambda app, w, gpid, pids: os.close(w), env={**no_mode, **JUNK_ENV, "PATH": GOOD_ENV["PATH"]})
    if o["started"]:
        e2 = json.loads((o["out"] / "env.json").read_text())
        check("guardian sets SENTINEL_APP_MODE=1 for the child even if the app did not", e2.get("SENTINEL_APP_MODE") == "1")
    else:
        check("env_nomode scenario produced a backend", False)

    # ---------------------------------------------------------------- the guardian's own os.environ loses the secret
    o = run_scenario("secret_pop", lambda app, w, gpid, pids: os.close(w), driver=True)
    check("driver scenario started the backend", o["started"], o["stderr"][-300:])
    if o["started"]:
        check("guardian's own os.environ no longer has SENTINEL_APP_SECRET after start-up",
              o["driver_marker"] is not None and "secret_in_own_environ=False" in o["driver_marker"], str(o["driver_marker"]))
        e3 = json.loads((o["out"] / "env.json").read_text())
        check("...while the backend child still has it", e3.get("SENTINEL_APP_SECRET") == SECRET)

    # ---------------------------------------------------------------- guardian refuses to start with a dead / wrong app pid
    out = SCR / "deadapp"
    out.mkdir()
    dead = subprocess.Popen(["/usr/bin/true"])
    dead.wait()
    p = subprocess.run([PY, "-I", "-B", str(RES / "launch.py"), "script", "guardian.py", str(dead.pid), "1", "--",
                        PY, "-I", "-B", str(SCR / "fake_backend.py"), str(out), "run"],
                       env={**GOOD_ENV}, capture_output=True, text=True, timeout=30, stdin=subprocess.DEVNULL,
                       start_new_session=True)
    ALL_OUT.extend([p.stdout, p.stderr])
    check("dead app pid: guardian exits non-zero and starts no backend", HAVE_SRC and p.returncode != 0 and "guardian:" in p.stderr and not (out / "pids.json").exists(),
          f"rc={p.returncode} {p.stderr.strip()[-120:]}")

    # ---------------------------------------------------------------- secret never in any captured output
    check("the secret never appears in guardian stderr/stdout or the fake app's output",
          HAVE_SRC and not any(SECRET in s for s in ALL_OUT))
finally:
    kill_group_cleanup()
    time.sleep(0.5)
    leftover = subprocess.run(["/bin/ps", "-axo", "pid=,command="], capture_output=True, text=True).stdout
    mine = [l for l in leftover.splitlines() if str(SCR) in l and "ps -axo" not in l]
    check("nothing left running at the end", not mine, "; ".join(mine)[:300])
    shutil.rmtree(SCR, ignore_errors=True)

ok = sum(RESULTS)
print(f"{ok}/{len(RESULTS)} passed")
sys.exit(0 if ok == len(RESULTS) else 1)
