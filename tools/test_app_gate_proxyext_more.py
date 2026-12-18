"""Prefix rule for x-forwarded-* on the app-secret admin path (U-12 mutation follow-up).

With the secret set and no accounts, a valid X-Sentinel-App plus a header whose NAME STARTS WITH "x-forwarded-" is
anonymous; a header that only contains that text later in its name (Foo-X-Forwarded-Bar) is not refused. Pins
startswith against `in`. Child interpreters per secret configuration; the secret is random and never printed.

   .venv/bin/python3 tools/test_app_gate_proxyext_more.py
"""
import json
import os
import secrets
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
DUMMY = "D" * 43
CASES = {"prefix": "X-Forwarded-Bar", "prefix_lower": "x-forwarded-bar", "infix": "Foo-X-Forwarded-Bar",
         "infix_lower": "foo-x-forwarded-bar", "suffix": "Bar-x-forwarded-"}


def child():
    probe = os.environ.pop("GATE_TEST_HDR")
    sys.path.insert(0, os.path.join(ROOT, "app"))
    import appsecret
    import auth_api
    import server  # noqa: F401
    from starlette.requests import Request
    out = {"enabled": appsecret.enabled(), "obs": {}}
    for k, name in CASES.items():
        hdrs = [(b"x-sentinel-app", probe.encode()), (name.lower().encode(), b"1")]
        r = Request({"type": "http", "method": "GET", "path": "/", "query_string": b"", "headers": hdrs,
                     "scheme": "http", "server": ("127.0.0.1", 8007), "client": ("127.0.0.1", 5)})
        p = auth_api.principal_for(r)
        out["obs"][k] = [p.via, p.role or None]
    print("PREFIX_OBS " + json.dumps(out))


PASS = []


def check(name, ok, extra=""):
    PASS.append(bool(ok))
    print(("PASS " if ok else "FAIL ") + name + (f"  [{extra}]" if extra else ""))


def run_child(secret_on, secret):
    env = {k: v for k, v in os.environ.items()
           if k not in ("SENTINEL_APP_SECRET", "SENTINEL_APP_MODE", "SENTINEL_ADMIN_PASSWORD")}
    env["SENTINEL_DATA"] = tempfile.mkdtemp(prefix="se-app-prefix-")
    env["GATE_TEST_HDR"] = secret if secret_on else DUMMY
    if secret_on:
        env["SENTINEL_APP_SECRET"] = secret
    p = subprocess.run([sys.executable, os.path.abspath(__file__), "--child"], cwd=ROOT, env=env,
                       capture_output=True, text=True, timeout=300)
    line = next((l for l in p.stdout.splitlines() if l.startswith("PREFIX_OBS ")), None)
    return p, (json.loads(line[11:]) if line else None), (secret in p.stdout or secret in p.stderr)


def main():
    if "--child" in sys.argv:
        child()
        return
    secret = secrets.token_urlsafe(32)
    for secret_on in (False, True):
        tag = "set" if secret_on else "unset"
        p, r, leaked = run_child(secret_on, secret)
        check(f"{tag} child ran", r is not None and p.returncode == 0, (p.stderr or "")[-300:].replace(secret, "<secret>"))
        check(f"{tag}: the secret never appears in the child's output", not leaked)
        if r is None:
            continue
        check(f"{tag}: appsecret.enabled() is {secret_on}", r["enabled"] is secret_on)
        for k, name in CASES.items():
            refused = secret_on and k.startswith("prefix")
            want = ["anon", None] if refused else ["none", "admin"]
            check(f"{tag}: header {name} -> {want[0]}", r["obs"][k] == want, f"got {r['obs'][k]}")
    print(f"\n{sum(PASS)}/{len(PASS)} passed")
    sys.exit(0 if all(PASS) else 1)


if __name__ == "__main__":
    main()
