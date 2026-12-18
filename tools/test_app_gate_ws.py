"""WebSocket gate for the Mac app's loopback secret (U-13; docs/mac/SPEC.md SEC-a, AC-009, W-001, W-005).

WebSocket routes bypass the HTTP middleware, so each handler admits itself through server._ws_admit, which must
ask auth_api.principal_for (the one choke point). This drives the real server.app over the ASGI interface for
both WS paths (/ws and /api/playback/ws, the latter both inside and outside the 120 s replay window) with the
matrix of tools/test_app_gate_http.py:
  secret unset vs set  x  no accounts vs accounts (no cookie, viewer, operator, admin, limited, invalid)
  x  X-Sentinel-App absent/correct/wrong/duplicated/...  x  peer loopback vs LAN  x  bypass_cidrs
  x  proxy headers (auth.PROXY_HEADERS and the extended app-only list)
Expected admission, from the spec and the code's operator-vs-viewer rule: anonymous -> accepted then closed 4401;
authenticated but too weak (or a 2FA-limited session) -> accepted then closed 4403; admitted -> the handler runs
its own checks (an unknown stream / unknown channel closes with 1008 / 4404 before accept, and never touches the
recorder or go2rtc). A denied socket must not reach desired_streams, the settings or PlaybackReader at all.
Each secret configuration runs in its own child interpreter (this file with --child, scratch SENTINEL_DATA) since
appsecret reads its environment once at import. The "unset" child must equal tools/fixtures/gate_ws_baseline.json,
a snapshot taken from the code before U-12 (commit 6709bcc), so unset behaviour is today's behaviour:

   .venv/bin/python3 tools/test_app_gate_ws.py
   GATE_APP_DIR=<dir with pre-U-12 app/> .venv/bin/python3 tools/test_app_gate_ws.py --write-baseline

The secret is random per run and is never printed.
"""
import asyncio
import datetime
import ipaddress
import json
import os
import secrets
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
BASELINE = os.path.join(HERE, "fixtures", "gate_ws_baseline.json")
PW = "correct horse battery"
DUMMY = "D" * 43   # the "correct" header value in unset runs: a made-up value, never a real secret
PROXY = ("forwarded", "x-forwarded-for", "x-real-ip", "cf-connecting-ip", "true-client-ip", "x-client-ip")
EXTENDED = ("x-original-forwarded-for", "x-cluster-client-ip", "fastly-client-ip", "forwarded-for", "via",
            "x-forwarded-proto", "x-forwarded-host", "x-forwarded-port")
LOOPBACKS = ["127.0.0.1", "127.0.0.5", "::1"]
LAN_IN = "192.168.1.50"
LAN_OUT = "10.0.0.7"
PEERS = LOOPBACKS + [LAN_IN, LAN_OUT]
CFGS = {
    "none": ([], "viewer"),
    "loop": (["127.0.0.0/8", "::1/128"], "viewer"),
    "lan": (["192.168.1.0/24"], "operator"),
    "lanv": (["192.168.1.0/24"], "viewer"),
    "all": (["0.0.0.0/0", "::/0"], "viewer"),
}
NA_CFGS = ["none", "all"]
ACC_CFGS = ["none", "loop", "lan", "lanv", "all"]
RANK = {"viewer": 1, "operator": 2, "admin": 3}
OLD = "2020-01-01T00:00:00Z"
PATHS = {  # name -> (path, query builder, role the handler asks for)
    "ws": ("/ws", lambda now: "src=nope", "viewer"),
    "pb_now": ("/api/playback/ws", lambda now: "channel=nochan&speed=1&start=" + now, "viewer"),
    "pb_old": ("/api/playback/ws", lambda now: "channel=nochan&speed=1&start=" + OLD, "operator"),
}


def header_variants(c):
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
    return peer in LOOPBACKS


def in_cfg(peer, cfg):
    return any(ipaddress.ip_address(peer) in ipaddress.ip_network(n) for n in CFGS[cfg][0])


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


def expected_ws(via, role, limited, need):
    """'4401' / '4403' / 'admit' for _ws_admit."""
    if via == "anon":
        return "4401"
    if limited or RANK[role] < RANK[need]:
        return "4403"
    return "admit"


# ---------------------------------------------------------------------------------------------- child side

