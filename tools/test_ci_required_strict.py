"""U-01 strict required-files checks (added after the red-team recheck): mac/build/check-ci-required.sh rejects
entries containing `..`, a leading `/` or `//`; entries must be regular files (a directory, or a symlink that
resolves outside the repo root, fails); a list with no entries fails ("no required paths listed"); the workflow
cancels in-progress runs only for pull requests; .github/CODEOWNERS owns /.github/ and /mac/build/.

   .venv/bin/python3 tools/test_ci_required_strict.py
"""
import os
import re
import shutil
import subprocess
import tempfile

import yaml

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CI = os.environ.get("CI_WORKFLOW") or os.path.join(ROOT, ".github", "workflows", "ci.yml")
SCRIPT = os.environ.get("CI_REQUIRED_SCRIPT") or os.path.join(ROOT, "mac", "build", "check-ci-required.sh")
CODEOWNERS = os.environ.get("CI_CODEOWNERS") or os.path.join(ROOT, ".github", "CODEOWNERS")

PASS = []


def check(name, ok, extra=""):
    PASS.append(bool(ok))
    print(("PASS " if ok else "FAIL ") + name + (f"  [{extra}]" if extra else ""))


def run(list_text, setup=None):
    """Run the guard in a scratch repo; `setup(root, outside)` builds files. `outside` is a sibling dir
    that is NOT inside the repo root and holds outside.txt (a real regular file)."""
    base = tempfile.mkdtemp(prefix="ci-strict-")
    try:
        root = os.path.join(base, "repo")
        outside = os.path.join(base, "outside")
        os.makedirs(os.path.join(root, "mac", "build"))
        os.makedirs(outside)
        open(os.path.join(outside, "outside.txt"), "w").write("x")
        shutil.copy(SCRIPT, os.path.join(root, "mac", "build", "check-ci-required.sh"))
        open(os.path.join(root, "mac", "build", "ci-required.txt"), "w").write(list_text)
        if setup:
            setup(root, outside)
        return subprocess.run(["bash", os.path.join(root, "mac", "build", "check-ci-required.sh")], cwd=root,
                              capture_output=True, text=True, timeout=30)
    finally:
        shutil.rmtree(base, ignore_errors=True)


def touch(root, rel):
    p = os.path.join(root, rel)
    os.makedirs(os.path.dirname(p), exist_ok=True)
    open(p, "w").write("x")


# --- no regression: regular files present -> exit 0
def s_ok(root, outside):
    touch(root, "mac/a.txt")
    touch(root, "tools/deep/b.py")
r = run("# c\nmac/a.txt\n\ntools/deep/b.py\n", s_ok)
check("regular files present -> exit 0", r.returncode == 0, f"rc={r.returncode} {r.stderr.strip()}")

def s_inlink(root, outside):
    touch(root, "mac/real.txt")
    os.symlink("real.txt", os.path.join(root, "mac", "link.txt"))
r = run("mac/link.txt\n", s_inlink)
check("symlink to a regular file inside the repo -> exit 0", r.returncode == 0, f"rc={r.returncode} {r.stderr.strip()}")

# --- (a) path-shape rejection (target files really exist, so only the shape can fail them)
def s_a(root, outside):
    touch(root, "mac/a.txt")
    touch(root, "mac/sub/a.txt")
for entry in ("mac/../mac/a.txt", "../outside/outside.txt", "mac/sub/../a.txt", "mac//a.txt", "//mac/a.txt"):
    r = run(entry + "\n", s_a)
    check(f"entry {entry!r} -> exit 1", r.returncode == 1, f"rc={r.returncode}")
    check(f"entry {entry!r} -> stderr names it", entry in r.stderr, r.stderr.strip()[:80])

