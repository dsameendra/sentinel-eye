"""U-01 / AC-901..AC-903: the CI workflow gains macapp and mac/** triggers and a macOS job, while main's
existing jobs stay byte-for-byte equivalent. Compares against a frozen copy of main's workflow
(tools/fixtures/ci_main_jobs.json) so a shallow CI clone without a `main` ref still works.

   .venv/bin/python3 tools/test_ci_workflow.py
"""
import difflib
import json
import os
import re
import sys

import yaml

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CI = os.path.join(ROOT, ".github", "workflows", "ci.yml")
FIXTURE = os.path.join(ROOT, "tools", "fixtures", "ci_main_jobs.json")
PINS = os.path.join(ROOT, "mac", "build", "pins.env")
NEW_BRANCHES = "    branches: [main, macapp, 'mac/**']"
OLD_BRANCHES = "    branches: [main]"

PASS = []


def check(name, ok, extra=""):
    PASS.append(bool(ok))
    print(("PASS " if ok else "FAIL ") + name + (f"  [{extra}]" if extra else ""))


def steps_text(job):
    return "\n".join(str(s.get("run", "")) for s in job.get("steps", []))


def main():
    text = open(CI).read()
    wf = yaml.safe_load(text)
    frozen = json.load(open(FIXTURE))
    on = wf.get("on", wf.get(True))  # PyYAML reads the bare key `on` as boolean True
    for ev in ("push", "pull_request"):
        br = (on or {}).get(ev, {}).get("branches", [])
        for b in ("main", "macapp", "mac/**"):
            check(f"{ev} branches include {b}", b in br, str(br))

    jobs = wf.get("jobs", {})
    for j in ("syntax-check", "tests"):
        check(f"job {j} equals main's", jobs.get(j) == frozen["jobs"][j])

    # Diff vs main: only the two trigger lines may change; everything else is an insertion.
    old = frozen["lines"]
    new = text.splitlines()
    ops = difflib.SequenceMatcher(None, old, new, autojunk=False).get_opcodes()
    changed, bad = 0, []
    for tag, i1, i2, j1, j2 in ops:
        if tag in ("equal", "insert"):
            continue
        if tag == "replace" and old[i1:i2] == [OLD_BRANCHES] and new[j1:j2] == [NEW_BRANCHES]:
            changed += 1
        else:
            bad.append((tag, old[i1:i2], new[j1:j2]))
    check("diff vs main: exactly two branches lines changed", changed == 2, f"changed={changed}")
    check("diff vs main: nothing else modified or deleted", not bad, str(bad)[:200])

    m = jobs.get("macos")
    check("job macos exists", isinstance(m, dict))
    m = m if isinstance(m, dict) else {"steps": []}
    runs_on = str(m.get("runs-on", ""))
    check("macos runs on a macOS label", runs_on.startswith("macos"), runs_on)
    uses = [s for s in m.get("steps", []) if str(s.get("uses", "")).startswith("actions/setup-python")]
    check("macos uses actions/setup-python 3.14",
          bool(uses) and str(uses[0].get("with", {}).get("python-version")) == "3.14")
    body = steps_text(m)
    check("macos installs requirements-dev.txt", "pip install" in body and "requirements-dev.txt" in body)
    check("macos verifies XcodeGen with shasum -a 256 -c", "shasum -a 256 -c" in body and "xcodegen" in body.lower())
    check("no brew install xcodegen anywhere", not re.search(r"brew\s+install[^\n]*xcodegen", text))
    check("macos prints xcodebuild -version", "xcodebuild -version" in body)
    check("macos prints swift --version", "swift --version" in body)
    guarded = [s for s in m.get("steps", []) if "hashFiles" in str(s.get("if", ""))]
    check("macos guards optional steps with hashFiles", len(guarded) >= 3, f"{len(guarded)} guarded")
    check("macos loops over tools/mac_it_*.py", "tools/mac_it_*.py" in body)
    check("macos runs swift test on SentinelCore", "swift test --package-path mac/SentinelCore" in body)

    # Pins file: version, checksum and URL for the XcodeGen archive.
    pins = {}
    if os.path.isfile(PINS):
        for line in open(PINS):
            k, sep, v = line.strip().partition("=")
            if sep and not k.startswith("#"):
                pins[k] = v.strip().strip("\"'")
    check("mac/build/pins.env exists", os.path.isfile(PINS))
    check("pins.env defines XCODEGEN_VERSION", bool(pins.get("XCODEGEN_VERSION")))
    check("pins.env XCODEGEN_SHA256 is 64 hex chars", re.fullmatch(r"[0-9a-fA-F]{64}", pins.get("XCODEGEN_SHA256", "")) is not None)
    check("pins.env XCODEGEN_URL is https", pins.get("XCODEGEN_URL", "").startswith("https://"))

    ok = all(PASS)
    print(f"\n{sum(PASS)}/{len(PASS)} passed")
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
