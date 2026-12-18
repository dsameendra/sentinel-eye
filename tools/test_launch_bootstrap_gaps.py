"""Gap tests found by mutation for launch.py and guardian.build_child_env (PLAN U-19). They pass on the current code.

   .venv/bin/python3 tools/test_launch_bootstrap_gaps.py

U19_RESOURCES=<dir> points the test at an alternative Resources/ (used to run it against scratch mutants).
Pure Python, portable; scratch dirs only.
"""
import importlib.util
import os
import re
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

# ---- (1) build_child_env: the allow-list is the literal of SPEC 1.6 (SENTINEL_APP_MODE is forced separately)
SPEC_16 = ("SENTINEL_DATA", "SENTINEL_API_PORT", "SENTINEL_RTSP_PORT", "SENTINEL_WEBRTC_PORT", "SENTINEL_WEBRTC_BIND",
           "SENTINEL_FFMPEG", "SENTINEL_FFPROBE", "SENTINEL_GO2RTC", "SENTINEL_VERSION", "SENTINEL_APP_SECRET",
           "PATH", "HOME", "TMPDIR", "LANG")
g = None
try:
    spec = importlib.util.spec_from_file_location("guardian_gaps", SRC / "guardian.py")
    g = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(g)
except BaseException as e:   # noqa: BLE001
    check("guardian.py imports", False, repr(e))
if g:
    check("ALLOWED_ENV equals the SPEC 1.6 tuple exactly", tuple(g.ALLOWED_ENV) == SPEC_16, str(g.ALLOWED_ENV))
    env_in = {k: "v-" + k for k in SPEC_16}
    env_in.update({"DVR_PASSWORD": "x", "USER": "u", "SHELL": "/bin/zsh", "SENTINEL_BOGUS": "1", "SENTINEL_APP_MODE_X": "1",
                   "SENTINEL_APP_MODE": "0", "PYTHONPATH": "/evil", "TZ": "UTC"})
    out = g.build_child_env(env_in)
    check("build_child_env yields exactly the allow-list plus SENTINEL_APP_MODE=1",
          set(out) == set(SPEC_16) | {"SENTINEL_APP_MODE"} and out["SENTINEL_APP_MODE"] == "1", str(sorted(set(out) ^ set(SPEC_16))))
    check("build_child_env copies each allow-listed value unchanged", all(out[k] == "v-" + k for k in SPEC_16))
    only = g.build_child_env({"USER": "u", "SENTINEL_BOGUS": "1"})
    check("build_child_env of a polluted environment with no allowed key is just APP_MODE=1", only == {"SENTINEL_APP_MODE": "1"}, str(only))

# ---- (2) launch.py
base = "/private/tmp/claude-501"
SCR = Path(tempfile.mkdtemp(prefix="u19-launch-gaps-", dir=base if os.path.isdir(base) else None)).resolve()
try:
    if not (SRC / "launch.py").is_file():
        check("launch.py exists", False)
    else:
        RES = SCR / "Resources"
        (RES / "app").mkdir(parents=True)
        shutil.copy(SRC / "launch.py", RES / "launch.py")
        for d in ("Resources-evil", "Resources2"):
            (SCR / d).mkdir()
            (SCR / d / "x.py").write_text("print('RAN-SIBLING')\n")
        (RES / "app" / "ok.py").write_text("print('OK-RAN')\n")
        (RES / "app" / "exit3mod.py").write_text("import sys\nsys.exit(3)\n")
        (RES / "app" / "zzpkg").mkdir()
        (RES / "app" / "zzpkg" / "__init__.py").write_text("raise RuntimeError('boom zz-detail')\n")
        (RES / "app" / "zzpkg" / "sub.py").write_text("print('SUB')\n")
        (RES / "app" / "helper_zz.py").write_text("X = 1\n")
        (RES / "app" / "importer_zz.py").write_text("import helper_zz\nprint('IMPORTED')\n")
        link = SCR / "reslink"
        os.symlink(RES, link)
        env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "HOME": str(SCR)}
        cwd = SCR / "cwd"
        cwd.mkdir()

        def launch(*a, flags=("-I", "-B"), entry=None):
            return subprocess.run([PY, *flags, str(entry or RES / "launch.py"), *a], env=env, cwd=str(cwd),
                                  capture_output=True, text=True, timeout=60)

        def refusal(name, x):
            lines = [l for l in x.stderr.splitlines() if l.strip()]
            check(f"refusal exit code is exactly 2: {name}", x.returncode == 2, f"rc={x.returncode}")
            check(f"refusal is one line starting 'launch: refused: ': {name}", len(lines) == 1 and lines[0].startswith("launch: refused: ")
                  and "Traceback" not in x.stderr, repr(x.stderr[:160]))

        for sib in ("Resources-evil", "Resources2"):
            x = launch("script", f"../{sib}/x.py")
            refusal(f"sibling directory {sib}", x)
            check(f"sibling {sib}/x.py did not run", "RAN-SIBLING" not in x.stdout)
        x = launch("script", "../Resources/app/ok.py")
        check("a `..` that stays inside Resources is allowed", x.returncode == 0 and "OK-RAN" in x.stdout, x.stderr[-100:])
        x = launch("script", "app/ok.py", entry=link / "launch.py")
        check("launching through a symlink to Resources still runs a legit script (realpath)", x.returncode == 0 and "OK-RAN" in x.stdout, x.stderr[-150:])
        x = launch("script", "../Resources-evil/x.py", entry=link / "launch.py")
        refusal("sibling via the symlinked launch.py", x)
        refusal("bogus mode", launch("bogus", "json"))
        refusal("empty script target", launch("script", ""))
        refusal("no arguments", launch())
        refusal("mode without target", launch("module"))
        refusal("script not found", launch("script", "app/nope.py"))
        x = launch("module", "zzpkg.sub")
        refusal("dotted module whose parent package raises RuntimeError on import", x)
        check("...and the exception text is not echoed", "zz-detail" not in x.stderr and "boom" not in x.stderr)
        refusal("module not found", launch("module", "no_such_mod_zz"))
        x = launch("module", "exit3mod")
        check("a module exiting 3 propagates exit status 3", x.returncode == 3, f"rc={x.returncode}")
        x = launch("module", "importer_zz", flags=("-I",))
        check("without -B the import still works", x.returncode == 0 and "IMPORTED" in x.stdout, x.stderr[-100:])
        pyc = [str(p.relative_to(SCR)) for p in SCR.rglob("*") if p.name == "__pycache__" or p.suffix == ".pyc"]
        check("running without -B writes no .pyc / __pycache__ (dont_write_bytecode set by launch.py)", not pyc, str(pyc[:4]))
finally:
    shutil.rmtree(SCR, ignore_errors=True)
ok = sum(PASS)
print(f"{ok}/{len(PASS)} passed")
sys.exit(0 if ok == len(PASS) else 1)
