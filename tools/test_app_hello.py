"""App hello endpoint GET /api/app/hello (U-91, reworked for v2 in U-98; docs/mac/SPEC.md D-18 rev 2 / SEC-a2, AC-021,
AC-025, AC-904, M-008, M-011).

appsecret reads its environment once at import, so every secret configuration runs in its own child interpreter
(this file with --child) with a scratch SENTINEL_DATA; the parent holds the oracle, written from the spec:

  proof = base64url(HMAC-SHA256(key = ASCII bytes of the secret,
                                msg = "sentinel-eye/app-hello/v2" 0x00 nonceBytes 0x00 purposeASCII
                                      0x00 serverHost 0x00 serverPort 0x00 clientHost 0x00 clientPort))[0:43]

(v2, D-18 rev 2: the four endpoint fields are the connection's own scope["server"] / scope["client"], normalised.
The in-process client here is built with base_url http://127.0.0.1:8007 and client=(peer, 50000), so the endpoints are
known. The v1 label never validates. Vectors for IPv6, IPv4-mapped, zone ids and rejects: tools/test_hello_v2.py.)

The parent computes every expected proof itself (never by importing the backend) and also pins literal vectors.
Secret UNSET: the path must answer exactly like an unknown /api/ path, and routes / ROUTE_ROLES / PUBLIC must be
byte-identical to tools/fixtures/hello_unset_baseline.json (a snapshot of the code before U-91).
Secret SET: the route exists, is public, validates n (43 base64url chars = 32 bytes) and p (http|ws).

   .venv/bin/python3 tools/test_app_hello.py
   .venv/bin/python3 tools/test_app_hello.py --write-baseline   # only against code without the hello route

Resolved readings of the spec (see the report): a 43-character n whose last character carries non-zero padding bits
is not pinned (accepting it or answering 400 are both allowed; if 200 the proof is over the decoded bytes); extra
unrelated query parameters, the body of a 400 and its headers are not pinned; timing is not pinned (the server only
computes an HMAC, there is no secret comparison). The secrets are random per run and are never printed.
"""
import base64
import hashlib
import hmac
import json
import os
import random
import re
import secrets
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
BASELINE = os.path.join(HERE, "fixtures", "hello_unset_baseline.json")
HELLO = "/api/app/hello"
LABEL = "sentinel-eye/app-hello/v2"
OLD_LABEL = "sentinel-eye/app-hello/v1"      # withdrawn by D-18 rev 2: must never validate
SERVER_EP = ("127.0.0.1", 8007)
CLIENT_PORT = 50000
API_LABEL = "sentinel-eye/go2rtc-api/v1"
RTSP_LABEL = "sentinel-eye/go2rtc-rtsp/v1"
PW = "correct horse battery"
# fixed vector: the secret of tools/vectors/go2rtc_creds.json v1 (a published test value, not a real secret)
VEC_SECRET = "AQgPFh0kKzI5QEdOVVxjanF4f4aNlJuiqbC3vsXM09o"
VEC_NONCE_BYTES = bytes(range(32))
B64URL = re.compile(r"[A-Za-z0-9_-]+")


def b64u(raw):
    return base64.urlsafe_b64encode(raw).decode("ascii").rstrip("=")


def hmac43(key, msg):
    return b64u(hmac.new(key, msg, hashlib.sha256).digest())[:43]


def expect_proof(secret, nonce_bytes, purpose, server=SERVER_EP, client=("127.0.0.1", CLIENT_PORT)):
    """Independent v2 oracle. server/client are (host, port) as the backend sees them (already IP literals)."""
    msg = (LABEL.encode() + b"\x00" + nonce_bytes + b"\x00" + purpose.encode("ascii")
           + b"\x00" + server[0].encode("ascii") + b"\x00" + str(server[1]).encode("ascii")
           + b"\x00" + client[0].encode("ascii") + b"\x00" + str(client[1]).encode("ascii"))
    return hmac43(secret.encode("ascii"), msg)


def go2rtc_pws(secret):
    k = secret.encode("ascii")
    return hmac43(k, API_LABEL.encode()), hmac43(k, RTSP_LABEL.encode())


# ---------------------------------------------------------------------------------------------- child side

