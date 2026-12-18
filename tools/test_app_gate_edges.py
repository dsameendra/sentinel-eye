"""Edge cases of the app-secret gate that the HTTP matrix cannot reach (U-12 follow-up).

The Starlette TestClient always supplies a client address, so tools/test_app_gate_http.py never sees a request
whose `client` is None (a unix-socket or odd ASGI server). This file builds Requests from a raw scope without
"client", and calls the loopback helper directly. Child interpreters per secret configuration (appsecret reads
its environment once at import); scratch SENTINEL_DATA; the secret is random per run and never printed.

   .venv/bin/python3 tools/test_app_gate_edges.py
"""
import json
import os
import secrets
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
PW = "correct horse battery"
DUMMY = "D" * 43

# helper -> expected, per the spec (loopback = 127.0.0.0/8, ::1, and the IPv4-mapped form of 127/8)
LOOPBACK_CASES = [("", False), ("garbage", False), ("::ffff:127.0.0.1", True), ("127.0.0.5", True),
                  ("::1", True), ("10.0.0.1", False), ("127.0.0.1", True), ("::ffff:10.0.0.1", False),
                  ("192.168.1.50", False), ("::2", False)]

# What origin/macapp (before U-12) gives for a request with no client address: (via, role), or EXC:<type>.
# Computed once in a scratch copy of origin/macapp with the same scenarios below.
EXPECT_UNSET = {
    "NA/absent": ["none", "admin"],
    "NA/correct": ["none", "admin"],
    "ACC/none/absent": ["anon", None],
    "ACC/none/correct": ["anon", None],
    "ACC/all/absent": ["anon", None],
    "ACC/all/correct": ["anon", None],
}
# With the secret set (SEC-a): no accounts needs the matching header; accounts: header grants nothing.
EXPECT_SET = {
    "NA/absent": ["anon", None],
    "NA/correct": ["none", "admin"],
    "ACC/none/absent": ["anon", None],
    "ACC/none/correct": ["anon", None],
    "ACC/all/absent": ["anon", None],
    "ACC/all/correct": ["anon", None],
}


def child():
    probe = os.environ.pop("GATE_TEST_HDR")
    sys.path.insert(0, os.path.join(ROOT, "app"))
    import appsecret
    enabled = appsecret.enabled()
    import auth
    import auth_api
    import server  # noqa: F401  (same import order as the app)
    from starlette.requests import Request

    out = {"enabled": enabled, "helper": {}, "obs": {}}
    for host, _ in LOOPBACK_CASES:
        try:
            out["helper"][host] = bool(auth_api._is_loopback(host))
        except Exception as e:
            out["helper"][host] = "EXC:" + type(e).__name__

    def req(header):
        hdrs = [(b"x-sentinel-app", probe.encode())] if header else []
        # no "client" key at all: Request.client is None
        return Request({"type": "http", "method": "GET", "path": "/api/auth/me", "query_string": b"",
                        "headers": hdrs, "scheme": "http", "server": ("127.0.0.1", 8007)})

    def obs(key, header):
        r = req(header)
        assert r.client is None
        try:
            p = auth_api.principal_for(r)
            out["obs"][key] = [p.via, p.role or None]
        except Exception as e:
            out["obs"][key] = "EXC:" + type(e).__name__

    obs("NA/absent", False)
    obs("NA/correct", True)
    auth.create_user("alice", PW, "admin")
    for cfg, cidrs in (("none", []), ("all", ["0.0.0.0/0", "::/0"])):
        auth.set_config({"bypass_cidrs": cidrs, "bypass_role": "viewer"})
        obs(f"ACC/{cfg}/absent", False)
        obs(f"ACC/{cfg}/correct", True)
    print("EDGE_OBS " + json.dumps(out))


PASS = []


def check(name, ok, extra=""):
    ok = bool(ok)
    PASS.append(ok)
    print(("PASS " if ok else "FAIL ") + name + (f"  [{extra}]" if extra else ""))


def run_child(secret_on, secret):
    data = tempfile.mkdtemp(prefix="se-app-edges-")
    env = {k: v for k, v in os.environ.items()
           if k not in ("SENTINEL_APP_SECRET", "SENTINEL_APP_MODE", "SENTINEL_ADMIN_PASSWORD")}
    env["SENTINEL_DATA"] = data
    env["GATE_TEST_HDR"] = secret if secret_on else DUMMY
    if secret_on:
        env["SENTINEL_APP_SECRET"] = secret
    p = subprocess.run([sys.executable, os.path.abspath(__file__), "--child"], cwd=ROOT, env=env,
                       capture_output=True, text=True, timeout=300)
    leaked = secret in p.stdout or secret in p.stderr
    line = next((l for l in p.stdout.splitlines() if l.startswith("EDGE_OBS ")), None)
    return p, (json.loads(line[9:]) if line else None), leaked


def main():
    if "--child" in sys.argv:
        child()
        return
    secret = secrets.token_urlsafe(32)
    for secret_on, expect in ((False, EXPECT_UNSET), (True, EXPECT_SET)):
        tag = "set" if secret_on else "unset"
        p, r, leaked = run_child(secret_on, secret)
        check(f"{tag} child ran", r is not None and p.returncode == 0,
              (p.stderr or "")[-300:].replace(secret, "<secret>"))
        check(f"{tag}: the secret never appears in the child's output", not leaked)
        if r is None:
            continue
        check(f"{tag}: appsecret.enabled() is {secret_on}", r["enabled"] is secret_on)
        for host, want in LOOPBACK_CASES:
            check(f"{tag}: _is_loopback({host!r}) is {want}", r["helper"].get(host) is want,
                  f"got {r['helper'].get(host)}")
        for key, want in expect.items():
            check(f"{tag}: principal_for with no client address, {key}: {want}", r["obs"].get(key) == want,
                  f"got {r['obs'].get(key)}")
    print(f"\n{sum(PASS)}/{len(PASS)} passed")
    sys.exit(0 if all(PASS) else 1)


if __name__ == "__main__":
    main()
