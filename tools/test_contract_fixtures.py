"""Contract fixtures (U-20; docs/mac/SPEC.md AC-224, AC-611, AC-403, AC-412, AC-904).

Written from the spec. Pinned formats (the spec leaves them open; the implementer must follow these):

  mac/SentinelCore/Tests/Fixtures/routes.json         secret UNSET
  mac/SentinelCore/Tests/Fixtures/routes_secret.json  secret SET
      {"routes": [{"method": "GET", "path": "/api/status", "role": "viewer"}, ...],
       "websockets": [{"path": "/ws", ...}, ...]}
      role is one of public|viewer|operator|admin (public = no sign-in). routes_secret.json differs by exactly one
      route, GET /api/app/hello, role public, with "conditional": true. The docs routes (/docs, /redoc,
      /openapi.json, /docs/oauth2-redirect) are not listed.
  mac/SentinelCore/Tests/Fixtures/settings_schema.json
      {"schema": Settings.model_json_schema(), "auth_config_defaults": auth.CONFIG_DEFAULTS,
       "redacted_for_non_admin": ["connection", ...]}
  tools/vectors/masterclock.json  {"suite": "masterclock", "cases": [{"name": ..., "ok": true}, ...]}  (56, in order)
  tools/vectors/eventspans.json   {"suite": "eventspans",  "cases": [...]}                               (32, in order)
  every case name equals the name on the PASS line printed by the Node suite, same order.
CLI: tools/dump_routes.py, tools/dump_settings_schema.py, tools/export_vectors.mjs each accept `--check`
(exit 0 when the committed files equal a fresh dump, non-zero and a message otherwise) and `--out DIR` (write the
fresh files into DIR instead of the repo, for tests). dump_routes.py --check also accepts `--fixtures DIR` (compare
against DIR instead of the committed fixtures).

   .venv/bin/python3 tools/test_contract_fixtures.py
"""
import json
import os
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
FIX = os.path.join(ROOT, "mac", "SentinelCore", "Tests", "Fixtures")
VEC = os.path.join(HERE, "vectors")
PY = sys.executable
passed = failed = 0


def check(name, ok, extra=""):
    global passed, failed
    if ok:
        passed += 1
    else:
        failed += 1
    print(f"{'PASS' if ok else 'FAIL'} {name}{'  [' + str(extra) + ']' if extra and not ok else ''}")


def load(path):
    try:
        with open(path) as f:
            return json.load(f)
    except Exception:  # missing or unparsable
        return None


def run(cmd, env_extra=None, unset=(), timeout=120):
    env = {k: v for k, v in os.environ.items() if k not in unset}
    env.update(env_extra or {})
    return subprocess.run(cmd, cwd=ROOT, env=env, capture_output=True, text=True, timeout=timeout)


def data_state():
    d = os.path.join(ROOT, "data")
    if not os.path.exists(d):
        return None
    out = []
    for dp, dn, fn in os.walk(d):
        for n in sorted(dn + fn):
            p = os.path.join(dp, n)
            out.append((p, os.stat(p).st_mtime_ns))
    return out


# ---------------------------------------------------------------- oracle: the live app, in a child, scratch data
ORACLE = r'''
import json, os, sys
sys.path.insert(0, "app")
import server, auth_api
out = {"routes": [], "websockets": []}
def walk(routes, prefix=""):
    for r in routes:
        n = r.__class__.__name__
        if n == "_IncludedRouter":
            walk(r.original_router.routes, prefix + (r.include_context.prefix or "")); continue
        if n == "Mount":
            continue
        p = prefix + r.path
        if p in ("/docs", "/redoc", "/openapi.json", "/docs/oauth2-redirect"):
            continue
        if n in ("APIWebSocketRoute", "WebSocketRoute"):
            out["websockets"].append(p); continue
        for m in sorted(getattr(r, "methods", None) or []):
            if m in ("HEAD", "OPTIONS"):
                continue
            out["routes"].append([m, p, auth_api.required_role(m, p)])
walk(server.app.routes)
print(json.dumps(out))
'''

SCHEMA_ORACLE = r'''
import json, sys
sys.path.insert(0, "app")
import settings, auth
print(json.dumps({"schema": settings.Settings.model_json_schema(), "defaults": auth.CONFIG_DEFAULTS}))
'''


def oracle(code, secret):
    with tempfile.TemporaryDirectory() as scratch:
        env = {"SENTINEL_DATA": scratch}
        if secret:
            env["SENTINEL_APP_SECRET"] = "x" * 43
        r = run([PY, "-c", code], env, unset=() if secret else ("SENTINEL_APP_SECRET",))
    if r.returncode != 0:
        return None, r.stderr[-400:]
    return json.loads(r.stdout.strip().splitlines()[-1]), ""


def norm_role(r):
    return "public" if r is None else r


def route_set(doc):
    return {(r["method"], r["path"], r["role"]) for r in doc["routes"]}


