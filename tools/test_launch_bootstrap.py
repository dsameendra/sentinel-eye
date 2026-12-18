"""Checks for the launch.py bootstrap (PLAN U-19, SPEC 1.1, AC-128, R2 decision). Pure Python, portable, no recorder.

The Mac app starts every Python process as `python3.14 -I -B Resources/launch.py <script|module> <target> [args...]`.
`-I` drops the script directory and every PYTHON* variable, so launch.py (mac/SentinelEye/Resources/launch.py, a bundle
resource, not part of app/) puts `Resources/app` at sys.path[0], sets sys.argv to the arguments after the target and runs:
  module <name>        runpy.run_module(name, run_name="__main__")      (used for uvicorn)
  script <rel/path.py> runpy.run_path(Resources/<path>, "__main__")     (used for app/auth.py ..., guardian.py)
A script path is relative to Resources/ and is refused when it resolves outside it (absolute, "..", symlink out), when it is
missing, or when the mode is unknown: non-zero exit and ONE line on stderr, no traceback, no echo of the secret or of the
resolved path. The target's exit status and stdin pass through.

   .venv/bin/python3 tools/test_launch_bootstrap.py

A scratch bundle layout is built under /private/tmp/claude-501 (when present) from the real source-tree launch.py and a copy
of the real app/ directory; nothing is written to data/ or app/. auth.py is exercised with SENTINEL_DATA pointing at scratch.
"""
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

PASS = []


def check(name, ok, extra=""):
    PASS.append(bool(ok))
    print(("PASS " if ok else "FAIL ") + name + (f"  [{extra}]" if extra else ""), flush=True)


ROOT = Path(__file__).resolve().parent.parent
LAUNCH_SRC = ROOT / "mac" / "SentinelEye" / "Resources" / "launch.py"
PY = sys.executable
CANARY = "Zk3-canary-secret-0123456789abcdefghijklmno"


def finish():
    ok = sum(PASS)
    print(f"{ok}/{len(PASS)} passed")
    sys.exit(0 if ok == len(PASS) else 1)


check("mac/SentinelEye/Resources/launch.py exists", LAUNCH_SRC.is_file(), str(LAUNCH_SRC))
if not LAUNCH_SRC.is_file():
    finish()

