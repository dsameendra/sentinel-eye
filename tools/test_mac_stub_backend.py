"""Checks for tools/mac_stub_backend.py, the data-driven stub backend the macOS UI tests talk to (docs/mac/PLAN.md U-02,
SPEC M-026 / AC-814 harness / D-18). Pure Python, loopback only, scratch directory only; nothing touches data/.

   .venv/bin/python3 tools/test_mac_stub_backend.py

Interface this file pins (the implementer follows it):
  python3 tools/mac_stub_backend.py --port N [--scenario S] [--settings full|redacted|seed8] [--secret SECRET]
                                    [--routes-dir DIR]     # default tools/stub_routes; every *.json in it is loaded
  stub_routes/*.json = a JSON list of entries {method, path (regex, full match), scenarios (optional list), status,
                       body (JSON), delay_ms (optional), match (optional dict: every pair must equal the same key in
                       the JSON request body)}; no entry matches -> 404.
  GET /__stub/requests -> {"count": N, ...}: requests served so far; N rises with each request.
  --secret S: GET /api/app/hello?n=<43 chars>&p=http|ws -> {"proof","purpose"} per SPEC SEC-a2; without --secret: 404.
"""
import base64
import hashlib
import hmac
import json
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
STUB = ROOT / "tools" / "mac_stub_backend.py"
PASS = []


def check(name, ok):
    print(("PASS " if ok else "FAIL ") + name)
    PASS.append(bool(ok))


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def call(port, method, path, body=None, timeout=5):
    data = None if body is None else json.dumps(body).encode()
    req = urllib.request.Request(f"http://127.0.0.1:{port}{path}", data=data, method=method,
                                 headers={"Content-Type": "application/json"} if data is not None else {})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            raw = r.read()
            code = r.status
    except urllib.error.HTTPError as e:
        raw, code = e.read(), e.code
    try:
        return code, json.loads(raw) if raw else None
    except ValueError:
        return code, raw


class Stub:
    def __init__(self, *args):
        self.port = free_port()
        self.proc = subprocess.Popen([sys.executable, str(STUB), "--port", str(self.port), *args],
                                     stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, cwd=str(ROOT))
        self.up = False
        for _ in range(60):
            if self.proc.poll() is not None:
                break
            try:
                socket.create_connection(("127.0.0.1", self.port), 0.2).close()
                self.up = True
                break
            except OSError:
                time.sleep(0.1)

    def stop(self):
        if self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(5)
            except subprocess.TimeoutExpired:
                self.proc.kill()
        if self.proc.stderr:
            self.proc.stderr.close()


ME_KEYS = {"auth_enabled", "via", "role", "limited", "session_id", "user"}
USER_KEYS = {"id", "username", "kind", "label", "role", "has_totp", "avatar"}
SCENARIOS = ["none", "anon-noaccounts", "anon-accounts", "viewer", "operator", "admin", "admin-limited",
             "device-viewer", "bypass-viewer"]

check("tools/mac_stub_backend.py exists", STUB.is_file())
check("tools/stub_routes/core.json exists", (ROOT / "tools/stub_routes/core.json").is_file())

if not STUB.is_file():
    print(f"{sum(PASS)}/{len(PASS)} passed")
    sys.exit(1)

for sc in SCENARIOS:
    s = Stub("--scenario", sc)
    try:
        check(f"[{sc}] stub starts", s.up)
        code, me = call(s.port, "GET", "/api/auth/me") if s.up else (0, None)
        check(f"[{sc}] GET /api/auth/me is 200 JSON object", code == 200 and isinstance(me, dict))
        if isinstance(me, dict):
            check(f"[{sc}] me has exactly the keys of auth_api._me", set(me) == ME_KEYS)
            if me.get("user") is None:
                check(f"[{sc}] anonymous: user is null and role is null", me.get("user") is None and me.get("role") is None)
            else:
                check(f"[{sc}] user has exactly {sorted(USER_KEYS)}", set(me["user"]) == USER_KEYS)
                check(f"[{sc}] user.role equals me.role", me["user"]["role"] == me["role"])
            if sc in ("viewer", "operator", "admin", "admin-limited"):
                want = "admin" if sc == "admin-limited" else sc
                check(f"[{sc}] role is {want}", me.get("role") == want)
                check(f"[{sc}] limited is {sc == 'admin-limited'}", me.get("limited") is (sc == "admin-limited"))
            if sc in ("none", "anon-noaccounts", "anon-accounts"):
                check(f"[{sc}] role is null", me.get("role") is None)
            if sc == "anon-accounts":
                check("[anon-accounts] auth_enabled true", me.get("auth_enabled") is True)
            if sc == "anon-noaccounts":
                check("[anon-noaccounts] auth_enabled false", me.get("auth_enabled") is False)
    finally:
        s.stop()