def child():
    phase_secret_on = bool(os.environ.get("HELLO_TEST_EXPECT_SET"))
    sys.path.insert(0, os.path.join(ROOT, "app"))
    import logging
    import io
    logbuf = io.StringIO()
    h = logging.StreamHandler(logbuf)
    h.setLevel(1)
    # the in-process HTTP client (httpx) logs request URLs itself; only the backend's records are under test
    h.addFilter(lambda rec: not rec.name.startswith(("httpx", "httpcore", "asyncio", "anyio")))
    logging.getLogger().addHandler(h)
    logging.getLogger().setLevel(1)
    import appsecret   # flat name; pops SENTINEL_APP_SECRET; must come before server
    import auth
    import auth_api
    import server
    from fastapi.testclient import TestClient
    from starlette.routing import Route, WebSocketRoute

    class FakeGo2rtc:
        def status(self):
            return {"cam1": {"producers": []}}

        def up(self):
            return True

    server.state["go2rtc"] = FakeGo2rtc()
    server.db.init()
    clients = {}

    def cl(peer):
        if peer not in clients:
            clients[peer] = TestClient(server.app, base_url="http://127.0.0.1:8007", client=(peer, 50000), follow_redirects=False,
                                       raise_server_exceptions=False)
        return clients[peer]

    def send(peer, target, method="GET", headers=(), cookie=None):
        hs = list(headers)
        if cookie:
            hs.append(("Cookie", "%s=%s" % (auth_api.COOKIE, cookie)))
        c = cl(peer)
        r = c.request(method, target, headers=hs)
        c.cookies.clear()
        return {"s": r.status_code, "h": [[k, v] for k, v in r.headers.items()], "b": r.text}

    def snapshot():
        routes = sorted([r.path, sorted(r.methods or [])] for r in server.app.routes if isinstance(r, Route))
        ws = sorted(r.path for r in server.app.routes if isinstance(r, WebSocketRoute))
        roles = [[m, getattr(rx, "pattern", repr(rx)), role] for m, rx, role in auth_api.ROUTE_ROLES]
        return {"routes": routes, "ws": ws, "roles": roles, "public": auth_api.PUBLIC.pattern}

    probes = [HELLO, HELLO + "/", HELLO + "2", HELLO + "/x", "/api/app", "/api/app/", "/api/app/Hello",
              "/api/app/hell", "/api/app/hello.json", "/api/status", "/api/auth/me", "/api/settings",
              "/api/zz-unknown", "/login", "/"]
    out = {"enabled": appsecret.enabled(), "snap": snapshot(),
           "public_match": {p: bool(auth_api.PUBLIC.fullmatch(p)) for p in probes},
           "required": {p: auth_api.required_role("GET", p) for p in probes}}
    if appsecret.enabled():
        c = appsecret.go2rtc_credentials()
        out["g2r"] = [c.api_password, c.rtsp_password]
    cases = json.loads(os.environ["HELLO_TEST_CASES"])
    os.environ.pop("HELLO_TEST_CASES", None)
    peers = ["127.0.0.1", "192.168.1.50"]
    unk = "/api/app/hellx"

    # ---- phase NA: no accounts
    assert not auth.enabled()
    na = {}
    for i, (q, hdrs) in enumerate(cases):
        for peer in peers:
            na["%d/%s" % (i, peer)] = send(peer, HELLO + q, headers=hdrs)
    na["unk"] = send("127.0.0.1", unk + cases[0][0])
    na["post"] = send("127.0.0.1", HELLO + cases[0][0], method="POST")
    na["head"] = send("127.0.0.1", HELLO + cases[0][0], method="HEAD")
    out["na"] = na

    # ---- phase ACC: accounts exist (anonymous becomes a real 401 on protected paths)
    users = {}
    for name, role in (("alice", "admin"), ("vic", "viewer")):
        users[role] = auth.get_user_by_name(name) or auth.create_user(name, PW, role)
    assert auth.enabled()
    tok = {"admin": auth.create_session(users["admin"]["id"], ip="192.168.1.9"),
           "viewer": auth.create_session(users["viewer"]["id"], ip="192.168.1.9"),
           "none": None, "bogus": "not-a-real-session-token"}
    acc = {}
    for peer in peers:
        for ck, t in tok.items():
            acc["%s/%s" % (peer, ck)] = send(peer, HELLO + cases[0][0], cookie=t)
            acc["unk/%s/%s" % (peer, ck)] = send(peer, unk + cases[0][0], cookie=t)
            acc["me/%s/%s" % (peer, ck)] = send(peer, "/api/settings", cookie=t)
    acc["post"] = send("127.0.0.1", HELLO + cases[0][0], method="POST")
    acc["hdr_wrong"] = send("127.0.0.1", HELLO + cases[0][0], headers=[("X-Sentinel-App", "x" * 43)])
    out["acc"] = acc
    out["log"] = logbuf.getvalue()
    print("HELLO_OBS " + json.dumps(out))


# ---------------------------------------------------------------------------------------------- parent side

PASS = []


