#!/usr/bin/env python3
"""macOS integration harness for U-92 (AC-020, AC-026, AC-028, AC-029):
starts the real `tools/mac_playback_fixture.py` backend with a secret, plus a
recording squatter and a byte-forwarding relay (`--relay`).

Verifies that a v2 channel-binding client sends zero bytes of `Cookie`,
`X-Sentinel-App`, secret, or cookie value to a squatter, a relay, an
X-Forwarded-For relay, or a squatter bound during a restart swap.

Usage:
    .venv/bin/python3 tools/mac_it_squatter.py
    .venv/bin/python3 tools/mac_it_squatter.py --relay
"""
import argparse
import base64
import hashlib
import hmac
import ipaddress
import json
import os
import secrets
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
from urllib.parse import parse_qs, urlsplit

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
FIXTURE = os.path.join(ROOT, "tools", "mac_playback_fixture.py")
LABEL_V2 = b"sentinel-eye/app-hello/v2"
TEST_COOKIE = "se_session=it-squatter-secret-cookie-42"

if sys.platform != "darwin":
    print("SKIP: macOS only")
    sys.exit(0)

_passed = 0
_failed = 0


def check(name, ok, detail=""):
    global _passed, _failed
    if ok:
        _passed += 1
        print(f"PASS: {name}")
    else:
        _failed += 1
        print(f"FAIL: {name}" + (f" ({detail})" if detail else ""))


def free_port():
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def b64url_unpadded(raw):
    return base64.urlsafe_b64encode(raw).rstrip(b"=").decode("ascii")


def b64url_decode_unpadded(s):
    return base64.urlsafe_b64decode(s + "=" * ((4 - len(s) % 4) % 4))


def norm_host(host):
    addr = ipaddress.ip_address(host.split("%", 1)[0])
    if isinstance(addr, ipaddress.IPv6Address) and addr.ipv4_mapped is not None:
        addr = addr.ipv4_mapped
    return str(addr)


def v2_proof(secret, nonce_b64, purpose, server_host, server_port, client_host, client_port):
    nonce_bytes = b64url_decode_unpadded(nonce_b64)
    msg = b"\x00".join([
        LABEL_V2,
        nonce_bytes,
        purpose.encode("ascii"),
        norm_host(server_host).encode("ascii"),
        str(int(server_port)).encode("ascii"),
        norm_host(client_host).encode("ascii"),
        str(int(client_port)).encode("ascii"),
    ])
    mac = hmac.new(secret.encode("ascii"), msg, hashlib.sha256).digest()
    return b64url_unpadded(mac)[:43]


def contains_credential(raw_bytes, secret, cookie):
    lower = raw_bytes.lower()
    if b"x-sentinel-app:" in lower:
        return True
    if b"cookie:" in lower:
        return True
    if b"authorization:" in lower:
        return True
    if secret.encode("ascii") in raw_bytes:
        return True
    if cookie.encode("ascii") in raw_bytes:
        return True
    return False


def read_http_response(sock, timeout=1.0):
    sock.settimeout(timeout)
    buf = b""
    while b"\r\n\r\n" not in buf:
        chunk = sock.recv(4096)
        if not chunk:
            break
        buf += chunk
    if b"\r\n\r\n" not in buf:
        return 0, {}, buf
    head, rest = buf.split(b"\r\n\r\n", 1)
    lines = head.decode("latin-1").split("\r\n")
    status = int(lines[0].split(" ", 2)[1])
    headers = {}
    for line in lines[1:]:
        if ":" in line:
            k, v = line.split(":", 1)
            headers[k.strip().lower()] = v.strip()
    cl = int(headers.get("content-length", "0"))
    while len(rest) < cl:
        chunk = sock.recv(4096)
        if not chunk:
            break
        rest += chunk
    return status, headers, rest[:cl]