# a different scenario must not give the same me as admin (the flag is honoured, not ignored)
a, b = Stub("--scenario", "admin"), Stub("--scenario", "viewer")
try:
    check("admin and viewer scenarios differ", a.up and b.up and call(a.port, "GET", "/api/auth/me")[1]
          != call(b.port, "GET", "/api/auth/me")[1])
finally:
    a.stop(); b.stop()

# request counter
s = Stub("--scenario", "admin")
try:
    c0 = call(s.port, "GET", "/__stub/requests")
    check("GET /__stub/requests answers {count: int}", c0[0] == 200 and isinstance(c0[1], dict)
          and isinstance(c0[1].get("count"), int))
    n0 = c0[1]["count"] if isinstance(c0[1], dict) else -1
    for _ in range(3):
        call(s.port, "GET", "/api/status")
    n1 = call(s.port, "GET", "/__stub/requests")[1]["count"]
    check("counter rises by 3 after 3 requests (the read itself may or may not count)", 3 <= n1 - n0 <= 4)
    call(s.port, "GET", "/api/auth/me")
    n2 = call(s.port, "GET", "/__stub/requests")[1]["count"]
    check("counter keeps increasing", n2 > n1)
    code, st = call(s.port, "GET", "/api/status")
    check("GET /api/status 200 JSON", code == 200 and isinstance(st, (dict, list)))
    check("GET /api/timeline/tz 200", call(s.port, "GET", "/api/timeline/tz")[0] == 200)
    check("unknown path answers 404", call(s.port, "GET", "/api/definitely/not/here")[0] == 404)
finally:
    s.stop()

# settings fixtures
for fx in ("full", "redacted", "seed8"):
    s = Stub("--scenario", "admin", "--settings", fx)
    try:
        code, st = call(s.port, "GET", "/api/settings")
        check(f"[settings {fx}] GET /api/settings 200 JSON object", code == 200 and isinstance(st, dict))
        if not isinstance(st, dict):
            continue
        if fx == "redacted":
            check("redacted settings carry channel_zero and configured", {"channel_zero", "configured"} <= set(st))
            check("redacted settings carry no connection/password", "connection" not in st and "password" not in json.dumps(st))
        if fx == "seed8":
            ids = [c.get("id") for c in st.get("channels", [])]
            check("seed8 has placeholder channels c1..c8", ids == [f"c{i}" for i in range(1, 9)])
        if fx == "full":
            check("full settings have channels and connection", bool(st.get("channels")) and "connection" in st)
        if fx != "redacted":
            put = dict(st)
            code, _ = call(s.port, "PUT", "/api/settings", put)
            check(f"[settings {fx}] PUT /api/settings accepted (2xx)", 200 <= code < 300)
    finally:
        s.stop()

# POST /api/auth/login exists
s = Stub("--scenario", "anon-accounts")
try:
    code, _ = call(s.port, "POST", "/api/auth/login", {"username": "u", "password": "p"})
    check("POST /api/auth/login is routed (not 404/405)", code not in (404, 405, 0))
finally:
    s.stop()

# --secret answers the D-18 hello
secret = base64.urlsafe_b64encode(os.urandom(32)).rstrip(b"=").decode()
# D-20 / SEC-b: the HMAC key is the ASCII bytes of the secret string as carried in the variable, NOT its base64-decoded form.
key = secret.encode("ascii")
# Cross-check of that convention against app/appsecret.py (a child with the env set; the module pops the variable at import):
# its go2rtc API password is HMAC(ASCII secret, "sentinel-eye/go2rtc-api/v1"), so the same key rule must give the same value here.
_child = subprocess.run(
    [sys.executable, "-c", "import sys; sys.path.insert(0, sys.argv[1]); import appsecret; "
     "print(appsecret.go2rtc_credentials().api_password)", str(ROOT / "app")],
    capture_output=True, text=True, timeout=30, env={**os.environ, "SENTINEL_APP_SECRET": secret})
_want_api = base64.urlsafe_b64encode(hmac.new(key, b"sentinel-eye/go2rtc-api/v1", hashlib.sha256).digest()).rstrip(b"=").decode()[:43]
check("key convention: appsecret's go2rtc API password equals HMAC(ASCII secret, label)",
      _child.returncode == 0 and _child.stdout.strip() == _want_api)
