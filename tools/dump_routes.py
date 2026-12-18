"""Dump the HTTP/WebSocket route manifests the macOS app's client is tested against (U-20, AC-224/AC-904).

Writes routes.json (SENTINEL_APP_SECRET unset) and routes_secret.json (set; adds the conditional, public
GET /api/app/hello). Each manifest is built by a child process running the live app against a scratch
SENTINEL_DATA that this script creates and deletes: the real data/ is never read, created or changed,
whatever SENTINEL_DATA the caller exported.

    .venv/bin/python3 tools/dump_routes.py [--out DIR | --check [--fixtures DIR]]
"""
import argparse
import json
import os
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
FIXTURES = os.path.join(ROOT, "mac", "SentinelCore", "Tests", "Fixtures")
DOCS = ("/docs", "/redoc", "/openapi.json", "/docs/oauth2-redirect")

CHILD = r'''
import json, sys
sys.path.insert(0, "app")
import server, auth_api
DOCS = %r
routes, sockets = [], []
def walk(rs, prefix=""):
    for r in rs:
        n = r.__class__.__name__
        if n == "_IncludedRouter":
            walk(r.original_router.routes, prefix + (r.include_context.prefix or "")); continue
        if n == "Mount":
            continue
        p = prefix + r.path
        if p in DOCS:
            continue
        if n in ("APIWebSocketRoute", "WebSocketRoute"):
            sockets.append(p); continue
        for m in sorted(getattr(r, "methods", None) or []):
            if m in ("HEAD", "OPTIONS"):
                continue
            routes.append({"method": m, "path": p, "role": auth_api.required_role(m, p) or "public"})
walk(server.app.routes)
print(json.dumps({"routes": routes, "websockets": sockets}))
''' % (DOCS,)


def child(secret):
    with tempfile.TemporaryDirectory() as scratch:
        env = {k: v for k, v in os.environ.items() if k not in ("SENTINEL_DATA", "SENTINEL_APP_SECRET")}
        env["SENTINEL_DATA"] = scratch
        if secret:
            env["SENTINEL_APP_SECRET"] = "x" * 43   # shape only; never a real secret
        r = subprocess.run([sys.executable, "-c", CHILD], cwd=ROOT, env=env, capture_output=True, text=True, timeout=120)
    if r.returncode != 0:
        sys.exit("route dump failed:\n" + r.stderr[-800:])
    return json.loads(r.stdout.strip().splitlines()[-1])


def manifest(secret):
    d = child(secret)
    routes = sorted(d["routes"], key=lambda r: (r["path"], r["method"]))
    if secret:
        for r in routes:
            if (r["method"], r["path"]) == ("GET", "/api/app/hello"):
                r["conditional"] = True
    return {"routes": routes, "websockets": [{"path": p} for p in sorted(d["websockets"])]}


def fresh():
    return {"routes.json": manifest(False), "routes_secret.json": manifest(True)}


def render(doc):
    return json.dumps(doc, indent=2, sort_keys=True) + "\n"


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--check", action="store_true")
    ap.add_argument("--out")
    ap.add_argument("--fixtures", default=FIXTURES)
    a = ap.parse_args()
    docs = fresh()
    if a.check:
        bad = []
        for name, doc in docs.items():
            try:
                with open(os.path.join(a.fixtures, name)) as f:
                    have = json.load(f)
            except (OSError, ValueError):
                have = None
            if have != doc:
                bad.append(name)
        if bad:
            sys.exit("stale or missing route fixtures: %s. Regenerate with: .venv/bin/python3 tools/dump_routes.py" % ", ".join(bad))
        print("route fixtures are current")
        return
    out = a.out or FIXTURES
    os.makedirs(out, exist_ok=True)
    for name, doc in docs.items():
        with open(os.path.join(out, name), "w") as f:
            f.write(render(doc))


if __name__ == "__main__":
    main()
