"""Channel-bound hello against the REAL server.app on real sockets, plus a relay (U-98; docs/mac/SPEC.md SEC-a2, AC-021,
AC-025, AC-026, AC-029, D-18 rev 2). Written from the spec only.

A child interpreter serves server.app with uvicorn (programmatic API, pre-bound sockets, proxy_headers=False, as serve.py
will) on 127.0.0.1:P1, [::1]:P2 and a dual-stack [::]:P3 (the last two only when the host supports them; their absence
is printed, never silently counted). The parent holds a small REFERENCE CLIENT standing in for U-92's VerifiedConnection:
per connection it sends a hello with a fresh 32-byte nonce and no credential header, computes the expected v2 proof from
ITS OWN socket endpoints (getsockname = client, getpeername = server; never from the URL), compares in constant time and
only on a match writes the credentialed request on the SAME connection. Through a byte-forwarding TCP relay in front of
the real backend the proof the backend returns is bound to the relay's upstream endpoints, so the client refuses and the
relay's capture holds zero bytes of X-Sentinel-App, Cookie, the secret or an upgrade request.

   .venv/bin/python3 tools/test_hello_binding.py
"""
import base64
import hashlib
import hmac
import ipaddress
import json
import os
import secrets
import socket
import subprocess
import sys
import tempfile
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
LABEL = b"sentinel-eye/app-hello/v2"
PASS = []


def check(name, ok, extra=""):
    PASS.append(bool(ok))
    print(("PASS " if ok else "FAIL ") + name + (("  [%s]" % (extra,)) if (extra and not ok) else ""), flush=True)


def b64u(raw):
    return base64.urlsafe_b64encode(raw).decode("ascii").rstrip("=")


def norm_host(h):
    ip = ipaddress.ip_address(h.split("%")[0])
    if ip.version == 6 and ip.ipv4_mapped is not None:
        ip = ip.ipv4_mapped
    return str(ip)


def expected_proof(secret, nonce_bytes, purpose, server, client):
    msg = (LABEL + b"\0" + nonce_bytes + b"\0" + purpose.encode() + b"\0" + norm_host(server[0]).encode() + b"\0"
           + str(server[1]).encode() + b"\0" + norm_host(client[0]).encode() + b"\0" + str(client[1]).encode())
    return b64u(hmac.new(secret.encode("ascii"), msg, hashlib.sha256).digest())[:43]


# ---------------------------------------------------------------------------------------------- backend child

def child():
    sys.path.insert(0, os.path.join(ROOT, "app"))
    import asyncio
    import appsecret  # noqa: F401
    import server
    import uvicorn

    class FakeGo2rtc:
        def status(self):
            return {}

        def up(self):
            return True

    server.state["go2rtc"] = FakeGo2rtc()
    server.db.init()
    socks, ports = [], {}

    def bind(name, fam, addr, dual=False):
        try:
            s = socket.socket(fam, socket.SOCK_STREAM)
            s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            if fam == socket.AF_INET6:
                s.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0 if dual else 1)
            s.bind((addr, 0))
            s.listen(64)
            s.setblocking(False)
            socks.append(s)
            ports[name] = s.getsockname()[1]
        except OSError as e:
            ports[name] = "unavailable: %s" % e

    bind("v4", socket.AF_INET, "127.0.0.1")
    bind("v6", socket.AF_INET6, "::1")
    bind("dual", socket.AF_INET6, "::", dual=True)
    cfg = uvicorn.Config(server.app, proxy_headers=False, lifespan="off", log_level="warning", access_log=False)
    srv = uvicorn.Server(cfg)
    print("READY " + json.dumps(ports), flush=True)
    asyncio.run(srv.serve(sockets=socks))


# ---------------------------------------------------------------------------------------------- reference client

class Refused(Exception):
    pass


def read_response(sock, timeout=5.0):
    sock.settimeout(timeout)
    buf = b""
    while b"\r\n\r\n" not in buf:
        d = sock.recv(65536)
        if not d:
            break
        buf += d
    head, _, rest = buf.partition(b"\r\n\r\n")
    lines = head.split(b"\r\n")
    status = int(lines[0].split()[1]) if lines and lines[0].startswith(b"HTTP/") else 0
    hdrs = {}
    for ln in lines[1:]:
        k, _, v = ln.partition(b":")
        hdrs[k.strip().lower().decode()] = v.strip().decode()
    n = int(hdrs.get("content-length", "0"))
    while len(rest) < n:
        d = sock.recv(65536)
        if not d:
            break
        rest += d
    return status, hdrs, rest[:n]


