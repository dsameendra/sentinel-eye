"""HTTP gate for the Mac app's loopback secret (U-12; docs/mac/SPEC.md SEC-a, AC-008, AC-010, AC-011).

Matrix of requests through server.app in-process (Starlette TestClient, no lifespan: no go2rtc, no DVR):
  secret unset vs set  x  no accounts vs accounts  x  X-Sentinel-App absent/correct/wrong/duplicated/empty/...
  x  peer loopback vs LAN  x  bypass_cidrs covering the peer  x  proxy headers  ->  principal and HTTP outcome.
appsecret reads its environment once at import, so every secret configuration runs in its own child interpreter
(this file with --child) with a scratch SENTINEL_DATA. The parent compares each child's observations with an
oracle written from the spec; the "unset" child is also compared with tools/fixtures/gate_baseline.json, a snapshot
taken from the unmodified code, and with a verbatim copy of the old principal_for kept below.

   .venv/bin/python3 tools/test_app_gate_http.py
   .venv/bin/python3 tools/test_app_gate_http.py --write-baseline   # only against code with no gate (unset child)

Resolved readings of the spec (see the report): a LAN peer with the matching header and no accounts is the
admin (SEC-a has no peer condition); with no accounts and no header a bypass-covered peer is anonymous
("otherwise anonymous"); IPv4-mapped ::ffff:127.0.0.1 and the admin outcome of /docs are not pinned.
The secret is random per run and is never printed.
"""
import ipaddress
import json
import os
import secrets
import subprocess
import sys
import tempfile
import types

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
BASELINE = os.path.join(HERE, "fixtures", "gate_baseline.json")
PW = "correct horse battery"
DUMMY = "D" * 43   # the "correct" header value in unset runs: a made-up value, never a real secret
PROXY = ("forwarded", "x-forwarded-for", "x-real-ip", "cf-connecting-ip", "true-client-ip", "x-client-ip")
LOOPBACKS = ["127.0.0.1", "127.0.0.5", "::1"]
LAN_IN = "192.168.1.50"       # inside the LAN bypass networks below
LAN_OUT = "10.0.0.7"          # inside none of them
PEERS = LOOPBACKS + [LAN_IN, LAN_OUT]
# bypass configurations: name -> (cidrs, role)
CFGS = {
    "none": ([], "viewer"),
    "loop": (["127.0.0.0/8", "::1/128"], "viewer"),
    "lan": (["192.168.1.0/24"], "operator"),
    "lanv": (["192.168.1.0/24"], "viewer"),
    "all": (["0.0.0.0/0", "::/0"], "viewer"),
}
NA_CFGS = ["none", "all"]          # with no accounts the bypass config must change nothing
ACC_CFGS = ["none", "loop", "lan", "lanv", "all"]
ROUTES = [  # name, method, path, role needed (None = public, "page" = non-API page that needs viewer)
    ("me", "GET", "/api/auth/me", None),
    ("status", "GET", "/api/status", None),
    ("settings_get", "GET", "/api/settings", "viewer"),
    ("settings_put", "PUT", "/api/settings", "admin"),
    ("events", "GET", "/api/timeline/events", "operator"),
    ("users_post", "POST", "/api/auth/admin/users", "admin"),
    ("root", "GET", "/", "viewer"),
    ("docs", "GET", "/docs", "viewer"),
]
RANK = {"viewer": 1, "operator": 2, "admin": 3}


