"""U-01 red-team findings: fail-closed required paths, job limits, secret/trigger hygiene, SHA-pinned actions in
the macos job, XcodeGen download location and safe filename printing. Complements the frozen
tools/test_ci_workflow.py and tools/test_ci_workflow_hardening.py.

   .venv/bin/python3 tools/test_ci_workflow_redteam.py
"""
import os
import re
import shutil
import subprocess
import sys
import tempfile

import yaml

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CI = os.path.join(ROOT, ".github", "workflows", "ci.yml")
SCRIPT = os.path.join(ROOT, "mac", "build", "check-ci-required.sh")
LIST = os.path.join(ROOT, "mac", "build", "ci-required.txt")

PASS = []


def check(name, ok, extra=""):
    PASS.append(bool(ok))
    print(("PASS " if ok else "FAIL ") + name + (f"  [{extra}]" if extra else ""))


def workflow_on(wf):
    # PyYAML (YAML 1.1) parses the bare key `on` as boolean True.
    return wf.get("on", wf.get(True)) or {}


def hygiene_problems(text):
    """Secret / trigger problems in a workflow text (empty list = clean)."""
    problems = []
    if re.search(r"\bsecrets\b", text):
        problems.append("secrets")
    on = workflow_on(yaml.safe_load(text) or {})
    keys = set(on.keys()) if isinstance(on, dict) else {on} if isinstance(on, str) else set(on or [])
    if not keys <= {"push", "pull_request"}:
        problems.append("triggers:" + ",".join(sorted(map(str, keys - {"push", "pull_request"}))))
    if "id-token" in text:
        problems.append("id-token")
    return problems


def run_script(files_listed, present, list_text=None):
    """Run the guard in a scratch tree whose root holds mac/build/{script,ci-required.txt} and `present` files."""
    d = tempfile.mkdtemp(prefix="ci-required-")
    try:
        os.makedirs(os.path.join(d, "mac", "build"))
        shutil.copy(SCRIPT, os.path.join(d, "mac", "build", "check-ci-required.sh"))
        with open(os.path.join(d, "mac", "build", "ci-required.txt"), "w") as f:
            f.write(list_text if list_text is not None else "\n".join(files_listed) + "\n")
        for p in present:
            fp = os.path.join(d, p)
            os.makedirs(os.path.dirname(fp), exist_ok=True)
            open(fp, "w").write("x")
        r = subprocess.run(["bash", os.path.join(d, "mac", "build", "check-ci-required.sh")], cwd=d,
                           capture_output=True, text=True, timeout=30)
        return r
    finally:
        shutil.rmtree(d, ignore_errors=True)