# ---------------------------------------------------------------- route manifests (AC-224, AC-904)
unset_o, e1 = oracle(ORACLE, False)
set_o, e2 = oracle(ORACLE, True)
check("oracle (live app, secret unset) loads", unset_o is not None, e1)
check("oracle (live app, secret set) loads", set_o is not None, e2)
routes = load(os.path.join(FIX, "routes.json"))
routes_s = load(os.path.join(FIX, "routes_secret.json"))
check("routes.json exists and parses", isinstance(routes, dict) and "routes" in routes and "websockets" in routes)
check("routes_secret.json exists and parses",
      isinstance(routes_s, dict) and "routes" in routes_s and "websockets" in routes_s)

if routes and unset_o:
    check("routes.json: 67 routes", len(routes["routes"]) == 67, len(routes["routes"]))
    check("routes.json: 2 websockets (/ws, /api/playback/ws)",
          sorted(w["path"] for w in routes["websockets"]) == ["/api/playback/ws", "/ws"])
    check("routes.json equals the live app: method, path, role per required_role/PUBLIC",
          route_set(routes) == {(m, p, norm_role(r)) for m, p, r in unset_o["routes"]})
    check("routes.json: every role is public|viewer|operator|admin",
          all(r["role"] in ("public", "viewer", "operator", "admin") for r in routes["routes"]))
    check("routes.json: no duplicate (method, path)",
          len({(r["method"], r["path"]) for r in routes["routes"]}) == len(routes["routes"]))
    check("routes.json: no docs routes",
          not any(r["path"] in ("/docs", "/redoc", "/openapi.json") for r in routes["routes"]))
    check("routes.json: no /api/app/hello when the secret is unset",
          not any(r["path"] == "/api/app/hello" for r in routes["routes"]))
else:
    for n in ("routes.json: 67 routes", "routes.json: 2 websockets", "routes.json equals the live app",
              "routes.json: roles valid", "routes.json: no duplicates", "routes.json: no docs routes",
              "routes.json: no hello"):
        check(n, False, "fixture or oracle missing")

if routes and routes_s and set_o:
    extra = route_set(routes_s) - route_set(routes)
    check("routes_secret.json = routes.json plus exactly GET /api/app/hello (public)",
          extra == {("GET", "/api/app/hello", "public")} and route_set(routes) <= route_set(routes_s), extra)
    hello = [r for r in routes_s["routes"] if r["path"] == "/api/app/hello"]
    check("routes_secret.json: hello is marked conditional", len(hello) == 1 and hello[0].get("conditional") is True)
    check("routes_secret.json: websockets identical to routes.json",
          sorted(w["path"] for w in routes_s["websockets"]) == sorted(w["path"] for w in routes["websockets"]))
    check("routes_secret.json equals the live app with the secret set (hello included, no docs routes)",
          route_set(routes_s) == {(m, p, norm_role(r)) for m, p, r in set_o["routes"]})
    check("routes_secret.json: no docs routes",
          not any(r["path"] in ("/docs", "/redoc", "/openapi.json") for r in routes_s["routes"]))
else:
    for n in ("routes_secret.json = routes.json + hello", "hello conditional", "ws identical",
              "routes_secret.json equals live app", "secret: no docs routes"):
        check(n, False, "fixture or oracle missing")

# ---------------------------------------------------------------- dump scripts: --out, --check, data/ safety
before = data_state()
NOENV = ("SENTINEL_DATA", "SENTINEL_APP_SECRET")
with tempfile.TemporaryDirectory() as out:
    r = run([PY, os.path.join(HERE, "dump_routes.py"), "--out", out], unset=NOENV)
    check("dump_routes.py --out runs with SENTINEL_DATA unset (exit 0)", r.returncode == 0, r.stderr[-300:])
    a, b = load(os.path.join(out, "routes.json")), load(os.path.join(out, "routes_secret.json"))
    check("dump_routes.py output equals the committed routes.json", a is not None and a == routes)
    check("dump_routes.py output equals the committed routes_secret.json", b is not None and b == routes_s)
    r2 = run([PY, os.path.join(HERE, "dump_routes.py"), "--out", out], unset=NOENV)
    check("dump_routes.py is deterministic", load(os.path.join(out, "routes.json")) == a and r2.returncode == 0)
r = run([PY, os.path.join(HERE, "dump_routes.py"), "--check"], unset=NOENV)
check("dump_routes.py --check passes on the committed fixtures", r.returncode == 0, r.stderr[-300:] + r.stdout[-200:])
check("dump_routes.py never creates or changes the real data/ (SENTINEL_DATA unset)", data_state() == before)
r = run([PY, os.path.join(HERE, "dump_routes.py"), "--check"],
        {"SENTINEL_DATA": os.path.join(ROOT, "data")}, unset=("SENTINEL_APP_SECRET",))
check("dump_routes.py with SENTINEL_DATA=ROOT/data leaves data/ untouched", data_state() == before)