def header_variants(c):
    """name -> (headers list, is_exactly_one_matching_header)."""
    flip_last = c[:-1] + ("A" if c[-1] != "A" else "B")
    flip_first = ("A" if c[0] != "A" else "B") + c[1:]
    return {
        "absent": ([], False),
        "correct": ([("X-Sentinel-App", c)], True),
        "lowercase_name": ([("x-sentinel-app", c)], True),
        "wrong_last": ([("X-Sentinel-App", flip_last)], False),
        "wrong_first": ([("X-Sentinel-App", flip_first)], False),
        "prefix": ([("X-Sentinel-App", c[:-1])], False),
        "longer": ([("X-Sentinel-App", c + "x")], False),
        "trailing_space": ([("X-Sentinel-App", c + " ")], False),
        "leading_space": ([("X-Sentinel-App", " " + c)], False),
        "empty": ([("X-Sentinel-App", "")], False),
        "wrong_name": ([("X-Sentinel-Apps", c)], False),
        "dup_cc": ([("X-Sentinel-App", c), ("X-Sentinel-App", c)], False),
        "dup_cw": ([("X-Sentinel-App", c), ("X-Sentinel-App", flip_last)], False),
        "dup_wc": ([("X-Sentinel-App", flip_last), ("X-Sentinel-App", c)], False),
        "comma_joined": ([("X-Sentinel-App", c + ", " + c)], False),
        "non_ascii": ([("X-Sentinel-App", "\u00e9".encode("utf-8") * len(c))], False),
    }


def is_loop(peer):
    return ipaddress.ip_address(peer).is_loopback and peer in LOOPBACKS


def in_cfg(peer, cfg):
    cidrs, _ = CFGS[cfg]
    return any(ipaddress.ip_address(peer) in ipaddress.ip_network(n) for n in cidrs)


# ---------------------------------------------------------------------------------------------- the oracle

def expected_principal(secret_on, accounts, cookie, peer, cfg, proxy, hdr_ok):
    """(via, role) per SEC-a. cookie is None or the role of a valid session."""
    if not accounts:
        if secret_on and not (hdr_ok and not proxy):
            return ("anon", None)
        return ("none", "admin")
    if cookie:
        return ("session", cookie)
    if proxy:
        return ("anon", None)
    if secret_on and is_loop(peer):
        return ("anon", None)
    if in_cfg(peer, cfg):
        return ("bypass", CFGS[cfg][1])
    return ("anon", None)


def expected_outcome(route, via, role, limited):
    """admit / anon / forbidden / 2fa for the gate (not the handler)."""
    name, method, path, need = route
    if need is None:
        return "admit"
    if via == "anon":
        return "anon"
    if limited and path.startswith("/api/") and not path.startswith("/api/auth/me"):
        return "2fa"
    return "admit" if RANK[role] >= RANK[need] else "forbidden"


def classify(o):
    """Normalised observation -> admit / anon / forbidden / 2fa."""
    s, code, loc = o["s"], o.get("code"), o.get("loc")
    if s == 401 and code == "auth_required":
        return "anon"
    if s == 302 and loc and loc.startswith("/login?next="):
        return "anon"
    if s == 403 and code == "2fa_required":
        return "2fa"
    if s == 403 and code == "forbidden":
        return "forbidden"
    if s in (401, 403, 302):
        return "other-deny:%s" % s
    return "admit"


# ---------------------------------------------------------------------------- the old principal_for, verbatim

def reference_principal_for(auth, conn, cookie_name, peer_fn):
    """Today's auth_api.principal_for (before U-12), kept to prove unset behaves identically."""
    if not auth.enabled():
        return ("none", "admin")
    token = conn.cookies.get(cookie_name)
    if token:
        got = auth.lookup_session(token)
        if got:
            s, u = got
            return ("session", u["role"])
    role = auth.bypass_role(peer_fn(conn), conn.headers, auth.get_config())
    if role:
        return ("bypass", role)
    return ("anon", "")


# ---------------------------------------------------------------------------------------------- child side