def main():
    text = open(CI).read()
    wf = yaml.safe_load(text)
    jobs = wf.get("jobs", {})
    job = next((j for j in jobs.values() if str(j.get("runs-on", "")).startswith("macos")), None)
    check("a macos job exists", job is not None)
    if job is None:
        return
    steps = job.get("steps", [])

    # 1. fail-closed required paths
    check("mac/build/ci-required.txt exists", os.path.isfile(LIST))
    if os.path.isfile(LIST):
        entries = [l.strip() for l in open(LIST) if l.strip() and not l.strip().startswith("#")]
        check("ci-required.txt lists at least one path and all exist",
              entries and all(os.path.exists(os.path.join(ROOT, e)) for e in entries))
    check("steps[0] is checkout", bool(steps) and str(steps[0].get("uses", "")).startswith("actions/checkout@"))
    s1 = steps[1] if len(steps) > 1 else {}
    check("first step after checkout runs mac/build/check-ci-required.sh",
          "mac/build/check-ci-required.sh" in str(s1.get("run", "")))
    check("that step has no if: guard",
          "mac/build/check-ci-required.sh" in str(s1.get("run", "")) and "if" not in s1)
    script_ok = os.path.isfile(SCRIPT)
    check("check-ci-required.sh exists", script_ok)
    if script_ok:
        check("script is set -euo pipefail", re.search(r"^\s*set\s+-euo\s+pipefail\b", open(SCRIPT).read(), re.M))
        r = run_script(["mac/a.txt", "mac/missing/b.txt"], ["mac/a.txt"])
        check("missing listed path -> exit 1", r.returncode == 1, f"rc={r.returncode}")
        check("stderr names the missing path", "mac/missing/b.txt" in r.stderr, r.stderr.strip()[:80])
        check("stderr does not name present path", "mac/a.txt" not in r.stderr.replace("mac/missing/b.txt", ""))
        r = run_script(["mac/a.txt", "tools/c.py"], ["mac/a.txt", "tools/c.py"])
        check("all listed paths present -> exit 0", r.returncode == 0, f"rc={r.returncode}")
        r = run_script([], [], list_text="")
        check("empty list -> exit 1", r.returncode == 1, f"rc={r.returncode}")
        r = run_script([], [], list_text="# only\n\n   # comments\n")
        check("comments/blank only -> exit 1", r.returncode == 1, f"rc={r.returncode}")
        r = run_script([], ["mac/a.txt"], list_text="# note\nmac/a.txt\n# mac/ghost.txt\n")
        check("commented-out path is ignored", r.returncode == 0, f"rc={r.returncode}")
    else:
        for n in ("missing path -> exit 1", "all present -> exit 0", "empty list -> exit 0",
                  "comments only -> exit 0"):
            check("script behaviour: " + n, False, "script absent")

    # 2. timeout and concurrency
    t = job.get("timeout-minutes")
    check("macos job timeout-minutes <= 60", isinstance(t, int) and 0 < t <= 60, f"got {t!r}")
    conc = job.get("concurrency") or wf.get("concurrency")
    check("concurrency cancel-in-progress only for pull_request",
          isinstance(conc, dict) and conc.get("cancel-in-progress") == "${{ github.event_name == 'pull_request' }}",
          f"got {conc!r}")

    # 3. secrets / triggers / id-token
    check("no \\bsecrets\\b in ci.yml", not re.search(r"\bsecrets\b", text))
    on = workflow_on(wf)
    check("on: triggers within {push, pull_request}",
          set(on.keys() if isinstance(on, dict) else on) <= {"push", "pull_request"})
    check("no id-token anywhere", "id-token" not in text)
    check("hygiene_problems(ci.yml) is empty", hygiene_problems(text) == [], str(hygiene_problems(text)))
    bad = "on:\n  push: {}\n  pull_request_target: {}\njobs:\n  a:\n    runs-on: x\n    steps:\n      - run: echo ${{ secrets['X'] }}\n"
    p = hygiene_problems(bad)
    check("self-test: flags secrets['X']", "secrets" in p, str(p))
    check("self-test: flags pull_request_target", any(x.startswith("triggers:") and "pull_request_target" in x for x in p))
    check("self-test: flags toJSON(secrets)", "secrets" in hygiene_problems("on: push\nenv:\n  A: ${{ toJSON(secrets) }}\n"))
    check("self-test: flags id-token", "id-token" in hygiene_problems("on: push\npermissions:\n  id-token: write\n"))
    check("self-test: clean fixture passes", hygiene_problems("on:\n  push: {}\n  pull_request: {}\njobs: {}\n") == [])

    # 4. SHA-pinned actions (macos job only) and checkout credentials
    uses = [(s.get("uses"), s) for s in steps if s.get("uses")]
    for u, _ in uses:
        check(f"macos uses pinned to full SHA: {u}", re.search(r"@[0-9a-f]{40}$", u.strip()) is not None)
    co = next((s for u, s in uses if u.startswith("actions/checkout@")), None)
    check("checkout has persist-credentials: false",
          co is not None and (co.get("with") or {}).get("persist-credentials") is False)

    # 5. XcodeGen archive under $RUNNER_TEMP
    xg = next((s for s in steps if "XCODEGEN_URL" in str(s.get("run", ""))), None)
    run = str(xg.get("run", "")) if xg else ""
    check("curl -o path starts with $RUNNER_TEMP",
          re.search(r'curl\b[^\n]*\s-o\s+"?\$\{?RUNNER_TEMP\}?/', run) is not None
          or re.search(r'curl\b[^\n]*\s--output\s+"?\$\{?RUNNER_TEMP\}?/', run) is not None)

    # 6. mac_it loop prints names safely
    it = next((s for s in steps if "mac_it_" in str(s.get("run", ""))), None)
    irun = str(it.get("run", "")) if it else ""
    check("mac_it step exists", it is not None)
    check('no echo "::group::$t"', 'echo "::group::$t"' not in irun and "echo '::group::$t'" not in irun)
    check("filename printed via printf %q (or -print0)",
          re.search(r"printf[^\n]*%q", irun) is not None or "-print0" in irun)


main()
print(f"{sum(PASS)}/{len(PASS)} passed")
sys.exit(0 if all(PASS) else 1)