base = tempfile.mkdtemp(prefix="ci-abs-")
try:
    absfile = os.path.join(base, "abs.txt")
    open(absfile, "w").write("x")
    # also plant the same path under the repo root so a naive "$root/$line" test would find it
    r = run(absfile + "\n", lambda root, outside: touch(root, absfile.lstrip("/")))
    check("absolute path to an existing file -> exit 1", r.returncode == 1, f"rc={r.returncode}")
    check("absolute path -> stderr names it", absfile in r.stderr, r.stderr.strip()[:80])
finally:
    shutil.rmtree(base, ignore_errors=True)

def s_a2(root, outside):
    touch(root, "mac/a.txt")
r = run("mac/a.txt\nmac/../mac/a.txt\n", s_a2)
check("one bad entry among good ones -> exit 1", r.returncode == 1, f"rc={r.returncode}")
check("good entry is not named", "mac/a.txt" not in r.stderr.replace("mac/../mac/a.txt", ""), r.stderr.strip()[:80])

# --- (b) regular files only
def s_dir(root, outside):
    os.makedirs(os.path.join(root, "mac", "SentinelCore"))
r = run("mac/SentinelCore\n", s_dir)
check("directory entry -> exit 1", r.returncode == 1, f"rc={r.returncode}")
check("directory entry -> stderr names it", "mac/SentinelCore" in r.stderr, r.stderr.strip()[:80])

def s_link_file(root, outside):
    os.symlink(os.path.join(outside, "outside.txt"), os.path.join(root, "mac", "evil.txt"))
r = run("mac/evil.txt\n", s_link_file)
check("symlink to a file outside the repo -> exit 1", r.returncode == 1, f"rc={r.returncode}")
check("outside symlink -> stderr names it", "mac/evil.txt" in r.stderr, r.stderr.strip()[:80])

def s_link_dir(root, outside):
    os.symlink(outside, os.path.join(root, "mac", "evildir"))
r = run("mac/evildir/outside.txt\n", s_link_dir)
check("file reached through a symlinked directory outside the repo -> exit 1", r.returncode == 1, f"rc={r.returncode}")
r = run("mac/evildir\n", s_link_dir)
check("symlink to a directory outside the repo -> exit 1", r.returncode == 1, f"rc={r.returncode}")

def s_dangling(root, outside):
    os.symlink("nowhere.txt", os.path.join(root, "mac", "dangling.txt"))
r = run("mac/dangling.txt\n", s_dangling)
check("dangling symlink -> exit 1", r.returncode == 1, f"rc={r.returncode}")

# --- (c) empty list
for label, text in (("empty file", ""), ("only newline", "\n"), ("comments/blank only", "# a\n\n   # b\n  \n")):
    r = run(text)
    check(f"list with zero entries ({label}) -> exit 1", r.returncode == 1, f"rc={r.returncode}")
    check(f"zero entries ({label}) -> stderr says 'no required paths listed'",
          "no required paths listed" in r.stderr, r.stderr.strip()[:80])

# --- (d) concurrency
wf = yaml.safe_load(open(CI))
jobs = wf.get("jobs", {})
macos = next((j for j in jobs.values() if str(j.get("runs-on", "")).startswith("macos")), {})
conc = macos.get("concurrency") or wf.get("concurrency")
check("concurrency.cancel-in-progress is the pull_request-only expression",
      isinstance(conc, dict) and conc.get("cancel-in-progress") == "${{ github.event_name == 'pull_request' }}",
      f"got {conc!r}")

# --- (e) CODEOWNERS
try:
    lines = [l.split() for l in open(CODEOWNERS).read().splitlines() if l.strip() and not l.lstrip().startswith("#")]
except OSError:
    lines = []
check(".github/CODEOWNERS exists", bool(lines), CODEOWNERS)
for pat in ("/.github/", "/mac/build/"):
    check(f"CODEOWNERS assigns {pat} to @dsameendra",
          any(l[0] == pat and "@dsameendra" in l[1:] for l in lines), f"lines={lines}")

print(f"\n{sum(PASS)}/{len(PASS)} passed")
raise SystemExit(0 if all(PASS) else 1)