def check(name, ok, extra=""):
    PASS.append(bool(ok))
    print(("PASS " if ok else "FAIL ") + name + (("  [%s]" % (extra,)) if (extra and not ok) else ""))


def run_child(secret, cases):
    data = tempfile.mkdtemp(prefix="se-app-hello-")
    env = {k: v for k, v in os.environ.items()
           if k not in ("SENTINEL_APP_SECRET", "SENTINEL_APP_MODE", "SENTINEL_ADMIN_PASSWORD")}
    env["SENTINEL_DATA"] = data
    env["HELLO_TEST_CASES"] = json.dumps(cases)
    if secret:
        env["SENTINEL_APP_SECRET"] = secret
        env["SENTINEL_APP_MODE"] = "1"
        env["HELLO_TEST_EXPECT_SET"] = "1"
    p = subprocess.run([sys.executable, os.path.abspath(__file__), "--child"], env=env, cwd=ROOT,
                       capture_output=True, text=True, timeout=300)
    red = (lambda s: s.replace(secret, "<SECRET>")) if secret else (lambda s: s)
    line = [l for l in p.stdout.splitlines() if l.startswith("HELLO_OBS ")]
    if p.returncode != 0 or not line:
        print("child failed (rc=%s)\n%s" % (p.returncode, red((p.stdout + p.stderr)[-3000:])))
        return None, data, red(p.stdout + p.stderr)
    return json.loads(line[0][len("HELLO_OBS "):]), data, red(p.stdout + p.stderr)


def secret_in_tree(root, secret):
    needle = secret.encode()
    for d, _, fs in os.walk(root):
        for f in fs:
            try:
                if needle in open(os.path.join(d, f), "rb").read():
                    return True
            except OSError:
                pass
    return False


def qs(n=None, p=None, raw=None):
    if raw is not None:
        return "?" + raw
    parts = []
    if n is not None:
        parts.append("n=" + n)
    if p is not None:
        parts.append("p=" + p)
    return "?" + "&".join(parts) if parts else ""


def build_cases(rng, secret):
    """List of (query, headers) plus a parallel list of expectations: None = invalid (400, no proof),
    (nonce_bytes, purpose) = valid."""
    cases, exp = [], []

    def add(q, e, hdrs=()):
        cases.append([q, [list(h) for h in hdrs]])
        exp.append(e)

    nb = rng.randbytes(32) if hasattr(rng, "randbytes") else bytes(rng.getrandbits(8) for _ in range(32))
    n = b64u(nb)
    add(qs(n, "http"), (nb, "http"))                                   # index 0: the canonical valid request
    add(qs(n, "ws"), (nb, "ws"))
    add(qs(b64u(VEC_NONCE_BYTES), "http"), (VEC_NONCE_BYTES, "http"))
    add(qs(b64u(VEC_NONCE_BYTES), "ws"), (VEC_NONCE_BYTES, "ws"))
    add(qs(b64u(b"\x00" * 32), "http"), (b"\x00" * 32, "http"))
    add(qs(b64u(b"\xff" * 32), "ws"), (b"\xff" * 32, "ws"))
    add(qs(n, "http"), (nb, "http"), [("X-Sentinel-App", "wrong" * 9)])   # public: no header needed, wrong is fine
    add(qs(n, "http"), (nb, "http"), [("Cookie", "sentinel_session=junk")])
    # nonces containing '-' and '_' (a standard-base64 mutant fails)
    for _ in range(20):
        r = bytes(rng.getrandbits(8) for _ in range(32))
        if "-" in b64u(r) or "_" in b64u(r):
            add(qs(b64u(r), "ws"), (r, "ws"))
            break
    # ---- invalid n
    for ln in list(range(0, 43)) + list(range(44, 65)):
        add(qs("A" * ln, "http"), None)
    for bad in ("+", "/", "=", ".", "%20", "%00", "%0A", "%C3%A9", "*", "~", "%2B", "%2F", "%3D"):
        add(qs("A" * 42 + bad, "http"), None)                          # 43 characters (or 43 decoded), bad alphabet
        add(qs(bad + "A" * 42, "ws"), None)
    add(qs(n[:42] + "=", "http"), None)                                # padding in place of the last char
    add(qs(n + "=", "http"), None)                                     # 44 with padding
    add(qs(requote(base64.b64encode(nb).decode()), "http"), None)      # standard base64 of 32 bytes: 44 chars, '='
    add(qs(n + "A", "http"), None)
    add(qs(n[:-1], "http"), None)
    add(qs(" " + n[:42], "http"), None)
    add(qs(n + "%20", "http"), None)
    add(qs(n + "%0A", "http"), None)
    add(qs("%2B" * 43, "http"), None)
    add(qs(None, "http"), None)                                        # missing n
    add(qs("", "http"), None)                                          # n empty
    add(qs(raw="n&p=http"), None)
    add(qs(raw="p=http&n"), None)
    add(qs(raw="n=%s&n=%s&p=http" % (n, n)), None)                     # repeated n, identical
    add(qs(raw="n=%s&n=%s&p=http" % (n, b64u(VEC_NONCE_BYTES))), None)
    add(qs(raw="n=%s&n=%s&p=http" % (n, "A" * 10)), None)
    add(qs(raw="n=%s&n=%s&p=http" % ("A" * 10, n)), None)
    add(qs(raw="n=%s&p=http&N=%s" % (n, n)), (nb, "http"))             # a differently cased name is just unrelated
    add(qs(raw="N=%s&p=http" % n), None)                               # only the wrong-cased name: n missing
    add(qs(raw="n=%s&P=http" % n), None)                               # p missing
    # ---- invalid p
    for p in (None, "", "rtsp", "HTTP", "Http", "WS", "Ws", "http ", " http", "http%20", "%20ws", "wss", "https",
              "h", "w", "http,ws", "http%2Cws", "ws%00", "http%00", "%00", "1", "true", "any", "go2rtc",
              "../http", "http/", "http;ws", "ht%74p%20", "httpws", "wshttp", "ws%0A"):
        add(qs(n, p), None)
    add(qs(raw="n=%s&p=http&p=ws" % n), None)                          # repeated p
    add(qs(raw="n=%s&p=http&p=http" % n), None)
    add(qs(raw="n=%s&p=ws&p=ws" % n), None)
    add(qs(raw="n=%s&p=http&p=" % n), None)
    add(qs(raw="n=%s&p=&p=http" % n), None)
    add(qs(raw="n=%s&p" % n), None)
    add(qs(raw="p=%s" % "http"), None)                                 # n missing
    add(qs(), None)                                                    # nothing at all
    return cases, exp