nonce = base64.urlsafe_b64encode(os.urandom(32)).rstrip(b"=").decode()
nb = base64.urlsafe_b64decode(nonce + "=")


def proof(purpose):
    msg = b"sentinel-eye/app-hello/v1\0" + nb + b"\0" + purpose.encode()
    return base64.urlsafe_b64encode(hmac.new(key, msg, hashlib.sha256).digest()).rstrip(b"=").decode()[:43]


s = Stub("--scenario", "admin", "--secret", secret)
try:
    for p in ("http", "ws"):
        code, body = call(s.port, "GET", f"/api/app/hello?n={nonce}&p={p}")
        check(f"hello p={p}: 200 with the SEC-a2 proof",
              code == 200 and isinstance(body, dict) and body.get("proof") == proof(p) and body.get("purpose") == p)
    check("hello proof differs per purpose", proof("http") != proof("ws"))
    code, body = call(s.port, "GET", f"/api/app/hello?n={nonce}&p=http")
    check("the secret never appears in a hello answer", secret not in json.dumps(body))
finally:
    s.stop()
s = Stub("--scenario", "admin")
try:
    check("without --secret the hello path is 404", call(s.port, "GET", f"/api/app/hello?n={nonce}&p=http")[0] == 404)
finally:
    s.stop()

# data-driven: a new routes file is picked up with no edit to the stub or to core.json
tmp = Path(tempfile.mkdtemp(prefix="stubroutes-"))
try:
    rd = tmp / "routes"
    rd.mkdir()
    for f in (ROOT / "tools/stub_routes").glob("*.json"):
        shutil.copy(f, rd / f.name)
    (rd / "zz_unit.json").write_text(json.dumps([
        {"method": "GET", "path": r"/api/zz/ping", "status": 201, "body": {"pong": 1}},
        {"method": "GET", "path": r"/api/zz/item/\d+", "status": 200, "body": {"item": True}},
        {"method": "GET", "path": r"/api/zz/adminonly", "scenarios": ["admin"], "status": 200, "body": {"a": 1}},
        {"method": "GET", "path": r"/api/zz/slow", "status": 200, "body": {}, "delay_ms": 400},
        {"method": "POST", "path": r"/api/zz/echo", "match": {"mode": "x"}, "status": 202, "body": {"matched": "x"}},
        {"method": "POST", "path": r"/api/zz/echo", "status": 400, "body": {"matched": None}},
    ]))
    s = Stub("--scenario", "admin", "--routes-dir", str(rd))
    try:
        check("stub starts with a custom routes dir", s.up)
        check("new file route: status and body come from the JSON", call(s.port, "GET", "/api/zz/ping") == (201, {"pong": 1}))
        check("path is a regex", call(s.port, "GET", "/api/zz/item/42")[0] == 200)
        check("regex is a full match", call(s.port, "GET", "/api/zz/item/42x")[0] == 404)
        check("method must match", call(s.port, "POST", "/api/zz/ping", {})[0] in (404, 405))
        check("scenario filter: listed scenario sees the route", call(s.port, "GET", "/api/zz/adminonly")[0] == 200)
        t = time.time()
        call(s.port, "GET", "/api/zz/slow")
        check("delay_ms delays the answer", time.time() - t >= 0.35)
        check("request-body match picks the first matching entry", call(s.port, "POST", "/api/zz/echo", {"mode": "x"}) == (202, {"matched": "x"}))
        check("request-body mismatch falls through to the next entry", call(s.port, "POST", "/api/zz/echo", {"mode": "y"})[0] == 400)
        check("core.json routes still served alongside", call(s.port, "GET", "/api/auth/me")[0] == 200)
    finally:
        s.stop()
    s = Stub("--scenario", "viewer", "--routes-dir", str(rd))
    try:
        check("scenario filter: other scenario does not see the route", call(s.port, "GET", "/api/zz/adminonly")[0] == 404)
    finally:
        s.stop()
    s = Stub("--scenario", "admin")  # default dir does not include the scratch file
    try:
        check("default routes dir is tools/stub_routes (scratch file not loaded)", call(s.port, "GET", "/api/zz/ping")[0] == 404)
    finally:
        s.stop()
finally:
    shutil.rmtree(tmp, ignore_errors=True)

print(f"{sum(PASS)}/{len(PASS)} passed")
sys.exit(0 if all(PASS) else 1)
