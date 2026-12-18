"""Red-team checks for launch.py module mode (PLAN U-19, SPEC 1.1). Decision: `module <name>` runs only `uvicorn` and modules
that resolve to files under Resources/app; any other module (stdlib http.server, pdb, this, json, ...) is refused with exit 2,
one "launch: refused: ..." line and no traceback. Otherwise a bundle caller could run arbitrary stdlib entry points with the
backend's environment (the environment holds the app secret).

   .venv/bin/python3 tools/test_launch_bootstrap_rt.py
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
SRC = Path(os.environ.get("U19_RESOURCES") or ROOT / "mac" / "SentinelEye" / "Resources")
PY = sys.executable
base = "/private/tmp/claude-501"
SCR = Path(tempfile.mkdtemp(prefix="u19-launch-rt-", dir=base if os.path.isdir(base) else None)).resolve()
try:
    check("Resources/launch.py exists", (SRC / "launch.py").is_file())
    if (SRC / "launch.py").is_file():
        RES = SCR / "Resources"
        (RES / "app").mkdir(parents=True)
        shutil.copy(SRC / "launch.py", RES / "launch.py")
        (RES / "app" / "zzmod.py").write_text("print('ZZMOD-RAN')\n")
        env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "HOME": str(SCR), "SENTINEL_APP_SECRET": "Zk3-canary-secret-0123456789abcdefghijklmno"}

        def launch(*a):
            try:
                return subprocess.run([PY, "-I", "-B", str(RES / "launch.py"), *a], env=env, cwd=str(SCR), capture_output=True,
                                      text=True, timeout=10, stdin=subprocess.DEVNULL)
            except subprocess.TimeoutExpired as e:
                return subprocess.CompletedProcess(a, 124, "", "TIMEOUT (the module ran and kept running)")

        for mod in ("http.server", "pdb", "this", "json", "json.tool", "timeit", "code", "runpy", "os"):
            x = launch("module", mod)
            lines = [l for l in x.stderr.splitlines() if l.strip()]
            check(f"module {mod}: refused (exit 2, one 'launch: refused: ' line, no traceback, nothing of it ran)",
                  x.returncode == 2 and len(lines) == 1 and lines[0].startswith("launch: refused: ") and "Traceback" not in x.stderr
                  and "Zen of Python" not in x.stdout, f"rc={x.returncode} {x.stderr[:120]!r}")
        v = launch("module", "uvicorn", "--version")
        check("module uvicorn --version is allowed", v.returncode == 0 and "uvicorn" in (v.stdout + v.stderr).lower(), f"rc={v.returncode} {v.stderr[:100]!r}")
        a = launch("module", "zzmod")
        check("a module that lives in Resources/app is allowed", a.returncode == 0 and "ZZMOD-RAN" in a.stdout, a.stderr[:100])
finally:
    shutil.rmtree(SCR, ignore_errors=True)
ok = sum(PASS)
print(f"{ok}/{len(PASS)} passed")
sys.exit(0 if ok == len(PASS) else 1)