def child():
    probe = os.environ.pop("GATE_TEST_HDR")
    sys.path.insert(0, os.path.join(ROOT, "app"))
    import appsecret   # flat name; pops SENTINEL_APP_SECRET; must come before server
    enabled = appsecret.enabled()
    import auth
    import auth_api
    import server
    from fastapi.testclient import TestClient
    from starlette.datastructures import Headers

    class FakeGo2rtc:
        def status(self):
            return {"cam1": {"producers": []}}

        def up(self):
            return True

    server.state["go2rtc"] = FakeGo2rtc()
    server.db.init()
    obs = {}
    clients = {}

    def cl(peer):
        if peer not in clients:
            clients[peer] = TestClient(server.app, client=(peer, 50000), follow_redirects=False,
                                       raise_server_exceptions=False)
        return clients[peer]

    def send(peer, method, path, headers=(), cookie=None, body=None):
        h = list(headers)
        if cookie:
            h.append(("Cookie", "%s=%s" % (auth_api.COOKIE, cookie)))
        kw = {"json": body} if body is not None else {}
        r = cl(peer).request(method, path, headers=h, **kw)
        cl(peer).cookies.clear()
        o = {"s": r.status_code}
        if r.headers.get("location"):
            o["loc"] = r.headers["location"]
        try:
            j = r.json()
        except Exception:
            j = None
        if isinstance(j, dict):
            if "code" in j:
                o["code"] = j["code"]
            if path == "/api/status":
                o["keys"] = sorted(j)
            if path == "/api/auth/me":
                o["me"] = [j.get("auth_enabled"), j.get("via"), j.get("role"), j.get("limited")]
        o["set_cookie"] = "set-cookie" in r.headers
        return o

    def principal_obs(peer, headers, cookie, proxy_hdrs):
        """principal_for called directly on a conn shaped like a Request."""
        raw = [(k.lower().encode(), v if isinstance(v, bytes) else v.encode()) for k, v in list(headers) + list(proxy_hdrs)]
        conn = types.SimpleNamespace(cookies={auth_api.COOKIE: cookie} if cookie else {},
                                     client=types.SimpleNamespace(host=peer), headers=Headers(raw=raw))
        p = auth_api.principal_for(conn)
        got = (p.via, p.role or None)
        out = {"pf": list(got)}
        if not enabled:
            ref = reference_principal_for(auth, conn, auth_api.COOKIE, auth_api.peer)
            out["ref"] = [ref[0], ref[1] or None]
        return out

    hv = header_variants(probe)
    proxy_vals = {"forwarded": "for=203.0.113.9", "x-forwarded-for": "203.0.113.9", "x-real-ip": "203.0.113.9",
                  "cf-connecting-ip": "203.0.113.9", "true-client-ip": "203.0.113.9", "x-client-ip": "203.0.113.9"}

    def setcfg(name):
        cidrs, role = CFGS[name]
        auth.set_config({"bypass_cidrs": cidrs, "bypass_role": role, "trusted_proxies": []})

    def me_cell(key, peer, hname, cookie, proxy=None):
        headers = hv[hname][0]
        ph = [(proxy, proxy_vals[proxy])] if proxy else []
        o = send(peer, "GET", "/api/auth/me", headers + ph, cookie)
        o.update(principal_obs(peer, headers, cookie, ph))
        obs[key] = o

    def route_cell(key, peer, route, hname, cookie, body):
        _, method, path, _n = route
        obs[key] = send(peer, method, path, hv[hname][0], cookie, body if method in ("PUT", "POST") else None)

    # ---- phase NA: no accounts
    assert not auth.enabled()
    settings_body = {}
    g = send("127.0.0.1", "GET", "/api/settings", hv["correct"][0])
    if g["s"] == 200:
        settings_body = cl("127.0.0.1").get("/api/settings", headers=hv["correct"][0]).json()
    bodies = {"settings_put": settings_body,
              # too-short password: gets past the gate to the handler, which refuses it (422); no account is created
              "users_post": {"username": "zed", "password": "short", "role": "viewer"}}
    for cfg in NA_CFGS:
        setcfg(cfg)
        for peer in PEERS:
            for hname in hv:
                me_cell("NA/prin/%s/%s/%s" % (cfg, peer, hname), peer, hname, None)
            for pname in PROXY:
                me_cell("NA/prin/%s/%s/correct+%s" % (cfg, peer, pname), peer, "correct", None, pname)
                me_cell("NA/prin/%s/%s/absent+%s" % (cfg, peer, pname), peer, "absent", None, pname)
        for peer in (LOOPBACKS[0], LAN_IN):
            for route in ROUTES:
                for hname in hv:
                    route_cell("NA/%s/%s/%s/%s" % (route[0], cfg, peer, hname), peer, route, hname, None,
                               bodies.get(route[0]))
    # trusted proxy network covering the peer must not let a proxied request be the no-accounts admin
    auth.set_config({"bypass_cidrs": [], "trusted_proxies": ["127.0.0.0/8"]})
    me_cell("NA/prin/trusted/127.0.0.1/correct+x-forwarded-for", "127.0.0.1", "correct", None, "x-forwarded-for")
    setcfg("none")
    obs["NA/enabled_before_create"] = {"v": auth.enabled()}

    # ---- first admin through the API (needs the secret when set); this ends the no-accounts phase
    first = send("127.0.0.1", "POST", "/api/auth/admin/users", hv["correct"][0],
                 body={"username": "alice", "password": PW, "role": "admin"})
    obs["FIRST/create"] = {"s": first["s"], "set_cookie": first["set_cookie"], "enabled_after": auth.enabled()}

    # ---- phase ACC
    users = {}
    for name, role in (("alice", "admin"), ("bob", "operator"), ("vic", "viewer")):
        u = auth.get_user_by_name(name) or auth.create_user(name, PW, role)
        users[role] = u
    tokens = {
        "viewer": auth.create_session(users["viewer"]["id"], ip="192.168.1.9"),
        "operator": auth.create_session(users["operator"]["id"], ip="192.168.1.9"),
        "admin": auth.create_session(users["admin"]["id"], ip="192.168.1.9"),
        "limited": auth.create_session(users["admin"]["id"], ip="192.168.1.9", limited=True),
        "invalid": "not-a-real-session-token",
        "none": None,
    }
    cookie_role = {"none": None, "viewer": "viewer", "operator": "operator", "admin": "admin",
                   "limited": "admin", "invalid": None}
    for cfg in ACC_CFGS:
        setcfg(cfg)
        for peer in PEERS:
            for ck in ("none", "viewer", "admin", "invalid"):
                for hname in ("absent", "correct", "wrong_last"):
                    me_cell("ACC/prin/%s/%s/%s/%s" % (cfg, peer, ck, hname), peer, hname, tokens[ck])
                    me_cell("ACC/prin/%s/%s/%s/%s+x-forwarded-for" % (cfg, peer, ck, hname), peer, hname,
                            tokens[ck], "x-forwarded-for")
            for pname in PROXY:
                me_cell("ACC/prin/%s/%s/none/correct+%s" % (cfg, peer, pname), peer, "correct", None, pname)
                me_cell("ACC/prin/%s/%s/viewer/correct+%s" % (cfg, peer, pname), peer, "correct", tokens["viewer"], pname)
    for cfg in ("none", "lan", "loop", "all"):
        setcfg(cfg)
        for peer in (LOOPBACKS[0], LAN_IN):
            for ck in ("none", "viewer", "operator", "admin", "limited", "invalid"):
                for hname in ("absent", "correct", "wrong_last"):
                    for route in ROUTES:
                        route_cell("ACC/%s/%s/%s/%s/%s" % (route[0], cfg, peer, ck, hname), peer, route, hname,
                                   tokens[ck], bodies.get(route[0]))
    # a trusted proxy network covering the peer does not make a forwarded loopback request admin or bypass
    auth.set_config({"bypass_cidrs": ["0.0.0.0/0"], "bypass_role": "viewer", "trusted_proxies": ["127.0.0.0/8"]})
    me_cell("ACC/prin/trusted/127.0.0.1/none/correct+x-forwarded-for", "127.0.0.1", "correct", None, "x-forwarded-for")
    me_cell("ACC/prin/trusted/127.0.0.1/none/correct", "127.0.0.1", "correct", None)
    me_cell("ACC/prin/trusted/192.168.1.50/none/absent", LAN_IN, "absent", None)
    setcfg("none")

    print("GATE_OBS " + json.dumps({"enabled": enabled, "obs": obs}))


