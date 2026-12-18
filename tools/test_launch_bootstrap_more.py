"""Review-finding checks for launch.py (PLAN U-19, AC-128), additional to tools/test_launch_bootstrap.py (frozen).

(1) `launch.py module <name>` finds modules that live in Resources/app (flat, like uvicorn --app-dir app).
(2) A dotted module whose parent package raises an arbitrary exception on import (RuntimeError, not ImportError) gives a
    non-zero exit and ONE stderr line with no traceback.

   .venv/bin/python3 tools/test_launch_bootstrap_more.py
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
SRC = ROOT / "mac" / "SentinelEye" / "Resources" / "launch.py"
PY = sys.executable
check("Resources/launch.py exists", SRC.is_file())
base = "/private/tmp/claude-501"
SCR = Path(tempfile.mkdtemp(prefix="u19-launch-more-", dir=base if os.path.isdir(base) else None)).resolve()
try:
    if SRC.is_file():
        RES = SCR / "Resources"
        APP = RES / "app"
        APP.mkdir(parents=True)
        shutil.copy(SRC, RES / "launch.py")
        (APP / "zzmod.py").write_text("import sys\nprint('ZZMOD-RAN', sys.argv[1:])\n")
        pkg = APP / "zzpkg"
        pkg.mkdir()
        (pkg / "__init__.py").write_text("raise RuntimeError('boom-from-init zz-secret-detail')\n")
        (pkg / "sub.py").write_text("print('SUB-RAN')\n")
        env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "HOME": str(SCR)}
        cwd = SCR / "elsewhere"
        cwd.mkdir()

        def launch(*a):
            return subprocess.run([PY, "-I", "-B", str(RES / "launch.py"), *a], env=env, cwd=str(cwd),
                                  capture_output=True, text=True, timeout=60)

        r = launch("module", "zzmod", "x", "y")
        check("(1) `module zzmod` (lives in Resources/app) runs: exit 0 and marker printed",
              r.returncode == 0 and "ZZMOD-RAN ['x', 'y']" in r.stdout, f"rc={r.returncode} {r.stderr.strip()[-150:]}")
        e = launch("module", "zzpkg.sub")
        lines = [l for l in e.stderr.splitlines() if l.strip()]
        check("(2) parent package raising RuntimeError: non-zero exit", e.returncode != 0 and "SUB-RAN" not in e.stdout, f"rc={e.returncode}")
        check("(2) exactly one stderr line", len(lines) == 1, repr(e.stderr[-200:]))
        check("(2) no traceback", "Traceback" not in e.stderr)
        check("(2) no leak of the scratch path", str(SCR) not in e.stderr)
finally:
    shutil.rmtree(SCR, ignore_errors=True)
ok = sum(PASS)
print(f"{ok}/{len(PASS)} passed")
sys.exit(0 if ok == len(PASS) else 1)
