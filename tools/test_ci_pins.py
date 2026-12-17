"""U-97 / AC-902 (amended), AC-903: every action in every job of .github/workflows/ci.yml is pinned to a full
commit SHA with its release tag in a trailing `# vX.Y.Z` comment, the tag matches the reviewed pin in
tools/fixtures/action_pins.json (resolved once via the GitHub API; this test is offline), and every checkout step
sets `persist-credentials: false`.

   .venv/bin/python3 tools/test_ci_pins.py
"""
import json
import os
import re
import sys

import yaml

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CI = os.path.join(ROOT, ".github", "workflows", "ci.yml")
PINS = os.path.join(ROOT, "tools", "fixtures", "action_pins.json")

USES_LINE = re.compile(r"^\s*-?\s*uses:\s*(?P<ref>\S+)(?P<rest>.*)$")
PINNED = re.compile(r"^(?P<repo>[\w.-]+/[\w./-]+)@(?P<sha>[0-9a-f]{40})$")
COMMENT_TAG = re.compile(r"^\s+#\s*(?P<tag>v\d+\.\d+\.\d+)\s*$")

PASS = []


def check(name, ok, extra=""):
    PASS.append(bool(ok))
    print(("PASS " if ok else "FAIL ") + name + (f"  [{extra}]" if extra else ""))


def main():
    text = open(CI).read()
    wf = yaml.safe_load(text)
    pins = {k: v for k, v in json.load(open(PINS)).items() if not k.startswith("_")}

    for repo, p in pins.items():
        check(f"fixture {repo}: sha is 40 lowercase hex", re.fullmatch(r"[0-9a-f]{40}", p.get("sha", "")) is not None)
        check(f"fixture {repo}: tag is vX.Y.Z", re.fullmatch(r"v\d+\.\d+\.\d+", p.get("tag", "")) is not None)

    # Text pass: the comment is invisible to the YAML parser.
    seen = 0
    for n, line in enumerate(text.splitlines(), 1):
        m = USES_LINE.match(line)
        if not m or line.lstrip().startswith("#"):
            continue
        seen += 1
        ref, rest = m["ref"], m["rest"]
        pm = PINNED.match(ref)
        check(f"line {n}: `{ref}` is pinned to a 40-hex SHA", pm is not None)
        cm = COMMENT_TAG.match(rest)
        check(f"line {n}: `{ref}` has a trailing '# vX.Y.Z' comment", cm is not None, rest.strip())
        if pm:
            pin = pins.get(pm["repo"])
            check(f"line {n}: {pm['repo']} is in action_pins.json", pin is not None)
            if pin:
                check(f"line {n}: {pm['repo']} SHA equals the reviewed pin", pm["sha"] == pin["sha"])
                check(f"line {n}: {pm['repo']} comment tag equals the pin's tag",
                      bool(cm) and cm["tag"] == pin["tag"], f"{cm['tag'] if cm else None} vs {pin['tag']}")
    check("workflow has uses: lines to check", seen >= 8, f"{seen} found")

    # Structural pass: every uses in every job, and every checkout's credentials.
    for jname, job in wf.get("jobs", {}).items():
        steps = job.get("steps", [])
        for i, s in enumerate(steps):
            u = str(s.get("uses", ""))
            if not u:
                continue
            check(f"{jname}[{i}] uses {u.split('@')[0]} pinned (no tag)", re.search(r"@[0-9a-f]{40}$", u) is not None)
            if u.startswith("actions/checkout@"):
                pc = (s.get("with") or {}).get("persist-credentials")
                check(f"{jname}[{i}] checkout sets persist-credentials: false", pc is False, repr(pc))
        check(f"{jname} has a checkout step", any(str(s.get("uses", "")).startswith("actions/checkout@") for s in steps))

    ok = all(PASS)
    print(f"\n{sum(PASS)}/{len(PASS)} passed")
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