with tempfile.TemporaryDirectory() as fx:
    for n in ("routes.json", "routes_secret.json"):
        d = load(os.path.join(FIX, n))
        if d:
            d["routes"] = d["routes"][1:]
            with open(os.path.join(fx, n), "w") as f:
                json.dump(d, f)
    r = run([PY, os.path.join(HERE, "dump_routes.py"), "--check", "--fixtures", fx], unset=NOENV)
    check("dump_routes.py --check --fixtures DIR fails on a stale manifest", r.returncode != 0 and bool(routes),
          r.returncode)

# ---------------------------------------------------------------- settings schema (AC-611)
schema_o, e3 = oracle(SCHEMA_ORACLE, False)
sf = load(os.path.join(FIX, "settings_schema.json"))
check("settings_schema.json exists and parses", isinstance(sf, dict))
check("oracle (pydantic model) loads", schema_o is not None, e3)
if sf and schema_o:
    check("settings_schema.json: schema equals Settings.model_json_schema()", sf.get("schema") == schema_o["schema"])
    check("settings_schema.json: auth_config_defaults equals auth.CONFIG_DEFAULTS",
          sf.get("auth_config_defaults") == schema_o["defaults"])
    red = sf.get("redacted_for_non_admin")
    check("settings_schema.json: connection is flagged admin-only (redacted for non-admins)",
          isinstance(red, list) and "connection" in red, red)
    props = schema_o["schema"].get("properties", {})
    check("settings_schema.json: every redaction flag names a real top-level field",
          isinstance(red, list) and all(k in props for k in red), red)
else:
    for n in ("schema equals model", "auth defaults", "connection flagged", "flags are real fields"):
        check("settings_schema.json: " + n, False, "fixture or oracle missing")
with tempfile.TemporaryDirectory() as out:
    r = run([PY, os.path.join(HERE, "dump_settings_schema.py"), "--out", out], unset=("SENTINEL_DATA",))
    check("dump_settings_schema.py --out runs (exit 0)", r.returncode == 0, r.stderr[-300:])
    check("dump_settings_schema.py output equals the committed fixture",
          sf is not None and load(os.path.join(out, "settings_schema.json")) == sf)
r = run([PY, os.path.join(HERE, "dump_settings_schema.py"), "--check"], unset=("SENTINEL_DATA",))
check("dump_settings_schema.py --check passes", r.returncode == 0, r.stderr[-300:])
check("dump_settings_schema.py leaves the real data/ untouched", data_state() == before)


# ---------------------------------------------------------------- vectors from the Node suites (AC-403, AC-412)
def node_names(suite):
    r = run(["node", os.path.join(HERE, suite)])
    names = []
    for line in r.stdout.splitlines():
        if line.startswith("PASS ") or line.startswith("FAIL "):
            n = line[5:]
            if "  [" in n and n.endswith("]"):
                n = n[: n.rindex("  [")]
            names.append(n)
    return r.returncode, names


for suite, vec, expect in (("test_masterclock.mjs", "masterclock.json", 56), ("test_eventspans.mjs", "eventspans.json", 32)):
    rc, names = node_names(suite)
    check(f"{suite} still passes with {expect} cases", rc == 0 and len(names) == expect, (rc, len(names)))
    v = load(os.path.join(VEC, vec))
    check(f"{vec} exists and parses with a cases list", isinstance(v, dict) and isinstance(v.get("cases"), list))
    if v and isinstance(v.get("cases"), list):
        cn = [c.get("name") for c in v["cases"]]
        check(f"{vec}: {expect} cases", len(cn) == expect, len(cn))
        check(f"{vec}: names equal the Node suite's, same order", cn == names)
        check(f"{vec}: every case ok=true", all(c.get("ok") is True for c in v["cases"]))
        check(f"{vec}: suite field names the suite", v.get("suite") == vec.split(".")[0])
    else:
        for n in ("cases count", "names equal", "ok", "suite field"):
            check(f"{vec}: {n}", False, "missing")
with tempfile.TemporaryDirectory() as out:
    r = run(["node", os.path.join(HERE, "export_vectors.mjs"), "--out", out])
    check("export_vectors.mjs --out runs (exit 0)", r.returncode == 0, r.stderr[-300:])
    for vec in ("masterclock.json", "eventspans.json"):
        got = load(os.path.join(out, vec))
        check(f"export_vectors.mjs output {vec} equals the committed file",
              got is not None and got == load(os.path.join(VEC, vec)))
r = run(["node", os.path.join(HERE, "export_vectors.mjs"), "--check"])
check("export_vectors.mjs --check passes", r.returncode == 0, r.stderr[-300:])

# ---------------------------------------------------------------- CI runs the --check steps (U-20 row)
try:
    ci = open(os.path.join(ROOT, ".github", "workflows", "ci.yml")).read()
except OSError:
    ci = ""
for s in ("tools/dump_routes.py --check", "tools/dump_settings_schema.py --check", "node tools/export_vectors.mjs --check"):
    check(f"ci.yml runs `{s}`", s in ci)

check("repo data/ untouched by the whole run", data_state() == before)
print(f"\n{passed}/{passed + failed} passed")
sys.exit(1 if failed else 0)
