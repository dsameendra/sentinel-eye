"""U-20 follow-up: --check failure paths, CI job guards, derived redaction list (docs/mac/SPEC.md AC-224, AC-611,
AC-403, AC-412; added after the U-20 review and mutation run).

Everything that has to be made stale or broken happens in a scratch copy of the tree (tools/, app/, web/js/ and the
Fixtures directory) that the copied script then treats as its repository root; the real fixtures and data/ are
never written. The redaction check starts a backend in a child process with a scratch SENTINEL_DATA.

  1. dump_settings_schema.py --check: passes on a clean copy; non-zero when the fixture is stale (schema field,
     defaults, redaction list) or missing.
  2. export_vectors.mjs: --check non-zero on a stale or a missing vector file; a suite that exits non-zero or prints
     a FAIL line is refused (script exits non-zero, that suite's file is not written); every exported case has
     ok == (line started with PASS), which today means all true because anything else is refused.
  3. ci.yml contract-fixtures job: no continue-on-error, no `if:`, each --check step present, Install Python
     dependencies runs pip install -r requirements-dev.txt. The timeout-minutes <= 15 bound is the one check named
     "(pending)": it fails until the job gets a timeout.
  4. The fixture's redaction list equals the top-level settings keys whose value a viewer's GET /api/settings
     changes compared with an admin's (derived from a live backend, not trusted from the constant).

   .venv/bin/python3 tools/test_contract_fixtures_more.py
"""
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
FIXREL = os.path.join("mac", "SentinelCore", "Tests", "Fixtures")
PY = sys.executable
passed = failed = 0


def check(name, ok, extra=""):
    global passed, failed
    ok = bool(ok)
    if ok:
        passed += 1
    else:
        failed += 1
    print(f"{'PASS' if ok else 'FAIL'} {name}{'  [' + str(extra) + ']' if extra and not ok else ''}")


def data_state():
    d = os.path.join(ROOT, "data")
    if not os.path.exists(d):
        return None
    return [(os.path.join(dp, n), os.stat(os.path.join(dp, n)).st_mtime_ns)
            for dp, dn, fn in os.walk(d) for n in sorted(dn + fn)]


def env_clean(extra=None):
    env = {k: v for k, v in os.environ.items() if k not in ("SENTINEL_DATA", "SENTINEL_APP_SECRET")}
    env.update(extra or {})
    return env


def make_tree(base):
    """Scratch copy of everything the dump/export scripts read; returns its root."""
    ign = shutil.ignore_patterns("__pycache__", "*.pyc", "data", "vendor", "node_modules", ".venv")
    root = os.path.join(base, "tree")
    os.makedirs(os.path.join(root, "web"))
    shutil.copytree(os.path.join(ROOT, "tools"), os.path.join(root, "tools"), ignore=ign)
    shutil.copytree(os.path.join(ROOT, "app"), os.path.join(root, "app"), ignore=ign)
    shutil.copytree(os.path.join(ROOT, "web", "js"), os.path.join(root, "web", "js"), ignore=ign)
    fx = os.path.join(root, FIXREL)
    os.makedirs(fx)
    for n in os.listdir(os.path.join(ROOT, FIXREL)):
        shutil.copy(os.path.join(ROOT, FIXREL, n), fx)
    return root


def run_in(root, cmd, timeout=180):
    return subprocess.run(cmd, cwd=root, env=env_clean(), capture_output=True, text=True, timeout=timeout)


def inject(src, js):
    """Put `js` just before the suite's final summary line (the file ends in process.exit, so appending is dead code)."""
    i = src.rindex("console.log(`\\n${passed}")
    return src[:i] + js + "\n" + src[i:]


def jload(p):
    with open(p) as f:
        return json.load(f)


def jsave(p, d):
    with open(p, "w") as f:
        json.dump(d, f, indent=2, sort_keys=True)
        f.write("\n")


before = data_state()