def child():
    probe = os.environ.pop("GATE_TEST_HDR")
    appdir = os.environ.get("GATE_APP_DIR") or os.path.join(ROOT, "app")
    sys.path.insert(0, appdir)
    try:
        import appsecret   # flat name; pops SENTINEL_APP_SECRET; must come before server
        enabled = appsecret.enabled()
    except ImportError:    # the pre-U-12 code the baseline is taken from
        enabled = False
    import auth
    import auth_api
    import server

    server.db.init()
    reached = {"n": 0}

    def spy(fn):
        def w(*a, **k):
            reached["n"] += 1
            return fn(*a, **k)
        return w

    # A denied socket must reach none of these; an admitted one reaches the first check of its handler.
    server.desired_streams = spy(server.desired_streams)
    server.current = spy(server.current)

    def no_reader(*a, **k):
        raise AssertionError("PlaybackReader constructed")
    server.psess.PlaybackReader = no_reader

    async def drive(path, query, headers, peer):
        raw = []
        for k, v in headers:
            raw.append((k.lower().encode(), v if isinstance(v, bytes) else v.encode()))
        scope = {"type": "websocket", "asgi": {"version": "3.0"}, "http_version": "1.1", "scheme": "ws",
                 "path": path, "raw_path": path.encode(), "root_path": "", "query_string": query.encode(),
                 "headers": raw, "client": (peer, 50000), "server": ("127.0.0.1", 8007), "subprotocols": []}
        sent, step = [], {"n": 0}

        async def receive():
            if step["n"] == 0:
                step["n"] = 1
                return {"type": "websocket.connect"}
            await asyncio.sleep(0.2)
            return {"type": "websocket.disconnect", "code": 1005}

        async def send(m):
            sent.append(m)
        reached["n"] = 0
        try:
            await asyncio.wait_for(server.app(scope, receive, send), 5)
        except asyncio.TimeoutError:
            return {"o": "hang", "reached": reached["n"]}
        except Exception as e:
            return {"o": "error:%s" % type(e).__name__, "reached": reached["n"]}
        kinds = [m["type"] for m in sent]
        close = next((m for m in sent if m["type"] == "websocket.close"), None)
        code = close.get("code", 1000) if close else None
        if "websocket.accept" in kinds and close:
            o = "accepted+close:%s" % code
        elif close:
            o = "refused:%s" % code
        else:
            o = "other:%s" % kinds
        return {"o": o, "reached": reached["n"]}

    obs = {}
    now = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    loop = asyncio.new_event_loop()

    def cell(key, peer, headers, cookie=None, only=None):
        h = list(headers)
        if cookie:
            h.append(("Cookie", "%s=%s" % (auth_api.COOKIE, cookie)))
        for pn, (path, q, _need) in PATHS.items():
            if only and pn not in only:
                continue
            obs["%s/%s" % (key, pn)] = loop.run_until_complete(drive(path, q(now), h, peer))

    hv = header_variants(probe)
    pv = {n: "203.0.113.9" for n in PROXY + EXTENDED}
    pv["forwarded"] = "for=203.0.113.9"
    pv["via"] = "1.1 evil"

    def setcfg(name):
        cidrs, role = CFGS[name]
        auth.set_config({"bypass_cidrs": cidrs, "bypass_role": role, "trusted_proxies": []})

    # ---- phase NA: no accounts
    assert not auth.enabled()
    for cfg in NA_CFGS:
        setcfg(cfg)
        for peer in PEERS:
            for hname in hv:
                cell("NA/%s/%s/%s" % (cfg, peer, hname), peer, hv[hname][0])
            for pname in PROXY + EXTENDED:
                cell("NA/%s/%s/correct+%s" % (cfg, peer, pname), peer, hv["correct"][0] + [(pname, pv[pname])])
                cell("NA/%s/%s/absent+%s" % (cfg, peer, pname), peer, [(pname, pv[pname])])
            cell("NA/%s/%s/correct+xff+real-ip" % (cfg, peer), peer,
                 hv["correct"][0] + [("X-Forwarded-For", "203.0.113.9"), ("X-Real-IP", "203.0.113.9")])
    setcfg("none")

    # ---- the same entry points through Starlette's TestClient (a client address of our choosing), still no accounts
    from fastapi.testclient import TestClient
    from starlette.websockets import WebSocketDisconnect
    auth.set_config({"bypass_cidrs": [], "bypass_role": "viewer", "trusted_proxies": []})
    for peer in ("127.0.0.1", LAN_IN):
        for hname in ("absent", "correct", "wrong_last"):
            for pn, (path, q, _need) in PATHS.items():
                tc = TestClient(server.app, client=(peer, 50000))
                reached["n"] = 0
                try:
                    with tc.websocket_connect(path + "?" + q(now), headers=dict(hv[hname][0][:1])) as ws:
                        try:
                            ws.receive_text()
                            out = "message"
                        except WebSocketDisconnect as e:
                            out = "accepted+close:%s" % e.code
                except WebSocketDisconnect as e:
                    out = "refused:%s" % e.code
                obs["TC/%s/%s/%s" % (peer, hname, pn)] = {"o": out, "reached": reached["n"]}

    # ---- phase ACC (accounts exist; created directly, no HTTP and no recorder)
    users = {r: auth.create_user(n, PW, r) for n, r in (("alice", "admin"), ("bob", "operator"), ("vic", "viewer"))}
    tokens = {
        "viewer": auth.create_session(users["viewer"]["id"], ip="192.168.1.9"),
        "operator": auth.create_session(users["operator"]["id"], ip="192.168.1.9"),
        "admin": auth.create_session(users["admin"]["id"], ip="192.168.1.9"),
        "limited": auth.create_session(users["admin"]["id"], ip="192.168.1.9", limited=True),
        "invalid": "not-a-real-session-token",
        "none": None,
    }
    assert auth.enabled()
    for cfg in ACC_CFGS:
        setcfg(cfg)
        for peer in PEERS:
            for ck, tok in tokens.items():
                for hname in ("absent", "correct", "wrong_last", "dup_cc"):
                    cell("ACC/%s/%s/%s/%s" % (cfg, peer, ck, hname), peer, hv[hname][0], tok)
                    cell("ACC/%s/%s/%s/%s+x-forwarded-for" % (cfg, peer, ck, hname), peer,
                         hv[hname][0] + [("X-Forwarded-For", "203.0.113.9")], tok)
            for pname in PROXY + EXTENDED:
                cell("ACC/%s/%s/none/correct+%s" % (cfg, peer, pname), peer, hv["correct"][0] + [(pname, pv[pname])])
                cell("ACC/%s/%s/viewer/correct+%s" % (cfg, peer, pname), peer, hv["correct"][0] + [(pname, pv[pname])],
                     tokens["viewer"])
    auth.set_config({"bypass_cidrs": ["0.0.0.0/0"], "bypass_role": "viewer", "trusted_proxies": ["127.0.0.0/8"]})
    cell("ACC/trusted/127.0.0.1/none/correct+x-forwarded-for", "127.0.0.1",
         hv["correct"][0] + [("X-Forwarded-For", "203.0.113.9")])
    cell("ACC/trusted/127.0.0.1/none/correct", "127.0.0.1", hv["correct"][0])
    setcfg("none")

    print("GATE_OBS " + json.dumps({"enabled": enabled, "obs": obs}))