def verified_connect(addr, secret, purpose="http", nonce=None):
    """Open a connection, run the v2 hello on it, return (sock, proof_info). Raises Refused with NO credential written."""
    s = socket.create_connection(addr, timeout=5)
    local, remote = s.getsockname()[:2], s.getpeername()[:2]
    nb = nonce if nonce is not None else secrets.token_bytes(32)
    s.sendall(("GET /api/app/hello?n=%s&p=%s HTTP/1.1\r\nHost: %s:%d\r\nConnection: keep-alive\r\n\r\n"
               % (b64u(nb), purpose, addr[0], addr[1])).encode())
    try:
        status, hdrs, body = read_response(s)
        j = json.loads(body)
    except Exception as e:
        s.close()
        raise Refused("unparseable hello answer: %r" % (e,))
    want = expected_proof(secret, nb, purpose, remote, local)
    got = j.get("proof", "") if isinstance(j, dict) else ""
    ok = (status == 200 and isinstance(j, dict) and j.get("purpose") == purpose
          and hmac.compare_digest(got.encode(), want.encode()))
    if not ok:
        s.close()
        raise Refused("hello status %s" % status)
    return s, {"local": local, "remote": remote, "proof": got, "want": want, "nonce": nb}


def must_verify(addr, secret, purpose="http"):
    """For the direct (non-relay) cases: a Refused becomes (None, None) so the check fails instead of the run crashing."""
    try:
        return verified_connect(addr, secret, purpose)
    except Refused as e:
        print("note: direct connection to %s was refused by the reference client: %s" % (addr, e))
        return None, None


def credentialed_get(s, path, secret, cookie):
    s.sendall(("GET %s HTTP/1.1\r\nHost: backend\r\nX-Sentinel-App: %s\r\nCookie: sentinel_session=%s\r\n\r\n"
               % (path, secret, cookie)).encode())
    return read_response(s)


def raw_hello(addr, nb, purpose="http"):
    s = socket.create_connection(addr, timeout=5)
    try:
        local, remote = s.getsockname()[:2], s.getpeername()[:2]
        s.sendall(("GET /api/app/hello?n=%s&p=%s HTTP/1.1\r\nHost: x\r\n\r\n" % (b64u(nb), purpose)).encode())
        st, h, body = read_response(s)
        return st, (json.loads(body) if body else {}), local, remote
    finally:
        s.close()


# ---------------------------------------------------------------------------------------------- relay

class Relay:
    """Listens on 127.0.0.1:<port> and forwards every byte to `target`; records client->upstream bytes."""

    def __init__(self, target, inject=None):
        self.target, self.inject = target, inject
        self.captured = []        # one bytes object per accepted connection (client -> upstream)
        self.upstream = []        # (local, remote) of each upstream socket, i.e. the endpoints the backend sees
        self.lock = threading.Lock()
        self.srv = socket.socket()
        self.srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.srv.bind(("127.0.0.1", 0))
        self.srv.listen(16)
        self.port = self.srv.getsockname()[1]
        threading.Thread(target=self._accept, daemon=True).start()

    def _accept(self):
        while True:
            try:
                c, _ = self.srv.accept()
            except OSError:
                return
            threading.Thread(target=self._serve, args=(c,), daemon=True).start()

    def _serve(self, c):
        try:
            u = socket.create_connection(self.target, timeout=5)
        except OSError:
            c.close()
            return
        idx = len(self.captured)
        with self.lock:
            self.captured.append(b"")
            self.upstream.append((u.getsockname()[:2], u.getpeername()[:2]))
        first = [True]

        def up():
            try:
                while True:
                    d = c.recv(65536)
                    if not d:
                        break
                    with self.lock:
                        self.captured[idx] += d
                    if first[0] and self.inject:
                        first[0] = False
                        head, sep, rest = d.partition(b"\r\n")
                        d = head + b"\r\n" + self.inject + b"\r\n" + rest
                    u.sendall(d)
            except OSError:
                pass
            finally:
                try:
                    u.shutdown(socket.SHUT_WR)
                except OSError:
                    pass

        def down():
            try:
                while True:
                    d = u.recv(65536)
                    if not d:
                        break
                    c.sendall(d)
            except OSError:
                pass
            finally:
                try:
                    c.close()
                except OSError:
                    pass

        threading.Thread(target=up, daemon=True).start()
        threading.Thread(target=down, daemon=True).start()

    def total(self):
        with self.lock:
            return b"".join(self.captured)

    def close(self):
        self.srv.close()