def oracle_cases(rng, secret):
    """Fuzz for the oracle test: nonces whose DECODED bytes or text relate to the go2rtc derivations."""
    api_pw, rtsp_pw = go2rtc_pws(secret)
    cases, exp = [], []
    cand = [API_LABEL, RTSP_LABEL, API_LABEL + "\x00", LABEL, LABEL + "\x00", api_pw, rtsp_pw, api_pw[:32],
            rtsp_pw[:32], b64u(API_LABEL.encode()), b64u(RTSP_LABEL.encode()), b64u(api_pw.encode()),
            b64u(rtsp_pw.encode()), b64u(API_LABEL.encode().ljust(32, b"\x00")),
            b64u(RTSP_LABEL.encode().ljust(32, b"\x00"))]
    for s in cand:
        for p in ("http", "ws"):
            q = "?n=" + requote(s) + "&p=" + p
            cases.append([q, []])
            exp.append(("fuzz", s, p))
    for ln in range(0, 65):
        s = "".join(rng.choice("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_") for _ in range(ln))
        if ln == 43:
            continue     # a random 43 may have non-canonical padding bits; 43 is covered by the canonical cases
        for p in ("http", "ws"):
            cases.append(["?n=%s&p=%s" % (s, p), []])
            exp.append(("fuzz", s, p))
    return cases, exp


def requote(s):
    from urllib.parse import quote
    return quote(s, safe="-_")


def parse_body(o):
    try:
        j = json.loads(o["b"])
    except Exception:
        return None
    return j if isinstance(j, dict) else None


def hdr(o, name):
    return [v for k, v in o["h"] if k.lower() == name]