# ---------------------------------------------------------------------------------------------- parent side

def run_child(secret_on, secret):
    data = tempfile.mkdtemp(prefix="se-app-gate-")
    env = {k: v for k, v in os.environ.items()
           if k not in ("SENTINEL_APP_SECRET", "SENTINEL_APP_MODE", "SENTINEL_ADMIN_PASSWORD")}
    env["SENTINEL_DATA"] = data
    env["GATE_TEST_HDR"] = secret if secret_on else DUMMY
    if secret_on:
        env["SENTINEL_APP_SECRET"] = secret
    p = subprocess.run([sys.executable, os.path.abspath(__file__), "--child"], cwd=ROOT, env=env,
                       capture_output=True, text=True, timeout=600)
    leaked = secret in p.stdout or secret in p.stderr
    for dp, _d, fs in os.walk(data):
        for f in fs:
            try:
                if secret.encode() in open(os.path.join(dp, f), "rb").read():
                    leaked = True
            except OSError:
                pass
    line = next((l for l in p.stdout.splitlines() if l.startswith("GATE_OBS ")), None)
    return p, (json.loads(line[9:]) if line else None), leaked


PASS = []


def check(name, ok, extra=""):
    ok = bool(ok)
    PASS.append(ok)
    print(("PASS " if ok else "FAIL ") + name + (f"  [{extra}]" if extra else ""))


