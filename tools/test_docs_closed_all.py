"""H-5 for every install (U-88; docs/mac/SPEC.md AC-005 with the secret unset, PARITY B-016 / Q-16): /docs, /redoc and
/openapi.json are not served to anyone under run.sh or Docker either. Admins and a no-accounts install get 404,
signed-out callers get the usual gate, and nothing ever answers 200 or carries the schema.

The secret-set half of AC-005 stays in tools/test_docs_closed.py. Offline: no recorder, a scratch SENTINEL_DATA.
FastAPI(...) is built when `server` is imported, so the app is imported in a child with every SENTINEL_* removed.

   pip install -r requirements-dev.txt
   .venv/bin/python3 tools/test_docs_closed_all.py
"""
import json
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
PATHS = ("/docs", "/redoc", "/openapi.json")
ALTERNATES = ("/docs/", "/redoc/", "/openapi.json/", "/openapi.json?x=1", "/docs/oauth2-redirect", "/docs/index.html",
              "/openapi.yaml", "/api/docs", "/api/redoc", "/api/openapi.json")
METHODS = ("head", "post", "options", "put", "delete")
PASS = []


def check(name, ok, extra=""):
    PASS.append(bool(ok))
    print(("PASS " if ok else "FAIL ") + name + (f"  [{str(extra)[:220]}]" if extra and not ok else ""))


CHILD = r'''
import json, sys
sys.path.insert(0, "app")
import appsecret, auth, server
from fastapi.testclient import TestClient

PATHS, ALTERNATES, METHODS = json.loads(sys.argv[1])
PW = "correct horse battery"


class FakeGo2rtc:
    def status(self): return {"cam1": {"producers": []}}
    def up(self): return True


server.state["go2rtc"] = FakeGo2rtc()
server.db.init()


def client(ip="testclient"):
    return TestClient(server.app, client=(ip, 50000), follow_redirects=False, raise_server_exceptions=False)


def snap(r):
    t = r.text
    return {"status": r.status_code, "location": r.headers.get("location"),
            "schema": '"paths"' in t or "openapi" in t.lower() or "swagger" in t.lower() or "redoc" in t.lower()}


app = server.app
out = {"enabled": appsecret.enabled(), "urls": [app.docs_url, app.redoc_url, app.openapi_url],
       "routes": sorted(getattr(r, "path", "") for r in app.routes
                        if getattr(r, "path", "") in ("/docs", "/redoc", "/openapi.json", "/docs/oauth2-redirect")),
       "who": {}, "other": {}}


def probe(who, c):
    got = {p: snap(c.get(p)) for p in PATHS + ALTERNATES}
    for m in METHODS:
        for p in PATHS:
            got[f"{m.upper()} {p}"] = snap(getattr(c, m)(p))
    out["who"][who] = got


def other(key, r):
    out["other"][key] = {"status": r.status_code, "body": r.text[:4000]}


probe("no accounts", client())
other("noacct /", client().get("/"))
other("noacct /api/status", client().get("/api/status"))

for name, role in (("vic", "viewer"), ("opal", "operator"), ("ada", "admin")):
    auth.create_user(name, PW, role)
for name, role in (("vic", "viewer"), ("opal", "operator"), ("ada", "admin")):
    c = client()
    r = c.post("/api/auth/login", json={"username": name, "password": PW, "remember": False})
    assert r.status_code == 200, (name, r.status_code)
    probe(role, c)
    other(f"{role} me", c.get("/api/auth/me"))
    other(f"{role} /", c.get("/"))
    other(f"{role} /api/settings", c.get("/api/settings"))
probe("signed out", client())
other("anon /login", client().get("/login"))
other("anon /api/status", client().get("/api/status"))

auth.set_config({"bypass_cidrs": ["127.0.0.0/8", "192.168.1.0/24"], "bypass_role": "viewer"})
probe("trusted-network LAN peer", client("192.168.1.50"))
probe("trusted-network loopback peer", client("127.0.0.1"))
for ip in ("192.168.1.50", "127.0.0.1"):
    other(f"bypass me {ip}", client(ip).get("/api/auth/me"))
print("RESULT " + json.dumps(out))
'''


def run_child():
    scratch = tempfile.mkdtemp(prefix="sentinel-docs-closed-all-")
    env = {k: v for k, v in os.environ.items() if not k.startswith("SENTINEL_")}
    env.update(SENTINEL_DATA=scratch, PYTHONDONTWRITEBYTECODE="1")
    try:
        p = subprocess.run([sys.executable, "-c", CHILD, json.dumps([PATHS, ALTERNATES, METHODS])], cwd=ROOT, env=env,
                           capture_output=True, text=True, timeout=120)
    finally:
        shutil.rmtree(scratch, ignore_errors=True)
    for line in p.stdout.splitlines():
        if line.startswith("RESULT "):
            return json.loads(line[7:])
    print("child failed:", p.returncode, (p.stdout + p.stderr)[-1500:])
    return None


def main():
    o = run_child()
    check("the app imported with the secret unset", o is not None and o["enabled"] is False)
    if not o:
        return
    check("FastAPI built with docs_url, redoc_url and openapi_url all None", o["urls"] == [None, None, None], o["urls"])
    check("no docs or schema route is registered (including /docs/oauth2-redirect)", o["routes"] == [], o["routes"])

    for who, got in o["who"].items():
        anonymous = who == "signed out"
        for p in PATHS:
            r = got[p]
            if anonymous:
                check(f"{who}: {p} -> the gate's 302 to /login",
                      r["status"] == 302 and (r["location"] or "").startswith("/login"), r)
            else:
                check(f"{who}: {p} -> 404", r["status"] == 404, r)
            check(f"{who}: {p} carries no schema or docs page", not r["schema"] or (anonymous and r["status"] == 302), r)
        # unmapped /api/ paths answer 401/403 from the gate (fail closed), everything else 404; never 200
        bad = {k: (r["status"], r["schema"]) for k, r in got.items() if k not in PATHS
               and (r["status"] not in (302, 401, 403, 404, 405) or (r["schema"] and r["status"] != 302))}
        check(f"{who}: alternate paths and other methods are never served", not bad, bad)

    x = o["other"]
    for key in ("noacct /", "viewer /", "operator /", "admin /", "anon /login", "noacct /api/status"):
        check(f"unaffected: {key} still 200", x[key]["status"] == 200, x[key]["status"])
    check("unaffected: signed-out /api/status still answers 200", x["anon /api/status"]["status"] == 200)
    for role in ("viewer", "operator", "admin"):
        check(f"unaffected: {role} session and GET /api/settings work",
              x[f"{role} me"]["status"] == 200 and json.loads(x[f"{role} me"]["body"]).get("role") == role
              and x[f"{role} /api/settings"]["status"] == 200, x[f"{role} me"])
    for ip in ("192.168.1.50", "127.0.0.1"):
        check(f"precondition: {ip} inside the bypass range is a trusted-network viewer (secret unset)",
              json.loads(x[f"bypass me {ip}"]["body"]).get("role") == "viewer", x[f"bypass me {ip}"]["body"])


if __name__ == "__main__":
    main()
    print(f"\n{sum(PASS)}/{len(PASS)} passed")
    sys.exit(0 if PASS and all(PASS) else 1)