def verified_probe(port, secret, cookie, purpose="http", path="/api/auth/me"):
    """Reference v2 mutual-auth client probe matching VerifiedConnection rules."""
    with socket.create_connection(("127.0.0.1", port), timeout=1.0) as sock:
        sock.settimeout(1.0)
        client_host, client_port = sock.getsockname()[:2]
        server_host, server_port = sock.getpeername()[:2]
        nonce = b64url_unpadded(secrets.token_bytes(32))
        hello = (
            f"GET /api/app/hello?n={nonce}&p={purpose} HTTP/1.1\r\n"
            f"Host: 127.0.0.1:{port}\r\n"
            f"Connection: keep-alive\r\n\r\n"
        ).encode("ascii")
        sock.sendall(hello)
        status, _, body = read_http_response(sock, timeout=1.0)
        if status != 200:
            return False, None, f"hello status {status}"
        try:
            payload = json.loads(body.decode("utf-8"))
        except Exception as exc:
            return False, None, f"bad hello json: {exc}"
        if payload.get("purpose") != purpose:
            return False, None, "purpose mismatch"
        proof = payload.get("proof", "")
        expected = v2_proof(secret, nonce, purpose, server_host, server_port, client_host, client_port)
        if not hmac.compare_digest(str(proof), expected):
            return False, None, f"This isn't the Sentinel Eye video engine on port {port}"

        req = (
            f"GET {path} HTTP/1.1\r\n"
            f"Host: 127.0.0.1:{port}\r\n"
            f"X-Sentinel-App: {secret}\r\n"
            f"Cookie: {cookie}\r\n"
            f"Connection: close\r\n\r\n"
        ).encode("ascii")
        sock.sendall(req)
        api_status, _, api_body = read_http_response(sock, timeout=2.0)
        return True, (api_status, api_body), "ok"


class RecordingSquatter:
    def __init__(self, port):
        self.port = port
        self.captured = bytearray()
        self.lock = threading.Lock()
        self.stop_event = threading.Event()
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.sock.bind(("127.0.0.1", port))
        self.sock.listen(8)
        self.sock.settimeout(0.2)
        self.thread = threading.Thread(target=self._serve, daemon=True)
        self.thread.start()

    def _serve(self):
        while not self.stop_event.is_set():
            try:
                conn, _ = self.sock.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            threading.Thread(target=self._handle, args=(conn,), daemon=True).start()

    def _handle(self, conn):
        with conn:
            conn.settimeout(0.5)
            try:
                data = conn.recv(65536)
                if not data:
                    return
                with self.lock:
                    self.captured.extend(data)
                first = data.split(b"\r\n", 1)[0].decode("latin-1")
                if "/api/app/hello" in first:
                    qs = parse_qs(urlsplit(first.split(" ", 2)[1]).query)
                    p = qs.get("p", ["http"])[0]
                    body = json.dumps({"proof": "A" * 43, "purpose": p}).encode("utf-8")
                else:
                    body = b'{"auth_enabled":false,"via":"none","role":"admin"}'
                resp = (
                    b"HTTP/1.1 200 OK\r\n"
                    b"Content-Type: application/json\r\n"
                    + f"Content-Length: {len(body)}\r\n".encode("ascii")
                    + b"Connection: close\r\n\r\n"
                    + body
                )
                conn.sendall(resp)
            except OSError:
                pass

    def close(self):
        self.stop_event.set()
        try:
            self.sock.close()
        except OSError:
            pass
        self.thread.join(timeout=1.0)


class RecordingRelay:
    def __init__(self, listen_port, target_port, inject_xff=False):
        self.listen_port = listen_port
        self.target_port = target_port
        self.inject_xff = inject_xff
        self.captured = bytearray()
        self.lock = threading.Lock()
        self.stop_event = threading.Event()
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.sock.bind(("127.0.0.1", listen_port))
        self.sock.listen(8)
        self.sock.settimeout(0.2)
        self.thread = threading.Thread(target=self._serve, daemon=True)
        self.thread.start()

    def _serve(self):
        while not self.stop_event.is_set():
            try:
                client, _ = self.sock.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            threading.Thread(target=self._handle, args=(client,), daemon=True).start()

    def _handle(self, client):
        with client:
            try:
                upstream = socket.create_connection(("127.0.0.1", self.target_port), timeout=2.0)
            except OSError:
                return
            with upstream:
                def pump_c2u():
                    first_chunk = True
                    while True:
                        try:
                            data = client.recv(65536)
                        except OSError:
                            break
                        if not data:
                            break
                        with self.lock:
                            self.captured.extend(data)
                        if self.inject_xff and first_chunk and b"\r\n\r\n" in data:
                            head, rest = data.split(b"\r\n\r\n", 1)
                            data = head + b"\r\nX-Forwarded-For: 10.9.9.9\r\n\r\n" + rest
                            first_chunk = False
                        try:
                            upstream.sendall(data)
                        except OSError:
                            break
                    try:
                        upstream.shutdown(socket.SHUT_WR)
                    except OSError:
                        pass

                def pump_u2c():
                    while True:
                        try:
                            data = upstream.recv(65536)
                        except OSError:
                            break
                        if not data:
                            break
                        try:
                            client.sendall(data)
                        except OSError:
                            break
                    try:
                        client.shutdown(socket.SHUT_WR)
                    except OSError:
                        pass

                t1 = threading.Thread(target=pump_c2u, daemon=True)
                t2 = threading.Thread(target=pump_u2c, daemon=True)
                t1.start()
                t2.start()
                t1.join(timeout=2.0)
                t2.join(timeout=2.0)

    def close(self):
        self.stop_event.set()
        try:
            self.sock.close()
        except OSError:
            pass
        self.thread.join(timeout=1.0)