# ---------------------------------------------------------------------------------------------- parent side

def run_child(secret_on, secret, appdir=None):
    data = tempfile.mkdtemp(prefix="se-app-gate-ws-")
    env = {k: v for k, v in os.environ.items()
           if k not in ("SENTINEL_APP_SECRET", "SENTINEL_APP_MODE", "SENTINEL_ADMIN_PASSWORD", "GATE_APP_DIR")}
    env["SENTINEL_DATA"] = data
    env["GATE_TEST_HDR"] = secret if secret_on else DUMMY
    if secret_on:
        env["SENTINEL_APP_SECRET"] = secret
    if appdir:
        env["GATE_APP_DIR"] = appdir
    p = subprocess.run([sys.executable, os.path.abspath(__file__), "--child"], cwd=ROOT, env=env,
                       capture_output=True, text=True, timeout=900)
    leaked = secret in p.stdout.replace("GATE_OBS", "") or secret in p.stderr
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


def want_outcome(code, pn):
    """Observed string the handler must produce for an expected admission."""
    if code in ("4401", "4403"):
        return "accepted+close:" + code
    return "refused:1008" if pn == "ws" else "refused:4404"


def judge(secret_on, obs, base):
    tag = "set" if secret_on else "unset"
    hv_ok = {k: v[1] for k, v in header_variants("X" * 43).items()}
    cookie_role = {"none": None, "viewer": "viewer", "operator": "operator", "admin": "admin", "limited": "admin",
                   "invalid": None}
    for key, o in obs.items():
        parts = key.split("/")
        phase, pn = parts[0], parts[-1]
        need = PATHS[pn][2]
        limited = False
        if phase == "TC":
            peer, hname = parts[1], parts[2]
            want_p = expected_principal(secret_on, False, None, peer, "none", False, hv_ok[hname])
        elif phase == "NA":
            cell = parts[3]
            hname, _, pname = cell.partition("+")
            want_p = expected_principal(secret_on, False, None, parts[2], parts[1], bool(pname), hv_ok[hname])
        else:
            cfg, peer, ck, cell = parts[1], parts[2], parts[3], parts[4]
            hname, _, pname = cell.partition("+")
            if cfg == "trusted":
                cfg = "all"     # trusted_proxies over the peer: a forwarded request is still not admin or bypass
            proxy = bool(pname) and pname not in EXTENDED   # with accounts only auth.PROXY_HEADERS matter
            limited = ck == "limited"
            want_p = expected_principal(secret_on, True, cookie_role[ck], peer, cfg, proxy, hv_ok[hname])
        code = expected_ws(want_p[0], want_p[1], limited, need)
        want = want_outcome(code, pn)
        check(f"{tag} {key}: {want}", o["o"] == want, f"got {o['o']}")
        reach_want = 1 if code == "admit" else 0
        check(f"{tag} {key}: reached handler body {bool(reach_want)}", bool(o["reached"]) == bool(reach_want), f"got {o['reached']}")
    if not secret_on:
        check("unset: cell set equals the pre-U-12 baseline", sorted(obs) == sorted(base),
              f"missing {sorted(set(base) - set(obs))[:3]} extra {sorted(set(obs) - set(base))[:3]}")
        for key, o in obs.items():
            if key in base:
                check(f"unset baseline {key}", o == base[key], f"got {o} want {base[key]}")