def main():
    if "--write-baseline" in sys.argv:
        obs, data, _ = run_child(None, [["?n=a&p=http", []]])
        assert obs and not obs["enabled"]
        json.dump({"snap": obs["snap"], "public_match": obs["public_match"], "required": obs["required"]},
                  open(BASELINE, "w"), indent=1, sort_keys=True)
        print("baseline written (%d routes)" % len(obs["snap"]["routes"]))
        return
    base = json.load(open(BASELINE))
    rng = random.Random(9101)
    secret = b64u(secrets.token_bytes(32))
    cases, exp = build_cases(rng, secret)

    # ======================================================================= secret UNSET
    u, udata, ulog = run_child(None, cases)
    check("unset child ran", u is not None)
    if u:
        check("unset: appsecret disabled", u["enabled"] is False)
        check("unset: route list, ROUTE_ROLES and PUBLIC are byte-identical to the pre-U-91 snapshot",
              u["snap"] == base["snap"], "differs")
        check("unset: no route for /api/app/hello", HELLO not in [r[0] for r in u["snap"]["routes"]])
        check("unset: PUBLIC matches exactly what it matched before (hello path included: not matched)",
              u["public_match"] == base["public_match"] and u["public_match"][HELLO] is False)
        check("unset: required_role for hello equals the baseline and equals an unknown path (admin)",
              u["required"] == base["required"] and u["required"][HELLO] == u["required"]["/api/zz-unknown"] == "admin",
              u["required"].get(HELLO))
        na = u["na"]
        same = all(na["%d/%s" % (i, p)]["s"] == 404 for i in range(len(cases)) for p in ("127.0.0.1", "192.168.1.50"))
        check("unset, no accounts: every hello query answers 404 like any unknown /api/ path", same)
        check("unset, no accounts: 404 body and headers equal an unknown sibling path's",
              na["0/127.0.0.1"]["b"] == na["unk"]["b"] and
              sorted(k for k, _ in na["0/127.0.0.1"]["h"]) == sorted(k for k, _ in na["unk"]["h"]),
              (na["0/127.0.0.1"]["b"], na["unk"]["b"]))
        check("unset: no proof in any hello answer", all('"proof"' not in v["b"] for v in na.values()))
        check("unset: POST/HEAD answer as an unknown path does",
              na["post"]["s"] in (404, 405) and na["head"]["s"] in (404, 405) and
              '"proof"' not in na["post"]["b"])
        acc = u["acc"]
        for peer in ("127.0.0.1", "192.168.1.50"):
            ok = acc["%s/none" % peer]["s"] == 401 and acc["%s/bogus" % peer]["s"] == 401
            check("unset, accounts, anonymous (%s): 401 like an unknown path" % peer,
                  ok and acc["%s/none" % peer]["b"] == acc["unk/%s/none" % peer]["b"], acc["%s/none" % peer]["s"])
            check("unset, accounts, viewer (%s): 403 like an unknown path (admin only)" % peer,
                  acc["%s/viewer" % peer]["s"] == acc["unk/%s/viewer" % peer]["s"] == 403,
                  acc["%s/viewer" % peer]["s"])
            check("unset, accounts, admin (%s): 404 like an unknown path" % peer,
                  acc["%s/admin" % peer]["s"] == 404 == acc["unk/%s/admin" % peer]["s"]
                  and acc["%s/admin" % peer]["b"] == acc["unk/%s/admin" % peer]["b"], acc["%s/admin" % peer]["s"])
        check("unset, accounts: a wrong X-Sentinel-App header does not make the path public",
              acc["hdr_wrong"]["s"] == 401)

    # ======================================================================= secret SET (random secret)
    s, sdata, slog = run_child(secret, cases)
    check("set child ran", s is not None)
    if s:
        verify_set(s, secret, cases, exp, base, sdata, slog)

    # ======================================================================= secret SET (published vector secret)
    v, vdata, vlog = run_child(VEC_SECRET, cases)
    check("set (vector secret) child ran", v is not None)
    if v:
        na = v["na"]
        lit = na["2/127.0.0.1"]
        j = parse_body(lit) or {}
        check("vector: nonce bytes 0..31, p=http, 127.0.0.1:8007 <- 127.0.0.1:50000 -> literal pinned v2 proof",
              lit["s"] == 200 and j.get("proof") == "2KZrrafu0PiA7IJe_5c-ubskcPpprqcUQqYuuZiUjJg", j)
        j = parse_body(na["3/127.0.0.1"]) or {}
        check("vector: nonce bytes 0..31, p=ws, 127.0.0.1:8007 <- 127.0.0.1:50000 -> literal pinned v2 proof",
              j.get("proof") == "vaCLTW5Oy_Kn_112-QCDUxyzO8QLea0580fuYvaklY8", j)
        check("vector: secret does not appear in the data tree", not secret_in_tree(vdata, VEC_SECRET))

    # ======================================================================= oracle fuzz (separate child, own cases)
    ocases, oexp = oracle_cases(rng, secret)
    o, odata, olog = run_child(secret, ocases)
    check("oracle child ran", o is not None)
    if o:
        api_pw, rtsp_pw = go2rtc_pws(secret)
        check("oracle: child go2rtc credentials still equal the independent derivation (no regression)",
              o["g2r"] == [api_pw, rtsp_pw])
        bad, accepted, rejected_valid = 0, 0, []
        for i, (_, s_, p) in enumerate(oexp):
            r = o["na"]["%d/127.0.0.1" % i]
            j = parse_body(r) or {}
            if r["s"] == 200:
                accepted += 1
                if j.get("proof") in (api_pw, rtsp_pw):
                    bad += 1
            else:
                if r["s"] != 400 or "proof" in j:
                    bad += 1
        check("oracle: no response over %d fuzz requests carries a go2rtc password; rejections are 400 without proof"
              % len(oexp), bad == 0, bad)
        check("oracle: the derived passwords as nonces (43 base64url chars) are accepted but yield other proofs",
              all(o["na"]["%d/127.0.0.1" % i]["s"] == 200 for i, e in enumerate(oexp) if e[1] in (api_pw, rtsp_pw)))
        check("oracle: only 43-character base64url nonces were accepted, nothing else",
              all((o["na"]["%d/127.0.0.1" % i]["s"] == 200) == (len(e[1]) == 43 and bool(B64URL.fullmatch(e[1])))
                  for i, e in enumerate(oexp)))
        pwset = {api_pw, rtsp_pw}
        check("oracle: the two go2rtc passwords differ from each other", api_pw != rtsp_pw)
        # accepted proofs are domain-separated: they equal the spec formula and nothing else
        okf = True
        for i, (_, s_, p) in enumerate(oexp):
            r = o["na"]["%d/127.0.0.1" % i]
            if r["s"] == 200:
                nb = base64.urlsafe_b64decode(s_ + "=")
                j = parse_body(r) or {}
                if j.get("proof") != expect_proof(secret, nb, p):
                    okf = False
        check("oracle: every accepted fuzz proof equals the D-18 formula over the decoded nonce", okf)
        check("oracle: the secret is in no oracle response", not any(secret in json.dumps(r) for r in o["na"].values()))

    # ======================================================================= tools/test_ws_routes.py unchanged
    # (the check that no WebSocket route was added is also made in the set child above)
    data = tempfile.mkdtemp(prefix="se-app-hello-ws-")
    env = {k: val for k, val in os.environ.items() if k not in ("SENTINEL_APP_SECRET", "SENTINEL_APP_MODE")}
    env["SENTINEL_DATA"] = data
    r = subprocess.run([sys.executable, os.path.join(HERE, "test_ws_routes.py")], cwd=ROOT, env=env,
                       capture_output=True, text=True, timeout=120)
    check("tools/test_ws_routes.py still passes with the secret unset", r.returncode == 0, r.stdout[-300:])
    env["SENTINEL_APP_SECRET"] = secret
    env["SENTINEL_APP_MODE"] = "1"
    r = subprocess.run([sys.executable, os.path.join(HERE, "test_ws_routes.py")], cwd=ROOT, env=env,
                       capture_output=True, text=True, timeout=120)
    check("tools/test_ws_routes.py still passes with the secret set", r.returncode == 0,
          r.stdout[-300:].replace(secret, "<SECRET>"))

    # ======================================================================= v2 vectors, normaliser, rejects, proxy headers
    # (tools/test_hello_v2.py holds them; running it from here keeps them inside this suite's Done-when and mutation scope)
    r = subprocess.run([sys.executable, os.path.join(HERE, "test_hello_v2.py")], cwd=ROOT, capture_output=True, text=True,
                       timeout=600)
    check("tools/test_hello_v2.py (v2 vectors, endpoint normaliser, rejects, proxy-header list) passes", r.returncode == 0,
          "\n".join(l for l in (r.stdout + r.stderr).splitlines() if l.startswith("FAIL"))[:600])

    print("\n%d/%d passed" % (sum(PASS), len(PASS)))
    sys.exit(0 if all(PASS) else 1)


