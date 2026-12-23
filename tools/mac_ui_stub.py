"""Backends for the macOS XCUITests, all in one process: every fixed scenario of tools/mac_stub_backend.py on its own
port, plus "signin", which adds what that data-only stub can't do: accounts, session cookies, a two-factor challenge and
two-factor setup. State is per session, so one process serves the whole suite and every app launch starts signed out.

    SENTINEL_UI_STUB_SECRET=... python3 tools/mac_ui_stub.py --ports-file FILE

Writes "name=port,name=port" to FILE once every port is listening, then serves until it is killed. The app secret comes
from the environment, not the command line. Loopback only, synthetic accounts only. mac/build/ui_tests.sh runs it.

Accounts on "signin" (password "correct-horse-battery" for all): viewer, operator, admin; limited (must set up
two-factor); twofactor (asks for the code 123456 or the recovery code abcd-1234); throttled (always answers 429).
"""
import argparse
import copy
import json
import os
import secrets
import sys
import threading
from http.server import ThreadingHTTPServer
from pathlib import Path
from urllib.parse import urlparse

sys.path.insert(0, str(Path(__file__).resolve().parent))
import mac_stub_backend as stub

FIXED = ("none", "anon-noaccounts", "viewer", "operator", "admin", "device-viewer", "bypass-viewer")
PASSWORD = "correct-horse-battery"
CODE = "123456"
RECOVERY = "abcd-1234"
ACCOUNTS = {"viewer": "viewer", "operator": "operator", "admin": "admin", "limited": "admin-limited",
            "twofactor": "operator", "throttled": "viewer"}   # username -> scenario whose `me` it gets
COOKIE = "se_session"


def scenario_state(scenario, secret):
    return stub.State(argparse.Namespace(scenario=scenario, settings="redacted", docs=False, secret=secret,
                                         routes_dir=str(Path(__file__).resolve().parent / "stub_routes")))


class Accounts:
    def __init__(self, secret):
        self.me = {}
        for user, scenario in ACCOUNTS.items():
            me = copy.deepcopy(scenario_state(scenario, secret).find("GET", "/api/auth/me", None)["body"])
            me["user"]["username"] = user
            self.me[user] = me
        self.sessions, self.challenges = {}, {}
        self.lock = threading.Lock()


def make_signin_handler(state, accounts):
    class H(stub.make_handler(state)):
        def token(self):
            for part in (self.headers.get("Cookie") or "").split(";"):
                k, _, v = part.strip().partition("=")
                if k == COOKIE:
                    return v
            return None

        def json_body(self):
            n = int(self.headers.get("Content-Length") or 0)
            body = json.loads(self.rfile.read(n) or b"{}")
            return body if isinstance(body, dict) else {}

        def start_session(self, user):
            token = secrets.token_urlsafe(32)
            me = copy.deepcopy(accounts.me[user])
            accounts.sessions[token] = me
            self.send_json(200, me, {"Set-Cookie": f"{COOKIE}={token}; HttpOnly; Path=/; SameSite=strict"})

        def login(self, body):
            user = str(body.get("username", ""))
            if user == "throttled":
                return self.send_json(429, {"detail": "Too many attempts; try again later"}, {"Retry-After": "30"})
            if user not in ACCOUNTS or body.get("password") != PASSWORD:
                return self.send_json(401, {"detail": "Wrong username or password"})
            if user == "twofactor":
                challenge = secrets.token_urlsafe(24)
                accounts.challenges[challenge] = user
                return self.send_json(200, {"totp_required": True, "challenge": challenge})
            self.start_session(user)

        def login_totp(self, body):
            user = accounts.challenges.get(body.get("challenge"))
            if user is None:
                return self.send_json(401, {"detail": "That sign-in took too long; start again"})
            if body.get("code") not in (CODE, RECOVERY):
                return self.send_json(401, {"detail": "That code isn't right"})
            del accounts.challenges[body["challenge"]]
            self.start_session(user)

        def dispatch(self):
            route = (self.command, urlparse(self.path).path)
            with accounts.lock:
                me = accounts.sessions.get(self.token())
                if route == ("POST", "/api/auth/login"):
                    return self.login(self.json_body())
                if route == ("POST", "/api/auth/login/totp"):
                    return self.login_totp(self.json_body())
                if route == ("POST", "/api/auth/logout"):
                    self.json_body()
                    accounts.sessions.pop(self.token(), None)
                    return self.send_json(200, {"ok": True}, {"Set-Cookie": f'{COOKIE}=""; Max-Age=0; Path=/'})
                if me is not None and route == ("GET", "/api/auth/me"):
                    return self.send_json(200, me)
                if me is not None and route == ("POST", "/api/auth/totp/begin"):
                    self.json_body()
                    key = "JBSWY3DPEHPK3PXP"
                    return self.send_json(200, {"secret": key, "uri": f"otpauth://totp/Sentinel%20Eye:stub?secret={key}"})
                if me is not None and route == ("POST", "/api/auth/totp/confirm"):
                    if self.json_body().get("code") != CODE:
                        return self.send_json(400, {"detail": "That code isn't right; check the time on your phone"})
                    me["limited"] = False
                    me["user"]["has_totp"] = True
                    return self.send_json(200, {"recovery_codes": [f"aaaa-000{i}" for i in range(8)]})
            self.serve()

        do_GET = do_POST = do_PUT = do_PATCH = do_DELETE = dispatch

    return H


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--ports-file", required=True)
    args = ap.parse_args()
    secret = os.environ.pop("SENTINEL_UI_STUB_SECRET", "")
    if len(secret) < 32:
        sys.exit("SENTINEL_UI_STUB_SECRET must hold the app secret")

    handlers = {name: stub.make_handler(scenario_state(name, secret)) for name in FIXED}
    handlers["signin"] = make_signin_handler(scenario_state("anon-accounts", secret), Accounts(secret))
    servers = {name: ThreadingHTTPServer(("127.0.0.1", 0), h) for name, h in handlers.items()}
    for srv in servers.values():
        srv.daemon_threads = True
        threading.Thread(target=srv.serve_forever, daemon=True).start()

    tmp = Path(args.ports_file + ".tmp")
    tmp.write_text(",".join(f"{name}={srv.server_address[1]}" for name, srv in servers.items()))
    tmp.replace(args.ports_file)
    threading.Event().wait()


if __name__ == "__main__":
    main()