base = "/private/tmp/claude-501"
SCR = Path(tempfile.mkdtemp(prefix="u19-launch-", dir=base if os.path.isdir(base) else None)).resolve()
try:
    RES = SCR / "Resources"
    APP = RES / "app"
    shutil.copytree(ROOT / "app", APP, ignore=shutil.ignore_patterns("__pycache__", "*.pyc"))
    shutil.copy(LAUNCH_SRC, RES / "launch.py")
    DATA = SCR / "data"
    DATA.mkdir()
    OUTSIDE = SCR / "outside-leakmarker"
    OUTSIDE.mkdir()
    (OUTSIDE / "evil.py").write_text("print('RAN-OUTSIDE')\n")
    (SCR / "outside2.py").write_text("print('RAN-OUTSIDE')\n")
    (APP / "flatimport.py").write_text(
        "import json, os, sys\n"
        "import appsecret, hwaccel                       # flat imports, as in hikrelay.py / auth.py\n"
        "from settings import DATA\n"
        "print(json.dumps({'path0': os.path.realpath(sys.path[0]), 'path': sys.path, 'argv1': sys.argv[1:],\n"
        "                  'mod': appsecret.__file__, 'data': str(DATA)}))\n")
    (APP / "exit7.py").write_text("import sys\nsys.exit(7)\n")
    (APP / "echo_stdin.py").write_text("import sys\nprint('GOT:' + sys.stdin.readline().rstrip('\\n'))\n")
    cwd = SCR / "cwd-with-shadow"
    cwd.mkdir()
    (cwd / "appsecret.py").write_text("raise SystemExit('SHADOW-FROM-CWD')\n")
    os.symlink(OUTSIDE / "evil.py", RES / "app" / "link_out.py")

    BASE_ENV = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "HOME": str(SCR), "TMPDIR": str(SCR),
                "SENTINEL_DATA": str(DATA)}

    def tree():
        return sorted(str(p.relative_to(SCR)) for p in SCR.rglob("*") if "cwd-with-shadow" not in str(p))

    def launch(*args, env=None, stdin=None, cwd_=None, interp_flags=("-I", "-B")):
        e = dict(BASE_ENV)
        e.update(env or {})
        return subprocess.run([PY, *interp_flags, str(RES / "launch.py"), *args], env=e, input=stdin, cwd=str(cwd_ or cwd),
                              capture_output=True, text=True, timeout=120)

    before = tree()

    # (a) control: without the bootstrap a bare -I run cannot import the flat modules
    c = subprocess.run([PY, "-I", "-B", str(APP / "flatimport.py")], env=BASE_ENV, cwd=str(cwd), capture_output=True, text=True)
    check("control: bare `-I -B app/flatimport.py` fails with ModuleNotFoundError", c.returncode != 0 and "ModuleNotFoundError" in c.stderr)

    # (a) flat imports through the bootstrap, relative script path, cwd holds a shadowing appsecret.py
    r = launch("script", "app/flatimport.py", "alpha", "--beta", "gamma delta")
    import json
    info = {}
    try:
        info = json.loads(r.stdout.strip().splitlines()[-1])
    except Exception:
        pass
    check("(a) script app/flatimport.py: flat imports (appsecret, hwaccel, settings) resolve, exit 0", r.returncode == 0 and bool(info), r.stderr.strip()[-200:])
    check("(a) sys.path[0] is Resources/app", info.get("path0") == os.path.realpath(APP), str(info.get("path0")))
    check("(a) the app module wins over a same-named file in the cwd", info.get("mod", "").endswith("app/appsecret.py") and "SHADOW" not in r.stdout + r.stderr)
    check("(f) sys.argv[1:] seen by the target equals the arguments after the target", info.get("argv1") == ["alpha", "--beta", "gamma delta"], str(info.get("argv1")))

    # (b) module mode
    m = launch("module", "uvicorn", "--version")
    check("(b) `module uvicorn --version` runs and prints the version", m.returncode == 0 and "uvicorn" in (m.stdout + m.stderr).lower(), (m.stdout + m.stderr).strip()[-120:])

    # (c) PYTHON* ignored
    r2 = launch("script", "app/flatimport.py", env={"PYTHONPATH": "/evil", "PYTHONHOME": "/evil-home", "PYTHONDONTWRITEBYTECODE": ""})
    try:
        info2 = json.loads(r2.stdout.strip().splitlines()[-1])
    except Exception:
        info2 = {}
    check("(c) PYTHONPATH/PYTHONHOME in the environment are ignored (no /evil on sys.path)",
          r2.returncode == 0 and bool(info2) and not any("/evil" in p for p in info2["path"]), r2.stderr.strip()[-150:])

    # exit status and stdin pass through
    e = launch("script", "app/exit7.py")
    check("target exit status passes through (7)", e.returncode == 7, str(e.returncode))
    s = launch("script", "app/echo_stdin.py", stdin="line-from-stdin\nsecond\n")
    check("target reads the caller's stdin", s.stdout.strip() == "GOT:line-from-stdin", s.stdout.strip() + s.stderr.strip()[-100:])

    # (e) refusals
    def refused(name, *args, forbid=()):
        x = launch(*args, env={"SENTINEL_APP_SECRET": CANARY})
        err = x.stderr.strip()
        lines = [l for l in err.splitlines() if l.strip()]
        good = (x.returncode != 0 and "Traceback" not in x.stderr and len(lines) == 1 and CANARY not in x.stdout + x.stderr
                and "RAN-OUTSIDE" not in x.stdout and str(SCR) not in x.stderr and not any(f in x.stderr for f in forbid))
        check(f"(e) refused: {name}: non-zero, one line, no traceback, no secret, no path leak", good, f"rc={x.returncode} stderr={err[:160]!r}")

    refused("absolute path outside Resources", "script", str(OUTSIDE / "evil.py"), forbid=("leakmarker",))
    refused("`..` escape", "script", "../outside2.py")
    refused("symlink pointing out of Resources", "script", "app/link_out.py", forbid=("leakmarker",))
    refused("missing script", "script", "app/does_not_exist.py")
    refused("unknown mode", "frobnicate", "app/flatimport.py")
    refused("no arguments at all")
    refused("mode without a target", "script")
    refused("nonexistent module", "module", "no_such_module_u19_xyz")

    # AC-128 R2: the real auth.py CLI runs through the bootstrap against a scratch data dir
    la = launch("script", "app/auth.py", "list-users")
    check("auth.py list-users through launch.py: exit 0 and the no-accounts line", la.returncode == 0 and "no accounts" in la.stdout, (la.stdout + la.stderr).strip()[-200:])
    ra = launch("script", "app/auth.py", "reset-password", "ghost", stdin="a-long-new-password\n")
    check("auth.py reset-password through launch.py: reaches the CLI (unknown user -> exit 1, message names the user)",
          ra.returncode == 1 and "No user named 'ghost'" in ra.stderr and "Traceback" not in ra.stderr, ra.stderr.strip()[-200:])
    ha = launch("script", "app/auth.py", "--help")
    check("auth.py --help through launch.py shows the CLI usage (sys.argv rewritten)", ha.returncode == 0 and "reset-password" in ha.stdout, (ha.stdout + ha.stderr).strip()[-150:])
    check("auth.py created no database under app/ (data goes to the scratch SENTINEL_DATA)", not list(APP.glob("*.db")))

    # (d) nothing written under the bundle
    after = tree()
    created = sorted(set(after) - set(before))
    bad = [p for p in created if p.startswith("Resources") and ("__pycache__" in p or p.endswith(".pyc"))]
    check("(d) no __pycache__/.pyc created anywhere under Resources/", not bad, str(bad[:5]))
    stray = [p for p in created if p.startswith("Resources")]
    check("(d) nothing at all was created under Resources/", not stray, str(stray[:5]))
finally:
    shutil.rmtree(SCR, ignore_errors=True)

finish()
