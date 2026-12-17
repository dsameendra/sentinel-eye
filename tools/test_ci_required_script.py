"""U-01 edge cases of mac/build/check-ci-required.sh and the CI step that runs it: every missing path is
reported, a last line without a newline is still read, a directory counts as present, and the step cannot be
made non-fatal. CI_REQUIRED_SCRIPT / CI_WORKFLOW override the files under test (used to prove mutation kills).

   .venv/bin/python3 tools/test_ci_required_script.py
"""
import os
import shutil
import subprocess
import sys
import tempfile

import yaml

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CI = os.environ.get("CI_WORKFLOW") or os.path.join(ROOT, ".github", "workflows", "ci.yml")
SCRIPT = os.environ.get("CI_REQUIRED_SCRIPT") or os.path.join(ROOT, "mac", "build", "check-ci-required.sh")

PASS = []


def check(name, ok, extra=""):
    PASS.append(bool(ok))
    print(("PASS " if ok else "FAIL ") + name + (f"  [{extra}]" if extra else ""))


def run(list_text, files=(), dirs=()):
    d = tempfile.mkdtemp(prefix="ci-req-")
    try:
        os.makedirs(os.path.join(d, "mac", "build"))
        shutil.copy(SCRIPT, os.path.join(d, "mac", "build", "check-ci-required.sh"))
        open(os.path.join(d, "mac", "build", "ci-required.txt"), "w").write(list_text)
        for f in files:
            os.makedirs(os.path.dirname(os.path.join(d, f)), exist_ok=True)
            open(os.path.join(d, f), "w").write("x")
        for x in dirs:
            os.makedirs(os.path.join(d, x))
        return subprocess.run(["bash", os.path.join(d, "mac", "build", "check-ci-required.sh")], cwd=d,
                              capture_output=True, text=True, timeout=30)
    finally:
        shutil.rmtree(d, ignore_errors=True)


r = run("mac/one.txt\nmac/two.txt\n")
check("two missing -> exit 1", r.returncode == 1, f"rc={r.returncode}")
check("two missing -> stderr names both", "mac/one.txt" in r.stderr and "mac/two.txt" in r.stderr, r.stderr.strip())

r = run("mac/present.txt\nmac/last-missing.txt", files=["mac/present.txt"])
check("no trailing newline, last line missing -> exit 1", r.returncode == 1, f"rc={r.returncode}")
check("no trailing newline -> names the last path", "mac/last-missing.txt" in r.stderr, r.stderr.strip())

r = run("mac/SentinelCore\n", dirs=["mac/SentinelCore"])
check("existing directory is not a regular file -> exit 1", r.returncode == 1, f"rc={r.returncode} {r.stderr.strip()}")

wf = yaml.safe_load(open(CI))
macos = next((j for j in wf["jobs"].values() if str(j.get("runs-on", "")).startswith("macos")), {})
step = next((s for s in macos.get("steps", []) if "check-ci-required.sh" in str(s.get("run", ""))), None)
check("guard step exists", step is not None)
check("guard step has no continue-on-error", step is not None and "continue-on-error" not in step)
check("macos job has no continue-on-error", "continue-on-error" not in macos)

print(f"{sum(PASS)}/{len(PASS)} passed")
sys.exit(0 if all(PASS) else 1)
