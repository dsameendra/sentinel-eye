"""Extra proxy-style headers on the app-secret admin path (U-12 red-team follow-up, defence in depth).

With the Mac app's secret set and no accounts, a request with the matching X-Sentinel-App header is the admin
unless it also carries a proxy-style header. Beyond auth.PROXY_HEADERS the refusal list is: X-Original-Forwarded-For,
X-Cluster-Client-IP, Fastly-Client-IP, X-Forwarded-Host, X-Forwarded-Proto, X-Forwarded-Server, Forwarded-For, Via,
and any header whose name starts with "x-forwarded-" (case-insensitive). auth.PROXY_HEADERS itself must NOT change
(bypass_role uses it for everyone), so with accounts and the secret set or unset a Via header still leaves a bypass
network's role in place. With the secret unset and no accounts nothing changes: the admin, whatever headers come.
Child interpreters per secret configuration; scratch SENTINEL_DATA; the secret is random and never printed.

   .venv/bin/python3 tools/test_app_gate_proxyext.py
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
LAN = "192.168.1.50"

EXTRA = ["X-Original-Forwarded-For", "X-Cluster-Client-IP", "Fastly-Client-IP", "X-Forwarded-Host",
         "X-Forwarded-Proto", "X-Forwarded-Server", "Forwarded-For", "Via",
         "X-Forwarded-Port", "X-Forwarded-Prefix", "X-Forwarded-Anything-Else", "x-forwarded-for-lower",
         "X-FORWARDED-UPPER", "via", "VIA"]
# names that merely look similar must not trigger the refusal
NEAR_MISS = ["X-Forwarded", "X-Via", "Viax", "X-Forward-Host", "Xforwarded-Host"]
KNOWN_OLD = ["Forwarded", "X-Forwarded-For", "X-Real-IP", "CF-Connecting-IP", "True-Client-IP", "X-Client-IP"]


def child():
    probe = os.environ.pop("GATE_TEST_HDR")
    sys.path.insert(0, os.path.join(ROOT, "app"))
    import appsecret
    enabled = appsecret.enabled()
    import auth
    import auth_api
    import server
    from fastapi.testclient import TestClient

    class G:
        def status(self):
            return {}

        def up(self):
            return True

    server.state["go2rtc"] = G()
    server.db.init()
    out = {"enabled": enabled, "proxy_headers": list(auth.PROXY_HEADERS), "obs": {}}

    def me(peer, extra):
        h = [("X-Sentinel-App", probe)] + ([(extra, "x")] if extra else [])
        c = TestClient(server.app, client=(peer, 50000), follow_redirects=False, raise_server_exceptions=False)
        r = c.get("/api/auth/me", headers=h)
        j = r.json() if r.status_code == 200 else {}
        return [r.status_code, j.get("via"), j.get("role")]

    def cells(prefix, peer):
        out["obs"][f"{prefix}/none"] = me(peer, None)
        for n in EXTRA + NEAR_MISS + KNOWN_OLD:
            out["obs"][f"{prefix}/{n}"] = me(peer, n)

    cells("NA", "127.0.0.1")
    cells("NAlan", LAN)
    auth.create_user("alice", PW, "admin")
    auth.set_config({"bypass_cidrs": ["192.168.1.0/24"], "bypass_role": "viewer"})
    cells("ACC", LAN)
    print("PROXYEXT_OBS " + json.dumps(out))


PASS = []


def check(name, ok, extra=""):
    ok = bool(ok)
    PASS.append(ok)
    print(("PASS " if ok else "FAIL ") + name + (f"  [{extra}]" if extra else ""))


def run_child(secret_on, secret):
    data = tempfile.mkdtemp(prefix="se-app-proxyext-")
    env = {k: v for k, v in os.environ.items()
           if k not in ("SENTINEL_APP_SECRET", "SENTINEL_APP_MODE", "SENTINEL_ADMIN_PASSWORD")}
    env["SENTINEL_DATA"] = data
    env["GATE_TEST_HDR"] = secret if secret_on else DUMMY
    if secret_on:
        env["SENTINEL_APP_SECRET"] = secret
    p = subprocess.run([sys.executable, os.path.abspath(__file__), "--child"], cwd=ROOT, env=env,
                       capture_output=True, text=True, timeout=300)
    leaked = secret in p.stdout or secret in p.stderr
    line = next((l for l in p.stdout.splitlines() if l.startswith("PROXYEXT_OBS ")), None)
    return p, (json.loads(line[13:]) if line else None), leaked


def main():
    if "--child" in sys.argv:
        child()
        return
    secret = secrets.token_urlsafe(32)
    ADMIN = [200, "none", "admin"]
    ANON = [200, "anon", None]
    BYPASS = [200, "bypass", "viewer"]
    for secret_on in (False, True):
        tag = "set" if secret_on else "unset"
        p, r, leaked = run_child(secret_on, secret)
        check(f"{tag} child ran", r is not None and p.returncode == 0, (p.stderr or "")[-300:].replace(secret, "<secret>"))
        check(f"{tag}: the secret never appears in the child's output", not leaked)
        if r is None:
            continue
        check(f"{tag}: appsecret.enabled() is {secret_on}", r["enabled"] is secret_on)
        check(f"{tag}: auth.PROXY_HEADERS is unchanged", r["proxy_headers"] == [
            "forwarded", "x-forwarded-for", "x-real-ip", "cf-connecting-ip", "true-client-ip", "x-client-ip"])
        o = r["obs"]
        for area in ("NA", "NAlan"):
            check(f"{tag} {area}: valid header and no extra header is {'admin' if True else ''}", o[f"{area}/none"] == ADMIN,
                  f"got {o[f'{area}/none']}")
            for n in EXTRA + KNOWN_OLD:
                want = ANON if secret_on else ADMIN
                check(f"{tag} {area}: header {n} -> {want[1]}", o[f"{area}/{n}"] == want, f"got {o[f'{area}/{n}']}")
            for n in NEAR_MISS:
                check(f"{tag} {area}: look-alike header {n} does not refuse", o[f"{area}/{n}"] == ADMIN,
                      f"got {o[f'{area}/{n}']}")
        # accounts exist: PROXY_HEADERS unchanged, so only the old six strip the bypass; Via and friends do not
        for n in EXTRA + NEAR_MISS:
            check(f"{tag} ACC: bypass network keeps its role with {n}", o[f"ACC/{n}"] == BYPASS, f"got {o[f'ACC/{n}']}")
        check(f"{tag} ACC: bypass network keeps its role with no extra header", o["ACC/none"] == BYPASS)
        for n in KNOWN_OLD:
            check(f"{tag} ACC: old proxy header {n} still strips the bypass", o[f"ACC/{n}"] == ANON, f"got {o[f'ACC/{n}']}")
    print(f"\n{sum(PASS)}/{len(PASS)} passed")
    sys.exit(0 if all(PASS) else 1)


if __name__ == "__main__":
    main()
