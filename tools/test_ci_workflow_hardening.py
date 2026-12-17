"""U-01 / AC-901..AC-903 hardening: the macOS CI job's hashFiles guards, failure propagation, pinned XcodeGen
install, step commands and token permissions. Complements tools/test_ci_workflow.py (frozen), which covers
triggers and main's jobs.

   .venv/bin/python3 tools/test_ci_workflow_hardening.py
"""
import os
import re
import sys

import yaml

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CI = os.path.join(ROOT, ".github", "workflows", "ci.yml")

PASS = []


def check(name, ok, extra=""):
    PASS.append(bool(ok))
    print(("PASS " if ok else "FAIL ") + name + (f"  [{extra}]" if extra else ""))


def find_step(steps, pred):
    for s in steps:
        if pred(str(s.get("run", ""))):
            return s
    return None


def main():
    text = open(CI).read()
    wf = yaml.safe_load(text)
    jobs = wf.get("jobs", {})
    job = next((j for j in jobs.values() if str(j.get("runs-on", "")).startswith("macos")), None)
    check("a macos job exists", job is not None)
    if job is None:
        return
    steps = job.get("steps", [])

    # 1. each conditional step is guarded by hashFiles of its own path
    guards = [
        ("fetch go2rtc", "fetch_go2rtc.sh", "tools/fetch_go2rtc.sh"),
        ("xcodegen generate", "xcodegen generate", "mac/project.yml"),
        ("swift test", "swift test", "mac/SentinelCore/Package.swift"),
        ("mac_it loop", "mac_it_", "tools/mac_it_*.py"),
    ]
    for label, needle, path in guards:
        s = find_step(steps, lambda r, n=needle: n in r)
        cond = str((s or {}).get("if", ""))
        ok = s is not None and re.search(r"hashFiles\(\s*'" + re.escape(path) + r"'\s*\)", cond) is not None
        check(f"{label} step has if: hashFiles('{path}')", ok, cond)

    # 2. mac_it loop propagates failure
    loop = find_step(steps, lambda r: "mac_it_" in r)
    run = str((loop or {}).get("run", ""))
    check("mac_it loop sets failed=1 on failure", re.search(r"else[^\n]*failed=1", run) is not None, run[:0])
    check("mac_it loop ends with exit $failed", run.rstrip().splitlines()[-1].strip() == "exit $failed" if run.strip() else False)
    check("mac_it loop has no || true / || :", re.search(r"\|\|\s*(true|:)(\s|;|$)", run) is None)
    check("mac_it loop initialises failed=0", re.search(r"^\s*failed=0\s*$", run, re.M) is not None)

    # 3. no secrets anywhere
    check("workflow has no secrets. reference", "secrets." not in text)

    # 4. pinned XcodeGen install
    xg = find_step(steps, lambda r: "XCODEGEN_URL" in r)
    r = str((xg or {}).get("run", ""))
    check("xcodegen step exists", xg is not None)
    check("xcodegen step: set -euo pipefail", "set -euo pipefail" in r)
    check("xcodegen step: curl -fsSL", "curl -fsSL" in r)
    check("xcodegen step: sources mac/build/pins.env", re.search(r"^\s*(\.|source)\s+mac/build/pins\.env\b", r, re.M) is not None)
    check('xcodegen step: uses "$XCODEGEN_URL"', '"$XCODEGEN_URL"' in r)
    check("xcodegen step: no hard-coded URL", re.search(r"https?://", r) is None)
    check('xcodegen step: checks "$XCODEGEN_SHA256" with shasum -a 256 -c',
          '"$XCODEGEN_SHA256' in r and "shasum -a 256 -c" in r)

    # 5. required step commands
    runs = [str(s.get("run", "")) for s in steps]
    check("a step runs tools/fetch_go2rtc.sh",
          any(re.search(r"^\s*(bash\s+)?tools/fetch_go2rtc\.sh\s*$", x, re.M) for x in runs))
    check("a step runs brew install ffmpeg", any(re.search(r"^\s*brew install ffmpeg\s*$", x, re.M) for x in runs))
    check("a step runs xcodegen generate --spec mac/project.yml",
          any(re.search(r"^\s*xcodegen generate --spec mac/project\.yml\s*$", x, re.M) for x in runs))

    # 6. least-privilege token
    check("top-level permissions == {contents: read}", wf.get("permissions") == {"contents": "read"}, str(wf.get("permissions")))
    check("no job defines its own permissions", all("permissions" not in j for j in jobs.values()))
    check("no permissions: write-all anywhere", "write-all" not in text)


if __name__ == "__main__":
    main()
    bad = PASS.count(False)
    print(f"\n{len(PASS) - bad}/{len(PASS)} passed")
    sys.exit(1 if bad else 0)