def judge(label, secret_on, obs, base):
    """Oracle checks for one child's observations. Returns nothing; calls check() per cell."""
    tag = "set" if secret_on else "unset"
    hv = header_variants("X" * 43)
    hv_ok = {k: v[1] for k, v in hv.items()}
    cookie_role = {"none": None, "viewer": "viewer", "operator": "operator", "admin": "admin", "limited": "admin",
                   "invalid": None}
    for key, o in obs.items():
        parts = key.split("/")
        phase = parts[0]
        accounts = phase == "ACC"
        if phase == "FIRST" or key == "NA/enabled_before_create":
            continue
        if parts[1] == "prin":
            cfg, peer, rest = parts[2], parts[3], parts[4:]
            if cfg == "trusted":
                # trusted_proxies covering the peer: the forwarded request is still not admin and not bypass
                cell = rest[-1]
                hname, _, pname = cell.partition("+")
                proxy = bool(pname)
                want = expected_principal(secret_on, accounts, None, peer, "all" if accounts else "none", proxy,
                                          hv_ok[hname])
                got = (o["pf"][0], o["pf"][1])
                check(f"{tag} {key}: principal_for {want}", got == tuple(want), f"got {got}")
                check(f"{tag} {key}: /api/auth/me {want}", (o["me"][1], o["me"][2]) == tuple(want), f"got {o['me']}")
                continue
            if accounts:
                ck, cell = rest[0], rest[1]
            else:
                ck, cell = None, rest[0]
            hname, _, pname = cell.partition("+")
            proxy = bool(pname)
            want = expected_principal(secret_on, accounts, cookie_role.get(ck) if ck else None, peer, cfg, proxy,
                                      hv_ok[hname])
            check(f"{tag} {key}: principal_for {want}", tuple(o["pf"]) == tuple(want), f"got {tuple(o['pf'])}")
            check(f"{tag} {key}: /api/auth/me {want}", (o["me"][1], o["me"][2]) == tuple(want), f"got {o['me']}")
            check(f"{tag} {key}: me.auth_enabled == {accounts}", o["me"][0] is accounts, f"got {o['me'][0]}")
            if not secret_on:
                check(f"{tag} {key}: principal_for equals the old implementation", o["pf"] == o["ref"],
                      f"got {o['pf']} ref {o['ref']}")
            continue
        # route cell
        rname, cfg, peer = parts[1], parts[2], parts[3]
        route = next(r for r in ROUTES if r[0] == rname)
        if accounts:
            ck, hname = parts[4], parts[5]
        else:
            ck, hname = None, parts[4]
        want_p = expected_principal(secret_on, accounts, cookie_role[ck] if ck else None, peer, cfg, False,
                                    hv_ok[hname])
        limited = ck == "limited"
        want = expected_outcome(route, want_p[0], want_p[1], limited)
        got = classify(o)
        check(f"{tag} {key}: {want}", got == want, f"got {got} status {o['s']}")
        if rname == "status":
            expect_keys = ["go2rtc"] if want_p[0] == "anon" else None
            if expect_keys:
                check(f"{tag} {key}: status keys only go2rtc", o.get("keys") == expect_keys, f"got {o.get('keys')}")
            else:
                check(f"{tag} {key}: status is the full payload", "streams" in (o.get("keys") or []),
                      f"got {o.get('keys')}")
        if rname == "root" and want == "anon":
            check(f"{tag} {key}: redirect target", o.get("loc") == "/login?next=%2F", f"got {o.get('loc')}")
    # unset equivalence against the snapshot taken from the unmodified code
    if not secret_on:
        check("unset: cell set equals the baseline snapshot", sorted(obs) == sorted(base), 
              f"missing {sorted(set(base) - set(obs))[:3]} extra {sorted(set(obs) - set(base))[:3]}")
        for key, o in obs.items():
            if key in base:
                check(f"unset baseline {key}", o == base[key], f"got {o} want {base[key]}")


