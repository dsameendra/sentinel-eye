"""H-5, secret-gated (U-10, AC-005): /docs, /redoc and /openapi.json are closed (404 to everyone) when the Mac app's
SENTINEL_APP_SECRET is set, and (U-88, Q-16) also when it is not. Offline: no recorder, scratch data dirs.

appsecret reads (and pops) the environment at import, and FastAPI(...) is built when `server` is imported, so each
case runs `import server` in a child interpreter with its own env and scratch SENTINEL_DATA.

   .venv/bin/python3 tools/test_docs_closed.py
"""
import json
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
PY = sys.executable
SECRET = "Zk3-test_secret_for_docs_closed_0123456789abcdefABCDEF"   # 43 chars of [A-Za-z0-9_-]
PATHS = ("/docs", "/redoc", "/openapi.json")
PASS = []


def check(name, ok, extra=""):
    PASS.append(bool(ok))
    print(("PASS " if ok else "FAIL ") + name + (f"  [{extra}]" if extra else ""))


CHILD = r'''
import json, os, sys
sys.path.insert(0, "app")
SECRET = os.environ.pop("DOCS_TEST_SECRET_COPY")
import auth
import server
from fastapi.testclient import TestClient
import appsecret

PATHS = ("/docs", "/redoc", "/openapi.json")
EXTRA = ("/openapi.json/", "/api/openapi.json", "/docs/", "/redoc/", "/docs/oauth2-redirect", "/docs/index.html",
         "/openapi.yaml", "/api/docs", "/api/redoc", "/openapi.json?x=1")
PW = "correct horse battery"
out = {"enabled": appsecret.enabled(), "openapi_url": server.app.openapi_url, "docs_url": server.app.docs_url,
       "redoc_url": server.app.redoc_url,
       "routes": sorted(getattr(r, "path", "") for r in server.app.routes
                        if getattr(r, "path", "") in ("/docs", "/redoc", "/openapi.json", "/docs/oauth2-redirect"))}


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
            "paths": '"paths"' in t, "openapi": "openapi" in t.lower(), "len": len(t)}


def probe(c, key, paths=PATHS, headers=None):
    for p in paths:
        out[f"{key} {p}"] = snap(c.get(p, headers=headers or {}))


# --- no accounts
hdr = {"X-Sentinel-App": SECRET}
probe(client(), "noacct+header", headers=hdr)
probe(client(), "noacct+nohdr")
probe(client(), "noacct+wronghdr", headers={"X-Sentinel-App": "x" * 43})
probe(client(), "noacct+header+extra", EXTRA, hdr)
for m in ("head", "post", "options", "put", "delete"):
    out[f"noacct+header {m} /openapi.json"] = snap(getattr(client(), m)("/openapi.json", headers=hdr))
    out[f"noacct+header {m} /docs"] = snap(getattr(client(), m)("/docs", headers=hdr))
c = client()
out["noacct+header /api/status"] = {**snap(c.get("/api/status", headers=hdr)), "json": c.get("/api/status", headers=hdr).json()}
out["noacct+header /login"] = snap(c.get("/login", headers=hdr))
out["noacct+header /api/auth/me"] = {**snap(c.get("/api/auth/me", headers=hdr)), "json": c.get("/api/auth/me", headers=hdr).json()}
out["noacct+header /api/settings"] = snap(c.get("/api/settings", headers=hdr))
out["noacct+header /"] = snap(c.get("/", headers=hdr))

# --- accounts
for name, role in (("vic", "viewer"), ("opal", "operator"), ("ada", "admin")):
    auth.create_user(name, PW, role)
signed = {}
for name in ("vic", "opal", "ada"):
    c = client()
    r = c.post("/api/auth/login", json={"username": name, "password": PW, "remember": False})
    assert r.status_code == 200, (name, r.status_code)
    signed[name] = c
for name, c in signed.items():
    probe(c, name)
    probe(c, name + "+header+extra", EXTRA, hdr)
    out[f"{name} /api/auth/me"] = {**snap(c.get("/api/auth/me")), "json": c.get("/api/auth/me").json()}
out["ada /api/settings"] = snap(signed["ada"].get("/api/settings"))
out["ada /api/status"] = snap(signed["ada"].get("/api/status"))
out["vic /"] = snap(signed["vic"].get("/"))
out["ada head /openapi.json"] = snap(signed["ada"].head("/openapi.json"))
out["ada post /openapi.json"] = snap(signed["ada"].post("/openapi.json"))
probe(client(), "anon")
probe(client(), "anon+header", headers=hdr)
out["anon /login"] = snap(client().get("/login"))
out["anon /api/status"] = snap(client().get("/api/status"))
out["anon /api/settings"] = snap(client().get("/api/settings"))
auth.set_config({"bypass_cidrs": ["127.0.0.0/8", "192.168.1.0/24"], "bypass_role": "viewer"})
# "bypass" is loopback: with the secret unset it is a bypass viewer; with the secret set SEC-a/U-12 ignore bypass_cidrs
# for loopback peers, so it is anonymous (see "loopback" expectations below). "lan" is a non-loopback peer inside the
# bypass CIDR: a bypass viewer in both modes. (Logged frozen-test change, docs/mac/FROZEN.md.)
probe(client("127.0.0.1"), "bypass")
probe(client("127.0.0.1"), "bypass+header", headers=hdr)
out["bypass /api/auth/me"] = {**snap(client("127.0.0.1").get("/api/auth/me")), "json": client("127.0.0.1").get("/api/auth/me").json()}
probe(client("192.168.1.50"), "lan")
probe(client("192.168.1.50"), "lan+header", headers=hdr)
out["lan /api/auth/me"] = {**snap(client("192.168.1.50").get("/api/auth/me")), "json": client("192.168.1.50").get("/api/auth/me").json()}
print("RESULT " + json.dumps(out))
'''