# ------------------------------------------------------------ 1. dump_settings_schema.py --check
with tempfile.TemporaryDirectory() as base:
    root = make_tree(base)
    sf = os.path.join(root, FIXREL, "settings_schema.json")
    script = [PY, os.path.join(root, "tools", "dump_settings_schema.py"), "--check"]
    good = open(sf).read()
    r = run_in(root, script)
    check("settings --check: clean scratch copy passes (the copy is a valid tree)", r.returncode == 0, r.stderr[-300:])

    def stale(name, mutate):
        d = json.loads(good)
        mutate(d)
        jsave(sf, d)
        r = run_in(root, script)
        check(f"settings --check: non-zero when {name}", r.returncode != 0, r.returncode)
        open(sf, "w").write(good)

    def drop_prop(d):
        d["schema"]["properties"].pop(next(iter(d["schema"]["properties"])))

    def change_default(d):
        k = next(iter(d["auth_config_defaults"]))
        v = d["auth_config_defaults"][k]
        d["auth_config_defaults"][k] = (not v) if isinstance(v, bool) else "changed"

    stale("a schema property is removed", drop_prop)
    stale("an auth default differs", change_default)
    stale("the redaction list is emptied", lambda d: d.__setitem__("redacted_for_non_admin", []))
    stale("the redaction list gains a field", lambda d: d["redacted_for_non_admin"].append("display"))
    stale("the schema title is edited", lambda d: d["schema"].__setitem__("title", "Other"))
    os.remove(sf)
    r = run_in(root, script)
    check("settings --check: non-zero when the fixture is missing", r.returncode != 0, r.returncode)
    open(sf, "w").write("{ not json")
    r = run_in(root, script)
    check("settings --check: non-zero when the fixture is not JSON", r.returncode != 0, r.returncode)
    open(sf, "w").write(good)
    r = run_in(root, script)
    check("settings --check: passes again once restored", r.returncode == 0, r.stderr[-300:])

