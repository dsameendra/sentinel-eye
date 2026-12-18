"""U-99: the macos CI job provides the repo-relative environment the macOS integration tests need.

tools/test_rig.sh launches `.venv/bin/uvicorn` and `./bin/go2rtc` relative to the repository, but the macos job only
had setup-python (no `.venv`; PR #32 failed with `nohup: .venv/bin/uvicorn: No such file or directory`). Required:

  1. A step BEFORE the tools/mac_it_*.py loop that creates `.venv` with `python -m venv .venv` and then installs
     `-r requirements-dev.txt` into it with `.venv/bin/pip install` (or `.venv/bin/python -m pip install`). It has no
     `if:`, no `continue-on-error`, no custom `shell:`, no `|| true`, and the venv is created before the install.
  2. A step that runs tools/fetch_go2rtc.sh (pinned and checksum-verified by the script itself) BEFORE the loop,
     with no `continue-on-error`, and with no `if:` or one that is only hashFiles('tools/fetch_go2rtc.sh') (the
     script arrives with U-02). The existing guarded step satisfies this.
  3. The rules the frozen CI tests set still hold: every `uses:` pinned to a 40-hex SHA, checkout with
     persist-credentials: false, no `secrets.`.

   .venv/bin/python3 tools/test_ci_macos_env.py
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


def run_of(s):
    return str(s.get("run", ""))


def is_loop(s):
    return "mac_it_" in run_of(s)


def fail_open(s):
    """True when the step can be skipped or can fail without failing the job."""
    c = s.get("continue-on-error")
    return "if" in s or (c is not None and c is not False and str(c).lower() != "false") or "shell" in s


def venv_step_ok(s):
    """The step creates .venv, then installs requirements-dev.txt into it, unguarded and fail-closed."""
    r = run_of(s)
    mk = re.search(r"^\s*python3?\s+-m\s+venv\s+\.venv\s*$", r, re.M)
    ins = re.search(r"^\s*\.venv/bin/(pip|python3?\s+-m\s+pip)\s+install\b[^\n]*-r\s+requirements-dev\.txt\b", r, re.M)
    if not (mk and ins and mk.start() < ins.start()):
        return False
    if fail_open(s) or re.search(r"\|\|\s*(true|:|echo)\b", r):
        return False
    if re.search(r"^\s*set\s+\+e\b", r, re.M):
        return False
    return True


def go2rtc_step_ok(s):
    """Runs tools/fetch_go2rtc.sh; guarded at most on that script's existence."""
    if not re.search(r"^\s*(bash\s+)?tools/fetch_go2rtc\.sh\s*$", run_of(s), re.M):
        return False
    c = s.get("continue-on-error")
    if (c is not None and c is not False and str(c).lower() != "false") or "shell" in s:
        return False
    cond = str(s.get("if", "")).strip()
    if re.search(r"\|\|\s*(true|:)(\s|;|$)", run_of(s)):
        return False
    return cond == "" or re.fullmatch(r"(\$\{\{)?\s*hashFiles\(\s*'tools/fetch_go2rtc\.sh'\s*\)\s*!=\s*''\s*(\}\})?", cond) is not None


def evaluate(steps):
    """Returns the list of (label, ok) results for a macos job's steps."""
    loop_i = next((i for i, s in enumerate(steps) if is_loop(s)), None)
    venv_i = next((i for i, s in enumerate(steps) if venv_step_ok(s)), None)
    go_i = next((i for i, s in enumerate(steps) if go2rtc_step_ok(s)), None)
    return [
        ("the mac_it loop step exists", loop_i is not None),
        ("a step creates .venv and installs requirements-dev.txt into it (unguarded, fail-closed)", venv_i is not None),
        ("the .venv step runs before the mac_it loop", venv_i is not None and loop_i is not None and venv_i < loop_i),
        ("a step runs tools/fetch_go2rtc.sh (no continue-on-error; guard only on the script)", go_i is not None),
        ("the go2rtc fetch runs before the mac_it loop", go_i is not None and loop_i is not None and go_i < loop_i),
    ]


def selftest():
    """The matchers must reject the wrong shapes (guards against a test that passes on anything)."""
    good = "python -m venv .venv\n.venv/bin/pip install -q -r requirements-dev.txt\n"
    check("selftest: good venv step accepted", venv_step_ok({"run": good}))
    check("selftest: python -m pip form accepted",
          venv_step_ok({"run": "python -m venv .venv\n.venv/bin/python -m pip install -r requirements-dev.txt\n"}))
    check("selftest: global pip install rejected", not venv_step_ok({"run": "pip install -q -r requirements-dev.txt"}))
    check("selftest: venv without install rejected", not venv_step_ok({"run": "python -m venv .venv"}))
    check("selftest: install before venv rejected",
          not venv_step_ok({"run": ".venv/bin/pip install -r requirements-dev.txt\npython -m venv .venv\n"}))
    check("selftest: other venv dir rejected",
          not venv_step_ok({"run": "python -m venv venv\nvenv/bin/pip install -r requirements-dev.txt\n"}))
    check("selftest: if: guard rejected", not venv_step_ok({"run": good, "if": "hashFiles('x') != ''"}))
    check("selftest: continue-on-error rejected", not venv_step_ok({"run": good, "continue-on-error": True}))
    check("selftest: || true rejected", not venv_step_ok({"run": good + ".venv/bin/pip check || true\n"}))
    check("selftest: go2rtc plain accepted", go2rtc_step_ok({"run": "bash tools/fetch_go2rtc.sh"}))
    check("selftest: go2rtc script-existence guard accepted",
          go2rtc_step_ok({"run": "bash tools/fetch_go2rtc.sh", "if": "hashFiles('tools/fetch_go2rtc.sh') != ''"}))
    check("selftest: go2rtc other guard rejected",
          not go2rtc_step_ok({"run": "bash tools/fetch_go2rtc.sh", "if": "github.event_name == 'push'"}))
    check("selftest: go2rtc continue-on-error rejected",
          not go2rtc_step_ok({"run": "bash tools/fetch_go2rtc.sh", "continue-on-error": True}))
    steps = [{"run": "python tools/mac_it_x.py"}, {"run": good}, {"run": "bash tools/fetch_go2rtc.sh"}]
    check("selftest: steps after the loop fail ordering", not all(ok for _, ok in evaluate(steps)))


def main():
    text = open(CI).read()
    wf = yaml.safe_load(text)
    jobs = wf.get("jobs", {})
    job = next((j for j in jobs.values() if str(j.get("runs-on", "")).startswith("macos")), None)
    check("a macos job exists", job is not None)
    selftest()
    if job is None:
        return
    steps = job.get("steps", [])
    for label, ok in evaluate(steps):
        check(label, ok)

    # Rules from the frozen CI tests, restated for this job so a new step cannot break them.
    for s in steps:
        u = str(s.get("uses", ""))
        if u:
            check(f"uses pinned to a 40-hex SHA: {u.split('@')[0]}", re.search(r"@[0-9a-f]{40}$", u.strip()) is not None)
        if u.startswith("actions/checkout@"):
            check("checkout has persist-credentials: false", (s.get("with") or {}).get("persist-credentials") is False)
    check("workflow has no secrets. reference", "secrets." not in text)


if __name__ == "__main__":
    main()
    bad = PASS.count(False)
    print(f"\n{len(PASS) - bad}/{len(PASS)} passed")
    sys.exit(1 if bad else 0)
