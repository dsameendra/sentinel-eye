"""Stub backend for the macOS UI tests (docs/mac/PLAN.md U-02, SPEC M-026): a tiny stdlib HTTP server whose routes are
DATA. It loads every *.json in --routes-dir (default tools/stub_routes) and answers from them; a later unit adds its own
file there and never edits this script or another unit's file.

    python3 tools/mac_stub_backend.py --port N [--scenario S] [--settings full|redacted|seed8] [--secret SECRET]
                                      [--routes-dir DIR] [--docs]

A routes file is a JSON list of entries, tried in file-name order, then list order; the first match answers:
  method      GET/POST/PUT/...
  path        regular expression, full match against the path without the query
  scenarios   optional list; the entry applies only to those --scenario values
  when        optional list of tags that must all be active: "settings:<fixture>", "docs" (--docs), "secret" (--secret)
  match       optional dict; every pair must equal the same key of the JSON request body
  status      HTTP status (default 200); body: JSON answer (default null -> empty body); delay_ms: sleep before answering
No entry matches -> 404 {"detail": "Not Found"}. Built-ins: GET /__stub/requests -> {"count": N} (all requests served so
far, that one included) and, with --secret, GET /api/app/hello?n=<nonce>&p=http|ws -> the SEC-a2 / D-18 rev 2 proof bound to the request's own socket endpoints (the real
client path); without --secret the hello path is a plain 404. Binds 127.0.0.1 only, no outbound calls.
"""
import argparse
import base64
import hashlib
import hmac
import ipaddress
import json
import re
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlparse

SCENARIOS = ("none", "anon-noaccounts", "anon-accounts", "viewer", "operator", "admin", "admin-limited",
             "device-viewer", "bypass-viewer")
MAX_BODY = 1024 * 1024   # a request body above this answers 413 unread
HELLO_LABEL = b"sentinel-eye/app-hello/v2"


PROXY_HEADERS = ("forwarded", "x-forwarded-for", "x-real-ip", "cf-connecting-ip", "true-client-ip", "x-client-ip",
                 "x-original-forwarded-for", "x-cluster-client-ip", "fastly-client-ip", "forwarded-for", "via")


def norm_host(h):
    ip = ipaddress.ip_address(h.split("%")[0])
    if ip.version == 6 and ip.ipv4_mapped is not None:
        ip = ip.ipv4_mapped
    return str(ip)


def norm_port(p):
    if type(p) is not int or not 1 <= p <= 65535:
        raise ValueError("port")
    return str(p)


def b64u_decode(s: str) -> bytes:
    return base64.urlsafe_b64decode(s + "=" * (-len(s) % 4))


def load_routes(directory: Path):
    routes = []
    for f in sorted(directory.glob("*.json")):
        for e in json.loads(f.read_text()):
            e = dict(e)
            e["_re"] = re.compile(e["path"])
            routes.append(e)
    return routes


class State:
    def __init__(self, args):
        self.scenario = args.scenario
        self.tags = {f"settings:{args.settings}"}
        if args.docs:
            self.tags.add("docs")
        self.key = None
        if args.secret:
            self.tags.add("secret")
            self.key = args.secret.encode("ascii")  # D-20: the ASCII secret string is the key, not its decoded form
        self.routes = load_routes(Path(args.routes_dir))
        self.count = 0
        self.lock = threading.Lock()

    def find(self, method, path, body):
        for e in self.routes:
            if e["method"].upper() != method or not e["_re"].fullmatch(path):
                continue
            if "scenarios" in e and self.scenario not in e["scenarios"]:
                continue
            if not set(e.get("when", [])) <= self.tags:
                continue
            m = e.get("match")
            if m and not (isinstance(body, dict) and all(k in body and body[k] == v for k, v in m.items())):
                continue
            return e
        return None

    def hello(self, query, server, client, headers=()):
        n, p = query.get("n", [""])[0], query.get("p", [""])[0]
        try:
            nb = b64u_decode(n)
        except ValueError:
            nb = b""
        if len(n) != 43 or len(nb) != 32 or p not in ("http", "ws"):
            return 400, {"detail": "Bad hello"}
        for h in headers:   # a proxy header would let a relay claim other endpoints (U-12 list)
            h = h.lower()
            if h in PROXY_HEADERS or h.startswith("x-forwarded-"):
                return 400, {"detail": "Bad hello"}
        try:
            fields = [norm_host(server[0]), norm_port(server[1]), norm_host(client[0]), norm_port(client[1])]
        except (ValueError, IndexError, TypeError):
            return 400, {"detail": "Bad hello"}
        msg = b"\0".join([HELLO_LABEL, nb, p.encode()] + [f.encode() for f in fields])
        mac = hmac.new(self.key, msg, hashlib.sha256).digest()
        return 200, {"proof": base64.urlsafe_b64encode(mac).rstrip(b"=").decode()[:43], "purpose": p}


def make_handler(state: State):
    class H(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *a):
            pass

        def send_json(self, status, body, extra=None):
            raw = b"" if body is None else json.dumps(body).encode()
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(raw)))
            for k, v in (extra or {}).items():
                self.send_header(k, v)
            self.end_headers()
            self.wfile.write(raw)

        def serve(self):
            u = urlparse(self.path)
            cl = (self.headers.get("Content-Length") or "0").strip()
            if not (cl.isascii() and cl.isdigit()):
                self.close_connection = True
                return self.send_json(400, {"detail": "Bad Content-Length"}, {"Connection": "close"})
            n = int(cl)
            if n > MAX_BODY:   # answered without reading the body
                self.close_connection = True
                return self.send_json(413, {"detail": "Request too large"}, {"Connection": "close"})
            raw = self.rfile.read(n) if n else b""
            try:
                body = json.loads(raw) if raw else None
            except ValueError:
                body = None
            with state.lock:
                state.count += 1
                count = state.count
            method = self.command.upper()
            if u.path == "/__stub/requests" and method == "GET":
                return self.send_json(200, {"count": count, "scenario": state.scenario})
            if u.path == "/api/app/hello" and method == "GET" and state.key is not None:
                code, b = state.hello(parse_qs(u.query), self.connection.getsockname(), self.connection.getpeername(), self.headers.keys())
                return self.send_json(code, b, {"Cache-Control": "no-store"})
            e = state.find(method, u.path, body)
            if e is None:
                return self.send_json(404, {"detail": "Not Found"})
            if e.get("delay_ms"):
                time.sleep(e["delay_ms"] / 1000)
            self.send_json(e.get("status", 200), e.get("body"))

        do_GET = do_POST = do_PUT = do_PATCH = do_DELETE = serve

    return H


def main():
    here = Path(__file__).resolve().parent
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, required=True)
    ap.add_argument("--scenario", choices=SCENARIOS, default="admin")
    ap.add_argument("--settings", choices=("full", "redacted", "seed8"), default="full")
    ap.add_argument("--secret", default="")
    ap.add_argument("--routes-dir", default=str(here / "stub_routes"))
    ap.add_argument("--docs", action="store_true", help="answer /openapi.json, /docs and /redoc with 200 instead of 404")
    args = ap.parse_args()
    srv = ThreadingHTTPServer(("127.0.0.1", args.port), make_handler(State(args)))
    srv.daemon_threads = True
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass
    sys.exit(0)


if __name__ == "__main__":
    main()