def main():
    if "--child" in sys.argv:
        child()
        return
    write = "--write-baseline" in sys.argv
    secret = secrets.token_urlsafe(32)
    assert len(secret) == 43
    sys.path.insert(0, os.path.join(ROOT, "app"))
    os.environ.setdefault("SENTINEL_DATA", tempfile.mkdtemp(prefix="se-app-gate-parent-"))
    import auth
    check("auth.PROXY_HEADERS is exactly the six names the matrix sends", tuple(auth.PROXY_HEADERS) == PROXY)

    p0, r0, leak0 = run_child(False, secret)
    check("unset child ran", r0 is not None and p0.returncode == 0, (p0.stderr or "")[-300:].replace(secret, "<secret>"))
    check("unset child: appsecret.enabled() is False", r0 is not None and r0["enabled"] is False)
    if write:
        if r0 is None:
            sys.exit("child failed")
        json.dump(r0["obs"], open(BASELINE, "w"), indent=0, sort_keys=True)
        print("wrote", BASELINE, len(r0["obs"]), "cells")
        return
    base = json.load(open(BASELINE))
    p1, r1, leak1 = run_child(True, secret)
    check("set child ran", r1 is not None and p1.returncode == 0, (p1.stderr or "")[-300:].replace(secret, "<secret>"))
    check("set child: appsecret.enabled() is True", r1 is not None and r1["enabled"] is True)
    check("the secret never appears in either child's output or scratch data", not (leak0 or leak1))
    for secret_on, r in ((False, r0), (True, r1)):
        if not r:
            continue
        obs = r["obs"]
        tag = "set" if secret_on else "unset"
        check(f"{tag}: no account existed before the first-admin step", obs["NA/enabled_before_create"]["v"] is False)
        f = obs["FIRST/create"]
        check(f"{tag}: header-bearing POST /api/auth/admin/users creates the first admin and signs in",
              f["s"] == 200 and f["set_cookie"] and f["enabled_after"] is True, f"got {f}")
        judge("", secret_on, obs, base)
    ok = all(PASS)
    print(f"\n{sum(PASS)}/{len(PASS)} passed")
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
