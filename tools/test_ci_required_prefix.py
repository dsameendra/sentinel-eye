"""U-01: a symlink into a sibling directory that merely shares the repo root's name as a prefix
(tmp/repo -> tmp/repo-evil) must be rejected by mac/build/check-ci-required.sh as outside the repo root.
CI_REQUIRED_SCRIPT overrides the script under test (used to prove mutation kills).

   .venv/bin/python3 tools/test_ci_required_prefix.py
"""
import os
import shutil
import subprocess
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SCRIPT = os.environ.get("CI_REQUIRED_SCRIPT") or os.path.join(ROOT, "mac", "build", "check-ci-required.sh")

PASS = []


def check(name, ok, extra=""):
    PASS.append(bool(ok))
    print(("PASS " if ok else "FAIL ") + name + (f"  [{extra}]" if extra else ""))


base = tempfile.mkdtemp(prefix="ci-prefix-")
try:
    repo = os.path.join(base, "repo")
    evil = os.path.join(base, "repo-evil")
    os.makedirs(os.path.join(repo, "mac", "build"))
    os.makedirs(evil)
    open(os.path.join(evil, "secret.txt"), "w").write("x")
    shutil.copy(SCRIPT, os.path.join(repo, "mac", "build", "check-ci-required.sh"))
    open(os.path.join(repo, "mac", "build", "ci-required.txt"), "w").write("link.txt\n")
    os.symlink("../repo-evil/secret.txt", os.path.join(repo, "link.txt"))
    r = subprocess.run(["bash", os.path.join(repo, "mac", "build", "check-ci-required.sh")], cwd=repo,
                       capture_output=True, text=True, timeout=30)
    check("symlink into sibling dir sharing the root-name prefix -> exit 1", r.returncode == 1, f"rc={r.returncode}")
    check("stderr names link.txt", "link.txt" in r.stderr, r.stderr.strip()[:80])
    check("stderr says outside", "outside" in r.stderr, r.stderr.strip()[:80])
finally:
    shutil.rmtree(base, ignore_errors=True)

print(f"\n{sum(PASS)}/{len(PASS)} passed")
raise SystemExit(0 if all(PASS) else 1)