# ------------------------------------------------------------ 2. export_vectors.mjs
with tempfile.TemporaryDirectory() as base:
    root = make_tree(base)
    vec = os.path.join(root, "tools", "vectors")
    node = ["node", os.path.join(root, "tools", "export_vectors.mjs")]
    r = run_in(root, node + ["--check"])
    check("vectors --check: clean scratch copy passes", r.returncode == 0, r.stderr[-300:])
    for suite in ("masterclock", "eventspans"):
        p = os.path.join(vec, f"{suite}.json")
        good = open(p).read()
        d = json.loads(good)
        d["cases"][0]["name"] += " x"
        jsave(p, d)
        open(p, "w").write(json.dumps(d, indent=2) + "\n")
        r = run_in(root, node + ["--check"])
        check(f"vectors --check: non-zero when {suite}.json has a changed name", r.returncode != 0, r.returncode)
        d = json.loads(good)
        d["cases"].pop()
        open(p, "w").write(json.dumps(d, indent=2) + "\n")
        r = run_in(root, node + ["--check"])
        check(f"vectors --check: non-zero when {suite}.json lacks a case", r.returncode != 0, r.returncode)
        d = json.loads(good)
        d["cases"].append({"name": "extra", "ok": True})
        open(p, "w").write(json.dumps(d, indent=2) + "\n")
        r = run_in(root, node + ["--check"])
        check(f"vectors --check: non-zero when {suite}.json has an extra case", r.returncode != 0, r.returncode)
        d = json.loads(good)
        d["cases"][0]["ok"] = False
        open(p, "w").write(json.dumps(d, indent=2) + "\n")
        r = run_in(root, node + ["--check"])
        check(f"vectors --check: non-zero when {suite}.json has ok flipped", r.returncode != 0, r.returncode)
        os.remove(p)
        r = run_in(root, node + ["--check"])
        check(f"vectors --check: non-zero when {suite}.json is missing", r.returncode != 0, r.returncode)
        open(p, "w").write(good)
    r = run_in(root, node + ["--check"])
    check("vectors --check: passes again once restored", r.returncode == 0, r.stderr[-300:])

    # a good export: every case ok == PASS line
    out = os.path.join(base, "out_ok")
    r = run_in(root, node + ["--out", out])
    check("vectors export: exit 0 on passing suites", r.returncode == 0, r.stderr[-300:])
    for suite in ("masterclock", "eventspans"):
        names_ok = []
        t = run_in(root, ["node", os.path.join(root, "tools", f"test_{suite}.mjs")])
        for line in t.stdout.splitlines():
            if line.startswith(("PASS ", "FAIL ")):
                names_ok.append(line.startswith("PASS "))
        try:
            cases = jload(os.path.join(out, f"{suite}.json"))["cases"]
        except Exception:
            cases = []
        check(f"vectors export: {suite} ok flag == (line started with PASS), same count",
              [c["ok"] for c in cases] == names_ok and len(cases) > 0, (len(cases), len(names_ok)))

    # a suite that fails (non-zero exit with a FAIL line) is refused
    tm = os.path.join(root, "tools", "test_masterclock.mjs")
    orig = open(tm).read()
    open(tm, "w").write(inject(orig, "check('forced failure', false);"))
    out = os.path.join(base, "out_fail")
    r = run_in(root, node + ["--out", out])
    check("vectors export: a failing masterclock suite -> non-zero exit", r.returncode != 0, r.returncode)
    check("vectors export: a failing masterclock suite is not written", not os.path.exists(os.path.join(out, "masterclock.json")))
    check("vectors export: nothing after the failing suite is written either",
          not os.path.exists(os.path.join(out, "eventspans.json")))
    r = run_in(root, node + ["--check"])
    check("vectors --check: a failing suite -> non-zero (never 'current')", r.returncode != 0, r.returncode)
    # a suite that prints a FAIL line but exits 0 is refused too
    open(tm, "w").write(inject(orig, "console.log('FAIL sneaky case');").replace("process.exit(failed ? 1 : 0);", "process.exit(0);"))
    out = os.path.join(base, "out_fail2")
    r = run_in(root, node + ["--out", out])
    check("vectors export: a FAIL line with exit 0 -> still refused (non-zero)", r.returncode != 0, r.returncode)
    check("vectors export: FAIL-line suite not written", not os.path.exists(os.path.join(out, "masterclock.json")))
    # a suite that crashes before printing anything is refused (no empty vector file)
    open(tm, "w").write("process.exit(3);\n")
    out = os.path.join(base, "out_crash")
    r = run_in(root, node + ["--out", out])
    check("vectors export: a crashing suite -> non-zero, nothing written",
          r.returncode != 0 and not os.path.exists(os.path.join(out, "masterclock.json")), r.returncode)
    # same for the second suite
    open(tm, "w").write(orig)
    te = os.path.join(root, "tools", "test_eventspans.mjs")
    eorig = open(te).read()
    open(te, "w").write(inject(eorig, "check('forced failure', false);"))
    out = os.path.join(base, "out_fail3")
    r = run_in(root, node + ["--out", out])
    check("vectors export: a failing eventspans suite -> non-zero, its file not written",
          r.returncode != 0 and not os.path.exists(os.path.join(out, "eventspans.json")), r.returncode)

# ------------------------------------------------------------ 3. ci.yml contract-fixtures job
try:
    lines = open(os.path.join(ROOT, ".github", "workflows", "ci.yml")).read().splitlines()
except OSError:
    lines = []