def main():
    secret = b64u(secrets.token_bytes(32))
    cookie = b64u(secrets.token_bytes(24))
    data = tempfile.mkdtemp(prefix="se-hello-bind-")
    env = {k: v for k, v in os.environ.items() if k not in ("SENTINEL_APP_SECRET", "SENTINEL_APP_MODE")}
    env.update({"SENTINEL_DATA": data, "SENTINEL_APP_SECRET": secret, "SENTINEL_APP_MODE": "1"})
    p = subprocess.Popen([sys.executable, os.path.abspath(__file__), "--child"], env=env, cwd=ROOT,
                         stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    ports = None
    try:
        t0 = time.time()
        while time.time() - t0 < 60:
            line = p.stdout.readline()
            if line.startswith("READY "):
                ports = json.loads(line[6:])
                break
            if p.poll() is not None:
                break
        check("backend child serving server.app on real sockets", ports is not None,
              (p.stderr.read() if p.poll() is not None else "")[-1500:].replace(secret, "<SECRET>"))
        if ports is None:
            sys.exit(1)
        time.sleep(0.5)
        v4 = ("127.0.0.1", ports["v4"])
        has6 = isinstance(ports["v6"], int)
        hasd = isinstance(ports["dual"], int)
        print("note: IPv6 loopback socket %s; dual-stack socket %s" % (
            "bound" if has6 else ports["v6"], "bound" if hasd else ports["dual"]))

        # ---------------- direct, IPv4
        s, info = must_verify(v4, secret)
        check("direct IPv4: the client's expected proof (from its own endpoints) equals the backend's, connection verified",
              s is not None and info["proof"] == info["want"])
        st, j = 0, {}
        if s is not None:
            st, h, body = credentialed_get(s, "/api/auth/me", secret, cookie)
            j = json.loads(body) if body else {}
            s.close()
        check("direct IPv4: the credentialed request on the SAME verified connection is served as the app principal",
              st == 200 and j.get("role") == "admin", (st, j))
        nb = secrets.token_bytes(32)
        st1, j1, l1, r1 = raw_hello(v4, nb)
        st2, j2, l2, r2 = raw_hello(v4, nb)
        check("same nonce, two connections: client ports differ and so do the proofs",
              st1 == st2 == 200 and l1[1] != l2[1] and j1["proof"] != j2["proof"], (l1, l2))
        check("each of those proofs equals the oracle over that connection's endpoints",
              j1["proof"] == expected_proof(secret, nb, "http", r1, l1) and j2["proof"] == expected_proof(secret, nb, "http", r2, l2))
        check("a proof computed for a different client port is not accepted for this connection",
              j1["proof"] != expected_proof(secret, nb, "http", r1, (l1[0], l1[1] + 1)))
        stw, jw, lw, rw = raw_hello(v4, nb, "ws")
        check("p=ws proof is bound to the endpoints too", jw.get("proof") == expected_proof(secret, nb, "ws", rw, lw))
        # proxy header straight to the backend: 400, no proof, even from the real client endpoint
        s = socket.create_connection(v4, timeout=5)
        s.sendall(("GET /api/app/hello?n=%s&p=http HTTP/1.1\r\nHost: x\r\nX-Forwarded-For: 10.9.9.9\r\n\r\n" % b64u(nb)).encode())
        st, h, body = read_response(s)
        s.close()
        check("a proxy header on the hello: 400 and no proof (proxy_headers=False alone would only ignore it)",
              st == 400 and b"proof" not in body, (st, body[:80]))
        # X-Forwarded-For must not have rewritten scope['client']: a plain hello right after is unchanged in behaviour
        st3, j3, l3, r3 = raw_hello(v4, nb)
        check("a hello after the proxy-header request is still bound to the real endpoints",
              j3["proof"] == expected_proof(secret, nb, "http", r3, l3))

        # ---------------- IPv6
        if has6:
            s, info = must_verify(("::1", ports["v6"]), secret)
            check("direct IPv6 [::1]: expected proof equals the backend's", s is not None and info["proof"] == info["want"])
            s and s.close()
        else:
            print("SKIP IPv6 loopback checks (host has no usable ::1)")
        # ---------------- dual-stack: an IPv4 client of a [::]-socket is seen by the backend as ::ffff:127.0.0.1
        if hasd:
            s, info = must_verify(("127.0.0.1", ports["dual"]), secret)
            check("IPv4 client on a dual-stack socket: backend's IPv4-mapped endpoints normalise to the client's IPv4 view",
                  s is not None and info["proof"] == info["want"])
            s and s.close()
            if has6:
                s, info = must_verify(("::1", ports["dual"]), secret)
                check("IPv6 client on a dual-stack socket verifies", s is not None and info["proof"] == info["want"])
                s and s.close()
        else:
            print("SKIP dual-stack checks (host cannot bind a dual-stack socket)")

        # ---------------- relay: client refuses, capture holds zero credential bytes (AC-026, AC-029)
        for label, inject, purpose in (("relay", None, "http"), ("relay adding X-Forwarded-For", b"X-Forwarded-For: 127.0.0.1", "http"),
                                       ("relay, ws hello", None, "ws")):
            rel = Relay(v4, inject=inject)
            refused = False
            try:
                s, info = verified_connect(("127.0.0.1", rel.port), secret, purpose)
                s.close()
            except Refused:
                refused = True
            time.sleep(0.2)
            cap = rel.total()
            check("%s: the reference client refuses (no verified connection)" % label, refused)
            check("%s: the relay forwarded the hello to the real backend (it really saw only the hello)" % label,
                  cap.startswith(b"GET /api/app/hello?n=") and cap.count(b"GET ") == 1, cap[:60])
            check("%s: capture holds zero bytes of X-Sentinel-App, Cookie, the secret, the cookie value, an upgrade or a body" % label,
                  b"x-sentinel-app" not in cap.lower() and b"cookie" not in cap.lower() and secret.encode() not in cap
                  and cookie.encode() not in cap and b"upgrade" not in cap.lower() and b"sec-websocket" not in cap.lower()
                  and cap.endswith(b"\r\n\r\n"), cap[:200])
            check("%s: exactly one connection reached the relay (no retry with credentials on that listener)" % label,
                  len(rel.captured) == 1, len(rel.captured))
            rel.close()
        # the proof the backend gave the relay is bound to the relay's upstream endpoints, not to the client's
        rel = Relay(v4)
        nb = secrets.token_bytes(32)
        st, j, loc, rem = raw_hello(("127.0.0.1", rel.port), nb)
        time.sleep(0.2)
        up_local, up_remote = rel.upstream[0]
        check("through a relay the backend's proof equals the oracle over the RELAY's upstream endpoints",
              st == 200 and j["proof"] == expected_proof(secret, nb, "http", up_remote, up_local), (st, j))
        check("... and is not the proof for the client's own endpoints", j["proof"] != expected_proof(secret, nb, "http", rem, loc))
        rel.close()
        # transparent direct connection still passes after all of the above (the relay case differs only by the relay)
        s, info = must_verify(v4, secret)
        check("direct connection still verifies after the relay cases", s is not None and info["proof"] == info["want"])
        s and s.close()
    finally:
        p.terminate()
        try:
            out, err = p.communicate(timeout=10)
        except subprocess.TimeoutExpired:
            p.kill()
            out, err = p.communicate()
        check("the secret is in no backend log output", secret not in (out or "") + (err or ""))
    print("\n%d/%d passed" % (sum(PASS), len(PASS)))
    sys.exit(0 if all(PASS) else 1)


if __name__ == "__main__":
    if "--child" in sys.argv:
        child()
    else:
        main()
