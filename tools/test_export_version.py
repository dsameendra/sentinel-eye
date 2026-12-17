"""Checks for export.app_version() (U-06, SPEC H-3 / AC-003): SENTINEL_VERSION supplies the manifest's app version,
and `git` is never run when ROOT/.git does not exist (on a clean Mac /usr/bin/git is the Command Line Tools installer
stub). No recorder; each scenario runs in a fresh child process because app_version() caches once per process.

The backend is copied into a scratch ROOT (ROOT = parent of app/), so the presence of ROOT/.git is controlled, and a
fake `git` first on PATH records every invocation (and prints a canned `describe`). SENTINEL_DATA is a scratch dir.

   .venv/bin/python3 tools/test_export_version.py
"""
import json
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

PASS = []
REPO = Path(__file__).resolve().parent.parent
BASE = Path(tempfile.mkdtemp(prefix="se-version-"))
GIT_DESCRIBE = "v9.9-3-gfake"
CHILD = r"""
import json, sys
sys.path.insert(0, sys.argv[1] + "/app")
import export
print("RESULT:" + json.dumps({"v": export.app_version(), "root": str(export.ROOT)}))
"""


def check(name, ok, extra=""):
    ok = bool(ok)
    PASS.append(ok)
    print(("PASS " if ok else "FAIL ") + name + (f"  [{extra}]" if extra else ""))


def scenario(tag, version, with_git_dir):
    """Run app_version() in a scratch ROOT. Returns (value, git_calls, other_output, root_ok)."""
    root = BASE / tag
    shutil.copytree(REPO / "app", root / "app", ignore=shutil.ignore_patterns("__pycache__"))
    if with_git_dir:
        (root / ".git").mkdir()
    fake = BASE / (tag + "-bin")
    fake.mkdir()
    log = BASE / (tag + "-gitcalls.log")
    marker = BASE / (tag + "-marker")
    g = fake / "git"
    g.write_text(f'#!/bin/sh\necho "$@" >> "{log}"\ntouch "{marker}"\necho "{GIT_DESCRIBE}"\n')
    g.chmod(0o755)
    env = {"PATH": f"{fake}:/usr/bin:/bin", "SENTINEL_DATA": str(BASE / (tag + "-data")), "HOME": str(BASE)}
    if version is not None:
        env["SENTINEL_VERSION"] = version
    r = subprocess.run([sys.executable, "-c", CHILD, str(root)], env=env, cwd=str(root), capture_output=True, text=True, timeout=60)
    res = None
    other = []
    for line in (r.stdout + "\n" + r.stderr).splitlines():
        if line.startswith("RESULT:"):
            res = json.loads(line[7:])
        elif line.strip():
            other.append(line)
    calls = log.read_text().splitlines() if log.exists() else []
    ok_root = bool(res) and Path(res["root"]).resolve() == root.resolve()
    if res is None:
        print("child failed:", (r.stderr or "")[-400:])
    return (res or {}).get("v"), calls, "\n".join(other), ok_root, marker.exists()


# --- SENTINEL_VERSION set: returned verbatim, git never spawned (with and without .git)
for git_dir in (False, True):
    v, calls, _, root_ok, mk = scenario(f"set-{git_dir}", "1.2.3", git_dir)
    check(f"set (.git={git_dir}): scratch ROOT in effect", root_ok)
    check(f"set (.git={git_dir}): app_version() == SENTINEL_VERSION", v == "1.2.3", v)
    check(f"set (.git={git_dir}): git never spawned", not calls and not mk, calls)

# --- accepted boundary values: [A-Za-z0-9._+-]{1,64}
for val in ("1", "1.2.3-rc.1+build.5", "A" * 64, "v1.9"):
    v, calls, _, _, _ = scenario("ok-" + str(len(val)), val, False)
    check(f"valid value accepted ({len(val)} chars)", v == val and not calls, v)

# --- unset with .git: today's behaviour (git describe)
v, calls, _, _, _ = scenario("unset-git", None, True)
check("unset + .git: value is the git describe output", v == GIT_DESCRIBE, v)
check("unset + .git: git describe invoked once", len(calls) == 1 and "describe" in calls[0], calls)

# --- unset, no .git: no git spawn at all, defined fallback "unknown"
v, calls, _, _, mk = scenario("unset-nogit", None, False)
check("unset + no .git: fallback is 'unknown'", v == "unknown", v)
check("unset + no .git: fake git never executed (no call log, no marker)", not calls and not mk, calls)

# --- invalid values: ignored with a warning that does not print the value; then behaves as unset
BAD = {"space": "x y", "len65": "A" * 65, "slash": "1.2/3", "newline": "1.2.3\n", "semicolon": "1;touch x",
       "unicode": "v\u00e9rsion", "empty": ""}
for tag, val in BAD.items():
    v, calls, out, _, mk = scenario("bad-nogit-" + tag, val, False)
    check(f"invalid {tag}, no .git: ignored -> 'unknown', git never run", v == "unknown" and not calls and not mk, v)
    if val.strip():
        check(f"invalid {tag}, no .git: a warning is emitted", bool(out.strip()), out)
        check(f"invalid {tag}, no .git: the warning never prints the value", val.strip() not in out and val not in out, out)
    v, calls, out, _, _ = scenario("bad-git-" + tag, val, True)
    check(f"invalid {tag}, .git present: falls back to git describe", v == GIT_DESCRIBE and len(calls) == 1, v)

shutil.rmtree(BASE, ignore_errors=True)
print(f"\n{sum(PASS)}/{len(PASS)} passed")
sys.exit(0 if all(PASS) else 1)