start = next((i for i, l in enumerate(lines) if re.match(r"^  contract-fixtures:\s*$", l)), None)
check("ci.yml has a contract-fixtures job", start is not None)
if start is not None:
    end = next((i for i in range(start + 1, len(lines)) if re.match(r"^  [A-Za-z0-9_-]+:\s*$", lines[i])), len(lines))
    block = [l for l in lines[start:end] if not l.lstrip().startswith("#")]
    text = "\n".join(block)
    check("contract-fixtures: no continue-on-error anywhere in the job", "continue-on-error" not in text)
    check("contract-fixtures: no `if:` on the job or any step", not re.search(r"^\s*(-\s+)?if:", text, re.M))
    for cmd in ("python tools/dump_routes.py --check", "python tools/dump_settings_schema.py --check",
                "node tools/export_vectors.mjs --check"):
        check(f"contract-fixtures: runs `{cmd}` as a step", re.search(r"^\s*run:\s*" + re.escape(cmd) + r"\s*$", text, re.M))
    steps = re.split(r"^\s*-\s+(?=name:|uses:)", text, flags=re.M)
    inst = [s for s in steps if re.search(r"name:\s*Install Python dependencies", s)]
    check("contract-fixtures: an 'Install Python dependencies' step exists", len(inst) == 1)
    check("contract-fixtures: it runs pip install -r requirements-dev.txt",
          len(inst) == 1 and re.search(r"run:\s*.*pip install\b.*-r\s+requirements-dev\.txt", inst[0]))
    check("contract-fixtures: the dependency install comes before the first --check step",
          text.find("Install Python dependencies") != -1 and text.find("Install Python dependencies") < text.find("--check"))
    m = re.search(r"^\s*timeout-minutes:\s*(\d+)\s*$", text, re.M)
    check("(pending) contract-fixtures: timeout-minutes is set and <= 15", m and int(m.group(1)) <= 15,
          "no timeout-minutes yet" if not m else m.group(1))

# ------------------------------------------------------------ 4. redaction list derived from the live backend
DERIVE = r'''
import contextlib, json, os, sys, tempfile
os.environ["SENTINEL_DATA"] = tempfile.mkdtemp(prefix="se-redact-")
os.environ.pop("SENTINEL_ADMIN_PASSWORD", None)
os.environ.pop("SENTINEL_APP_SECRET", None)
sys.path.insert(0, "app")
import auth, server
from fastapi.testclient import TestClient
server.db.init()
PW = "correct horse battery"
auth.create_user("ada", PW, "admin")
auth.create_user("vic", PW, "viewer")
def client():
    return TestClient(server.app, client=("testclient", 50000), follow_redirects=False, raise_server_exceptions=False)
got = {}
for who in ("ada", "vic"):
    c = client()
    r = c.post("/api/auth/login", json={"username": who, "password": PW, "remember": False})
    assert r.status_code == 200, (who, r.status_code)
    s = c.get("/api/settings")
    assert s.status_code == 200, (who, s.status_code)
    got[who] = s.json()
print(json.dumps(got))
'''
with tempfile.TemporaryDirectory() as base:
    r = subprocess.run([PY, "-c", DERIVE], cwd=ROOT, env=env_clean(), capture_output=True, text=True, timeout=120)
    check("redaction: admin and viewer settings fetched from a live backend (scratch data)", r.returncode == 0,
          r.stderr[-400:])
    try:
        got = json.loads(r.stdout.strip().splitlines()[-1])
    except Exception:
        got = None
    try:
        red = jload(os.path.join(ROOT, FIXREL, "settings_schema.json"))["redacted_for_non_admin"]
    except Exception:
        red = None
    if got:
        a, v = got["ada"], got["vic"]
        omitted = sorted(k for k in a if k not in v)
        changed = sorted(k for k in a if k in v and a[k] != v[k])
        derived = sorted(set(omitted) | set(changed))
        check("redaction: the viewer's view adds no keys the admin lacks", sorted(set(v) - set(a)) == [])
        check("redaction: something is redacted (the derivation is not vacuous)", len(derived) > 0, derived)
        check("redaction: fixture list == fields whose viewer view differs from the admin's (derived)",
              red is not None and sorted(red) == derived, (red, derived))
    else:
        check("redaction: derived list", False, "no backend output")

check("real data/ untouched by this test", data_state() == before)
print(f"\n{passed}/{passed + failed} passed")
sys.exit(1 if failed else 0)