def run_child(secret_set):
    scratch = tempfile.mkdtemp(prefix="sentinel-docs-closed-")
    env = {k: v for k, v in os.environ.items()
           if not k.startswith("SENTINEL_") and k not in ("DOCS_TEST_SECRET_COPY",)}
    env["SENTINEL_DATA"] = scratch
    env["DOCS_TEST_SECRET_COPY"] = SECRET
    if secret_set:
        env["SENTINEL_APP_SECRET"] = SECRET
    try:
        p = subprocess.run([PY, "-c", CHILD], cwd=ROOT, env=env, capture_output=True, text=True, timeout=120)
    finally:
        shutil.rmtree(scratch, ignore_errors=True)
    for line in p.stdout.splitlines():
        if line.startswith("RESULT "):
            return json.loads(line[7:])
    print("child failed:", p.returncode, (p.stdout + p.stderr)[-1500:].replace(SECRET, "<secret>"))
    return None


def main():
    # ---------------------------------------------------------------- secret unset: closed too (U-88)
    u = run_child(False)
    check("unset: child built the app", u is not None)
    if u:
        check("unset: appsecret is disabled", u["enabled"] is False)
        check("unset: FastAPI built with docs_url, redoc_url and openapi_url all None",
              (u["docs_url"], u["redoc_url"], u["openapi_url"]) == (None, None, None),
              {k: u[k] for k in ("docs_url", "redoc_url", "openapi_url")})
        for p in PATHS:
            r = u[f"noacct+nohdr {p}"]
            check(f"unset, no accounts: {p} -> 404, no schema", r["status"] == 404 and not r["paths"] and not r["openapi"], r)
            check(f"unset, accounts, signed out: {p} -> 302 /login?next=",
                  u[f"anon {p}"]["status"] == 302 and u[f"anon {p}"]["location"] == "/login?next=" + p.replace("/", "%2F"), u[f"anon {p}"])
            for who in ("vic", "opal", "ada"):
                r = u[f"{who} {p}"]
                check(f"unset, {who}: {p} -> 404, no schema", r["status"] == 404 and not r["paths"] and not r["openapi"], r)
            r = u[f"bypass {p}"]
            check(f"unset, trusted-network bypass: {p} -> 404, no schema",
                  r["status"] == 404 and not r["paths"] and not r["openapi"], r)
        check("unset: /openapi.json does not carry the schema (paths)", not u["noacct+nohdr /openapi.json"]["paths"])
        check("unset: /docs/oauth2-redirect is not served (404)", u["vic+header+extra /docs/oauth2-redirect"]["status"] == 404,
              u["vic+header+extra /docs/oauth2-redirect"])
        check("unset: rest of the API unaffected", u["noacct+header /api/status"]["status"] == 200
              and u["ada /api/settings"]["status"] == 200 and u["anon /api/settings"]["status"] == 401)

    # ---------------------------------------------------------------- secret set: closed to everyone
    s = run_child(True)
    check("set: child built the app", s is not None)
    if not s:
        return
    check("set: appsecret is enabled (secret read before the app was built)", s["enabled"] is True)
    check("set: FastAPI built with docs_url, redoc_url and openapi_url all None",
          (s["docs_url"], s["redoc_url"], s["openapi_url"]) == (None, None, None), {k: s[k] for k in ("docs_url", "redoc_url", "openapi_url")})
    check("set: no docs/schema route is registered", s["routes"] == [], s["routes"])

    for p in PATHS:
        for who in ("noacct+header", "vic", "opal", "ada"):
            r = s[f"{who} {p}"]
            check(f"set, {who}: {p} -> 404", r["status"] == 404, r)
            check(f"set, {who}: {p} body has no schema", not r["paths"] and not r["openapi"], r)
        # anonymous with no accounts: today the gate hands out the no-accounts admin (404 from the missing route);
        # once the header gate lands (U-12) it is the gate's redirect/401. Either way never 200, never the schema.
        for who in ("noacct+nohdr", "noacct+wronghdr"):
            r = s[f"{who} {p}"]
            check(f"set, {who}: {p} never 200, no schema, 302/401/404", r["status"] in (302, 401, 404) and not r["paths"] and not r["openapi"], r)
        r = s[f"anon {p}"]
        check(f"set, accounts, signed out: {p} -> gate's 302 to /login", r["status"] == 302 and (r["location"] or "").startswith("/login"), r)
        r = s[f"anon+header {p}"]
        check(f"set, accounts, signed out + header: {p} is not served", r["status"] in (302, 401, 404) and not r["paths"], r)
        r = s[f"lan {p}"]
        check(f"set, trusted-network bypass (non-loopback peer): {p} -> 404", r["status"] == 404 and not r["paths"] and not r["openapi"], r)
        r = s[f"lan+header {p}"]
        check(f"set, trusted-network bypass (non-loopback peer) + header: {p} -> 404", r["status"] == 404 and not r["paths"], r)
        # SEC-a: with the secret set, bypass_cidrs are ignored for loopback peers, so this is anonymous (gate 302), never 200.
        for k in ("bypass", "bypass+header"):
            r = s[f"{k} {p}"]
            check(f"set, loopback peer inside bypass CIDR ({k}): {p} is anonymous (302 /login or 404), never 200, no schema",
                  r["status"] in (302, 404) and not r["paths"] and not r["openapi"]
                  and (r["status"] != 302 or (r["location"] or "").startswith("/login")), r)

    served = [k for k, v in s.items() if isinstance(v, dict) and v.get("status") == 200
              and (v.get("paths") or (("/docs" in k or "/redoc" in k or "openapi" in k) and v.get("openapi")))]
    check("set: nothing under any probed caller serves the schema or docs page (200)", not served, served)
    for who in ("noacct+header", "vic", "opal", "ada"):
        pre = who + "+header+extra" if who != "noacct+header" else who + "+extra"
        for p in ("/openapi.json/", "/api/openapi.json", "/docs/", "/redoc/", "/docs/oauth2-redirect", "/docs/index.html",
                  "/openapi.yaml", "/api/docs", "/api/redoc", "/openapi.json?x=1"):
            r = s.get(f"{pre} {p}")
            # unmapped /api/ paths answer 403 to non-admins from the gate itself (fail closed to admin); never 200
            okst = (404,) if who in ("noacct+header", "ada") or not p.startswith("/api/") else (403, 404)
            check(f"set, {who}: alternate {p} -> {'/'.join(map(str, okst))} and no schema",
                  bool(r) and r["status"] in okst and not r["paths"], r)
    for m in ("head", "post", "options", "put", "delete"):
        for p in ("/openapi.json", "/docs"):
            r = s[f"noacct+header {m} {p}"]
            check(f"set, no accounts + header: {m.upper()} {p} not served", r["status"] != 200 and not r["paths"], r)
    for k in ("ada head /openapi.json", "ada post /openapi.json"):
        check(f"set, {k}: not 200", s[k]["status"] != 200 and not s[k]["paths"], s[k])

    # ---------------------------------------------------------------- the rest of the API is unaffected
    r = s["noacct+header /api/status"]
    check("set: GET /api/status still answers 200 with go2rtc", r["status"] == 200 and "go2rtc" in r["json"], r)
    check("set: GET /login still served", s["noacct+header /login"]["status"] == 200 and s["anon /login"]["status"] == 200)
    check("set: GET /api/auth/me for the admin still says admin", s["ada /api/auth/me"]["json"].get("role") == "admin", s["ada /api/auth/me"])
    check("set: viewer /api/auth/me still viewer", s["vic /api/auth/me"]["json"].get("role") == "viewer")
    check("set: admin GET /api/settings still 200", s["ada /api/settings"]["status"] == 200, s["ada /api/settings"])
    check("set: signed-out GET /api/settings still 401", s["anon /api/settings"]["status"] == 401, s["anon /api/settings"])
    check("set: the app shell still served to a viewer (GET / 200)", s["vic /"]["status"] == 200, s["vic /"])
    check("set: no-accounts + header: GET / still served", s["noacct+header /"]["status"] == 200, s["noacct+header /"])
    check("set: bypass viewer (non-loopback peer) still a viewer", s["lan /api/auth/me"]["json"].get("role") == "viewer", s["lan /api/auth/me"])
    check("set: loopback peer in bypass CIDR is anonymous, not a bypass viewer",
          s["bypass /api/auth/me"]["json"].get("via") == "anon" and s["bypass /api/auth/me"]["json"].get("role") is None, s["bypass /api/auth/me"])

    print(f"\n{sum(PASS)}/{len(PASS)} passed")
    return all(PASS)


if __name__ == "__main__":
    sys.exit(0 if main() else 1)