def main():
    if "--child" in sys.argv:
        child()
        return
    secret = secrets.token_urlsafe(32)
    assert len(secret) == 43
    if "--write-baseline" in sys.argv:
        appdir = os.environ.get("GATE_APP_DIR")
        if not appdir:
            sys.exit("set GATE_APP_DIR to a directory holding the pre-U-12 app/ sources")
        p0, r0, _ = run_child(False, secret, appdir)
        if r0 is None:
            sys.exit("child failed: " + (p0.stderr or "")[-500:])
        json.dump(r0["obs"], open(BASELINE, "w"), indent=0, sort_keys=True)
        print("wrote", BASELINE, len(r0["obs"]), "cells")
        return
    p0, r0, leak0 = run_child(False, secret)
    check("unset child ran", r0 is not None and p0.returncode == 0, (p0.stderr or "")[-300:].replace(secret, "<secret>"))
    check("unset child: appsecret.enabled() is False", r0 is not None and r0["enabled"] is False)
    p1, r1, leak1 = run_child(True, secret)
    check("set child ran", r1 is not None and p1.returncode == 0, (p1.stderr or "")[-300:].replace(secret, "<secret>"))
    check("set child: appsecret.enabled() is True", r1 is not None and r1["enabled"] is True)
    check("the secret never appears in either child's output or scratch data", not (leak0 or leak1))
    base = json.load(open(BASELINE)) if os.path.exists(BASELINE) else {}
    check("baseline snapshot exists", bool(base))
    for secret_on, r in ((False, r0), (True, r1)):
        if r:
            check(("set" if secret_on else "unset") + ": no cell hung or errored",
                  all(not o["o"].startswith(("hang", "error", "other")) for o in r["obs"].values()),
                  str([k for k, o in r["obs"].items() if o["o"].startswith(("hang", "error", "other"))][:3]))
            judge(secret_on, r["obs"], base)
    print(f"\n{sum(PASS)}/{len(PASS)} passed")
    sys.exit(0 if all(PASS) else 1)


if __name__ == "__main__":
    main()