def verify_set(s, secret, cases, exp, base, data, log):
    k = secret.encode("ascii")
    api_pw, rtsp_pw = go2rtc_pws(secret)
    check("set: appsecret enabled", s["enabled"] is True)
    # ---- route manifest
    br = [tuple([r[0], tuple(r[1])]) for r in base["snap"]["routes"]]
    sr = [tuple([r[0], tuple(r[1])]) for r in s["snap"]["routes"]]
    extra = [r for r in sr if r not in br]
    gone = [r[0] for r in br if r not in sr]
    # U-10 closes the API docs when the secret is set; those are the only routes allowed to disappear
    check("set: route list is the baseline plus exactly one new route, GET /api/app/hello (only the U-10 docs "
          "routes may be absent)",
          len(extra) == 1 and extra[0][0] == HELLO and "GET" in extra[0][1] and set(extra[0][1]) <= {"GET", "HEAD"}
          and set(gone) <= {"/docs", "/docs/oauth2-redirect", "/openapi.json", "/redoc"}, (extra, gone))
    check("set: no WebSocket route added (the same two as before)",
          s["snap"]["ws"] == base["snap"]["ws"] == ["/api/playback/ws", "/ws"], s["snap"]["ws"])
    check("set: ROUTE_ROLES unchanged (the hello path gets no role entry; it is PUBLIC)",
          s["snap"]["roles"] == base["snap"]["roles"])
    pm = dict(s["public_match"])
    bm = dict(base["public_match"])
    check("set: PUBLIC now matches the hello path", pm.get(HELLO) is True)
    pm.pop(HELLO)
    bm.pop(HELLO)
    check("set: PUBLIC matches nothing else new (neighbour paths, trailing slash, case, sub-paths all unchanged)",
          pm == bm, {p: v for p, v in pm.items() if bm.get(p) != v})
    check("set: PUBLIC pattern differs from the baseline only by an alternative for the hello path",
          s["snap"]["public"] != base["snap"]["public"] and HELLO[1:] in s["snap"]["public"].replace("\\", ""))
    na, acc = s["na"], s["acc"]
    # ---- every case, no accounts and (case 0) accounts present
    wrong = []
    for i, e in enumerate(exp):
        for peer in ("127.0.0.1", "192.168.1.50"):
            r = na["%d/%s" % (i, peer)]
            j = parse_body(r) or {}
            if e is None:
                if r["s"] != 400 or "proof" in j or '"proof"' in r["b"]:
                    wrong.append((i, cases[i][0][:60], peer, r["s"]))
            else:
                nb, p = e
                good = (r["s"] == 200 and j.get("proof") == expect_proof(secret, nb, p, client=(peer, CLIENT_PORT))
                        and j.get("purpose") == p
                        and sorted(j) == ["proof", "purpose"] and len(j["proof"]) == 43)
                if not good:
                    wrong.append((i, cases[i][0][:60], peer, r["s"]))
    check("set: %d valid/invalid query cases x 2 peers: 200 with the D-18 proof, else 400 with no proof"
          % len(exp), not wrong, wrong[:5])
    valid_idx = [i for i, e in enumerate(exp) if e]
    check("set: valid requests are public (no cookie, no header, wrong header, junk cookie all 200)",
          all(na["%d/127.0.0.1" % i]["s"] == 200 for i in valid_idx))
    r0 = na["0/127.0.0.1"]
    j0 = parse_body(r0) or {}
    check("set: 200 has Cache-Control: no-store", [x.lower() for x in hdr(r0, "cache-control")] == ["no-store"],
          hdr(r0, "cache-control"))
    check("set: 200 is application/json", any("application/json" in x for x in hdr(r0, "content-type")))
    check("set: proof is 43 base64url characters without padding",
          len(j0.get("proof", "")) == 43 and bool(B64URL.fullmatch(j0.get("proof", "x="))))
    check("set: every valid answer has Cache-Control: no-store",
          all([x.lower() for x in hdr(na["%d/127.0.0.1" % i], "cache-control")] == ["no-store"] for i in valid_idx))
    # ---- literal vector structure & domain separation
    nb0, _ = exp[0]
    got = j0.get("proof")
    wrongs = {
        "no label": hmac43(k, nb0 + b"\x00" + b"http"),
        "label without NULs": hmac43(k, (LABEL.encode() + nb0 + b"http")),
        "only first NUL": hmac43(k, LABEL.encode() + b"\x00" + nb0 + b"http"),
        "only second NUL": hmac43(k, LABEL.encode() + nb0 + b"\x00" + b"http"),
        "label with space": hmac43(k, LABEL.encode() + b" " + nb0 + b" " + b"http"),
        "no purpose": hmac43(k, LABEL.encode() + b"\x00" + nb0),
        "no purpose, trailing NUL": hmac43(k, LABEL.encode() + b"\x00" + nb0 + b"\x00"),
        "nonce text instead of bytes": hmac43(k, LABEL.encode() + b"\x00" + b64u(nb0).encode() + b"\x00http"
                                              + b"\x00127.0.0.1\x008007\x00127.0.0.1\x0050000"),
        "purpose ws": expect_proof(secret, nb0, "ws"),
        "v1 label, v1 message (no endpoints)": hmac43(k, OLD_LABEL.encode() + b"\x00" + nb0 + b"\x00http"),
        "v1 label with the v2 endpoint fields": hmac43(
            k, OLD_LABEL.encode() + b"\x00" + nb0 + b"\x00http\x00127.0.0.1\x008007"
            + b"\x00127.0.0.1\x0050000"),
        "v2 label without endpoint fields": hmac43(k, LABEL.encode() + b"\x00" + nb0 + b"\x00http"),
        "v2 label, client port omitted": hmac43(k, LABEL.encode() + b"\x00" + nb0 + b"\x00http\x00127.0.0.1\x008007"
                                                 + b"\x00127.0.0.1"),
        "v2 label, endpoints swapped": expect_proof(secret, nb0, "http", server=("127.0.0.1", CLIENT_PORT),
                                                    client=("127.0.0.1", 8007)),
        "v2 label, separators dropped between endpoint fields": hmac43(
            k, LABEL.encode() + b"\x00" + nb0 + b"\x00http\x00" + b"127.0.0.1" + b"8007" + b"127.0.0.1" + b"50000"),
        "v2 label, other client port": expect_proof(secret, nb0, "http", client=("127.0.0.1", CLIENT_PORT + 1)),
        "v2 label, other client host": expect_proof(secret, nb0, "http", client=("192.168.1.50", CLIENT_PORT)),
        "v2 label, other server port": expect_proof(secret, nb0, "http", server=("127.0.0.1", 8008)),
        "v2 label, other server host": expect_proof(secret, nb0, "http", server=("127.0.0.2", 8007)),
        "go2rtc api label": api_pw,
        "go2rtc rtsp label": rtsp_pw,
        "key base64-decoded": hmac43(base64.urlsafe_b64decode(secret + "=" * (-len(secret) % 4)),
                                     LABEL.encode() + b"\x00" + nb0 + b"\x00http\x00127.0.0.1\x008007\x00127.0.0.1\x0050000"),
    }
    for name, val in wrongs.items():
        check("set: proof differs from the wrong construction '%s'" % name, got != val)
    check("set: proof equals the independently computed D-18 rev 2 value", got == expect_proof(secret, nb0, "http"))
    other = (parse_body(na["0/192.168.1.50"]) or {}).get("proof")
    check("set: the same nonce from another client host gives a different proof (the client endpoint is bound)",
          other == expect_proof(secret, nb0, "http", client=("192.168.1.50", CLIENT_PORT)) and other != got)
    check("set: the hello proof is not either derived go2rtc password and the two passwords differ",
          got not in (api_pw, rtsp_pw) and api_pw != rtsp_pw)
    check("set: p=http and p=ws give different proofs for one nonce (purpose is bound)",
          (parse_body(na["1/127.0.0.1"]) or {}).get("proof") != got)
    check("set: a different nonce gives a different proof",
          (parse_body(na["2/127.0.0.1"]) or {}).get("proof") != got)
    check("set: go2rtc credentials in the child are the independent derivation (hello added nothing to them)",
          s["g2r"] == [api_pw, rtsp_pw])
    # ---- accounts present: still public; protected paths still protected
    for peer in ("127.0.0.1", "192.168.1.50"):
        for ck in ("none", "bogus", "viewer", "admin"):
            r = acc["%s/%s" % (peer, ck)]
            j = parse_body(r) or {}
            check("set, accounts, %s cookie (%s): hello is 200 with the proof" % (ck, peer),
                  r["s"] == 200 and j.get("proof") == expect_proof(secret, nb0, "http", client=(peer, CLIENT_PORT)))
    check("set, accounts: an unknown sibling path is still 401 anonymous (the gate was not loosened)",
          acc["unk/127.0.0.1/none"]["s"] == 401 and acc["unk/192.168.1.50/none"]["s"] == 401
          and acc["me/127.0.0.1/none"]["s"] == 401)
    check("set, accounts: hello with a wrong X-Sentinel-App is still 200 (public)", acc["hdr_wrong"]["s"] == 200)
    check("set: POST to hello gives no proof and no 2xx (GET only)",
          not (200 <= na["post"]["s"] < 300) and "proof" not in (parse_body(na["post"]) or {})
          and not (200 <= acc["post"]["s"] < 300) and "proof" not in (parse_body(acc["post"]) or {}),
          (na["post"]["s"], acc["post"]["s"]))
    # ---- the secret never leaks
    blob = json.dumps({"na": na, "acc": acc})
    check("set: the secret appears in no response body or header", secret not in blob)
    check("set: the secret appears in no log record captured in the child", secret not in s["log"])
    check("set: the secret appears nowhere in the child's output", secret not in (log or ""))
    check("set: the secret appears nowhere in the scratch data tree (audit rows, db, logs)",
          not secret_in_tree(data, secret))
    check("set: the proofs and nonces are not logged",
          (got or "\0") not in s["log"] and b64u(nb0) not in s["log"])


if __name__ == "__main__":
    if "--child" in sys.argv:
        child()
    else:
        main()