def start_fixture(port, secret, data_dir):
    proc = subprocess.Popen(
        [
            sys.executable,
            FIXTURE,
            "--mode", "no-accounts",
            "--port", str(port),
            f"--secret={secret}",
            "--data-dir", data_dir,
        ],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    assert proc.stdout is not None
    deadline = time.monotonic() + 15.0
    while time.monotonic() < deadline:
        line = proc.stdout.readline()
        if not line:
            err = proc.stderr.read() if proc.stderr else ""
            raise RuntimeError(f"fixture exited early: {err}")
        if line.startswith("READY "):
            return proc
    proc.terminate()
    raise RuntimeError("fixture did not emit READY")


def stop_proc(proc):
    if proc and proc.poll() is None:
        proc.terminate()
        try:
            proc.wait(timeout=5.0)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait(timeout=2.0)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--relay", action="store_true", help="run relay-only checks in addition to squatter")
    args = parser.parse_args()

    secret = b64url_unpadded(secrets.token_bytes(32))
    scratch = tempfile.mkdtemp(prefix="sentinel-u92-squatter-")
    fixture_proc = None
    try:
        backend_port = free_port()
        fixture_proc = start_fixture(backend_port, secret, scratch)

        # 1. Direct connection to real backend succeeds.
        ok, res, msg = verified_probe(backend_port, secret, TEST_COOKIE)
        check("direct verified connection succeeds", ok and res is not None and res[0] == 200, f"{ok} {res} {msg}")

        # 2. Recording squatter refuses and sees zero credential bytes.
        squat_port = free_port()
        squatter = RecordingSquatter(squat_port)
        try:
            ok, _, _ = verified_probe(squat_port, secret, TEST_COOKIE)
            check("squatter handshake fails closed", not ok)
            check(
                "squatter captures zero credential bytes",
                not contains_credential(bytes(squatter.captured), secret, TEST_COOKIE),
            )
        finally:
            squatter.close()

        # 3. Byte-forwarding relay refuses (channel binding mismatch) and sees zero credential bytes.
        relay_port = free_port()
        relay = RecordingRelay(relay_port, backend_port, inject_xff=False)
        try:
            ok, _, _ = verified_probe(relay_port, secret, TEST_COOKIE)
            check("relay handshake fails closed", not ok)
            check(
                "relay captures zero credential bytes",
                not contains_credential(bytes(relay.captured), secret, TEST_COOKIE),
            )
        finally:
            relay.close()

        # 4. Relay injecting X-Forwarded-For fails closed with zero credential bytes.
        xff_port = free_port()
        xff_relay = RecordingRelay(xff_port, backend_port, inject_xff=True)
        try:
            ok, _, _ = verified_probe(xff_port, secret, TEST_COOKIE)
            check("X-Forwarded-For relay fails closed", not ok)
            check(
                "X-Forwarded-For relay captures zero credential bytes",
                not contains_credential(bytes(xff_relay.captured), secret, TEST_COOKIE),
            )
        finally:
            xff_relay.close()

        # 5. Swap during restart gap (backend killed, squatter binds same port).
        if not args.relay:
            stop_proc(fixture_proc)
            fixture_proc = None
            swap_squatter = RecordingSquatter(backend_port)
            try:
                ok, _, _ = verified_probe(backend_port, secret, TEST_COOKIE)
                check("restart-gap squatter fails closed", not ok)
                check(
                    "restart-gap squatter captures zero credential bytes",
                    not contains_credential(bytes(swap_squatter.captured), secret, TEST_COOKIE),
                )
            finally:
                swap_squatter.close()
    finally:
        stop_proc(fixture_proc)
        shutil.rmtree(scratch, ignore_errors=True)

    total = _passed + _failed
    print(f"{_passed}/{total} passed")
    sys.exit(0 if _failed == 0 else 1)


if __name__ == "__main__":
    main()
