"""Pins around export.app_version() that tools/test_export_version.py leaves open (U-06 mutation follow-up): the exact
`git describe` argv (run from a cwd that is not ROOT, so `-C` matters), every fallback to "unknown" (git exits
non-zero, prints nothing, hangs past the timeout, is missing, cannot be executed), the once-per-process cache,
"_" in the accepted alphabet, and the warning going to stderr (never stdout) for a bad value but not for an empty one.
Same style as test_export_version.py: scratch ROOT copy of app/, fake `git` first on PATH, one child per scenario.
SE_APP_SRC may point at another copy of app/ (used to prove these checks kill mutants).

   .venv/bin/python3 tools/test_export_version_more.py
"""
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

PASS = []
REPO = Path(__file__).resolve().parent.parent
SRC = Path(os.environ.get("SE_APP_SRC") or REPO / "app")
BASE = Path(tempfile.mkdtemp(prefix="se-version-more-"))
CANNED = "v9.9-3-gfake"
CHILD = r"""
import json, sys
sys.path.insert(0, sys.argv[1] + "/app")
import export
a = export.app_version()
b = export.app_version() if sys.argv[2] == "twice" else a
print("RESULT:" + json.dumps({"v": a, "v2": b, "root": str(export.ROOT)}))
"""
FAKE = """#!/bin/sh
{
  for a in "$@"; do echo "$a"; done
  echo "--END--"
} >> "$FAKE_LOG"
case "$FAKE_MODE" in
  fail) echo "$FAKE_CANNED"; exit 1 ;;
  empty) exit 0 ;;
  sleep) exec /bin/sleep 8 ;;
  *) echo "$FAKE_CANNED" ;;
esac
"""


def check(name, ok, extra=""):
    ok = bool(ok)
    PASS.append(ok)
    print(("PASS " if ok else "FAIL ") + name + (f"  [{extra}]" if extra else ""))


def run(tag, version=None, mode="ok", calls="once", git="fake", dotgit=True):
    root = BASE / tag
    shutil.copytree(SRC, root / "app", ignore=shutil.ignore_patterns("__pycache__"))
    if dotgit:
        (root / ".git").mkdir()
    other = BASE / (tag + "-cwd")
    other.mkdir()
    fake = BASE / (tag + "-bin")
    fake.mkdir()
    log = BASE / (tag + ".log")
    if git == "fake":
        (fake / "git").write_text(FAKE)
        (fake / "git").chmod(0o755)
    elif git == "noexec":
        (fake / "git").write_text("#!/bin/sh\necho x\n")
        (fake / "git").chmod(0o644)
    env = {"PATH": str(fake), "SENTINEL_DATA": str(BASE / (tag + "-data")), "HOME": str(BASE),
           "FAKE_LOG": str(log), "FAKE_MODE": mode, "FAKE_CANNED": CANNED}
    if version is not None:
        env["SENTINEL_VERSION"] = version
    t = time.monotonic()
    r = subprocess.run([sys.executable, "-c", CHILD, str(root), calls], env=env, cwd=str(other),
                       capture_output=True, text=True, timeout=120)
    el = time.monotonic() - t
    res, noise = None, []
    for line in r.stdout.splitlines():
        if line.startswith("RESULT:"):
            res = json.loads(line[7:])
        elif line.strip():
            noise.append(line)
    recs, cur = [], []
    for ln in (log.read_text().splitlines() if log.exists() else []):
        if ln == "--END--":
            recs.append(cur)
            cur = []
        else:
            cur.append(ln)
    if res is None:
        print("child failed:", r.stderr[-300:])
    return {"res": res or {}, "git": recs, "stdout_noise": noise, "stderr": r.stderr, "elapsed": el, "root": root}


# (1) exact argv, cwd != ROOT
o = run("argv")
root = o["res"].get("root", "")
check("argv: describe result returned", o["res"].get("v") == CANNED, o["res"])
check("argv: exactly one call with -C <ROOT> describe --always --dirty --tags",
      o["git"] == [["-C", root, "describe", "--always", "--dirty", "--tags"]], o["git"])
check("argv: -C names the scratch ROOT, not the cwd", root == str(o["root"].resolve()), root)

# (2) fallbacks
o = run("fail", mode="fail")
check("git exits non-zero (even with stdout) -> unknown", o["res"].get("v") == "unknown" and len(o["git"]) == 1, o["res"])
o = run("empty", mode="empty")
check("git prints nothing -> unknown", o["res"].get("v") == "unknown" and len(o["git"]) == 1, o["res"])
o = run("sleep", mode="sleep")
check("git hangs -> unknown", o["res"].get("v") == "unknown", o["res"])
check("git hangs -> returns within 6 s (timeout <= ~3 s)", o["elapsed"] < 6, round(o["elapsed"], 1))
o = run("missing", git="none")
check("git missing from PATH -> unknown", o["res"].get("v") == "unknown", o["res"])
o = run("noexec", git="noexec")
check("git not executable (OSError) -> unknown", o["res"].get("v") == "unknown", o["res"])

o = run("nodotgit", dotgit=False)
check("no .git -> unknown, git never run", o["res"].get("v") == "unknown" and not o["git"], o)

# (3) cache: two calls, one git
o = run("cache", calls="twice")
check("cache: both calls agree", o["res"].get("v") == CANNED and o["res"].get("v2") == CANNED, o["res"])
check("cache: git invoked once", len(o["git"]) == 1, len(o["git"]))
o = run("cache-set", version="2.0", calls="twice")
check("cache: set value stable across calls", o["res"].get("v") == "2.0" and o["res"].get("v2") == "2.0", o["res"])

# (4) underscore accepted
o = run("underscore", version="1.0_rc")
check("1.0_rc accepted verbatim, no git", o["res"].get("v") == "1.0_rc" and not o["git"], o["res"])

# (5) warning channel
o = run("warn-bad", version="x y")
check("invalid value: warning on stderr", o["stderr"].strip(), o["stderr"])
check("invalid value: nothing but RESULT on stdout", not o["stdout_noise"], o["stdout_noise"])
check("invalid value: stderr never prints the value", "x y" not in o["stderr"])
o = run("warn-empty", version="")
check("empty value: no warning anywhere", not o["stderr"].strip() and not o["stdout_noise"], (o["stderr"], o["stdout_noise"]))
check("empty value: falls back to git describe", o["res"].get("v") == CANNED, o["res"])

shutil.rmtree(BASE, ignore_errors=True)
print(f"\n{sum(PASS)}/{len(PASS)} passed")
sys.exit(0 if all(PASS) else 1)
