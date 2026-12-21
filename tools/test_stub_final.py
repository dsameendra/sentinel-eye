"""Stub backend behaviour pinned after the final mutation run (docs/mac/PLAN.md U-02). Pure Python, loopback, ports 197xx.

   .venv/bin/python3 tools/test_stub_final.py

Hello nonce with a bad character; the exact 404 body; Content-Length of exactly 1 MiB accepted and 1 MiB + 1 refused with 413;
a non-ASCII digit in Content-Length -> 400.
"""
import json
import os
import socket
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
STUB = ROOT / "tools" / "mac_stub_backend.py"
PASS = []


def check(name, ok):
    print(("PASS " if ok else "FAIL ") + name)
    PASS.append(bool(ok))


def free_port():
    for p in range(19700, 19750):
        with socket.socket() as s:
            try:
                s.bind(("127.0.0.1", p))
                return p
            except OSError:
                continue
    raise SystemExit("no free port in 19700-19749")


def raw(port, head, body=b"", timeout=15):
    """(status, body bytes) of one raw request."""
    s = socket.create_connection(("127.0.0.1", port), timeout=timeout)
    try:
        try:
            s.sendall(head + b"\r\n\r\n" + body)
        except OSError:
            pass
        data = b""
        try:
            while True:
                chunk = s.recv(65536)
                if not chunk:
                    break
                data += chunk
        except OSError:
            pass
        head_b, _, rest = data.partition(b"\r\n\r\n")
        parts = head_b.split(b"\r\n", 1)[0].decode("latin1").split()
        return (int(parts[1]) if len(parts) > 1 and parts[1].isdigit() else 0), rest
    finally:
        s.close()


port = free_port()
secret = "S" * 43
proc = subprocess.Popen([sys.executable, str(STUB), "--port", str(port), "--scenario", "admin", "--secret", secret],
                        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
try:
    for _ in range(100):
        try:
            socket.create_connection(("127.0.0.1", port), timeout=0.2).close()
            break
        except OSError:
            time.sleep(0.1)
    GET = b"GET %s HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close"
    code, _ = raw(port, GET % f"/api/app/hello?n={'A' * 42}!&p=http".encode())
    check("hello with a 43-character nonce containing '!' -> 400", code == 400)
    code, _ = raw(port, GET % f"/api/app/hello?n={'A' * 43}&p=http".encode())
    check("control: a 43-character base64url nonce -> 200", code == 200)

    code, body = raw(port, GET % b"/no/such/route")
    check("an unknown path answers 404", code == 404)
    check('the 404 body is exactly {"detail": "Not Found"}', code == 404 and json.loads(body) == {"detail": "Not Found"})

    put = b"PUT /api/settings HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\nConnection: close\r\n"
    n = 1024 * 1024
    code, _ = raw(port, put + f"Content-Length: {n}".encode(), b"x" * n)
    check("Content-Length of exactly 1 MiB is accepted (not 413)", code != 413 and 200 <= code < 500 and code != 0)
    check("...and is answered by the route (2xx)", 200 <= code < 300)
    code, _ = raw(port, put + f"Content-Length: {n + 1}".encode(), b"x" * (n + 1))
    check("Content-Length of 1 MiB + 1 -> 413", code == 413)
    code, _ = raw(port, put + b"Content-Length: \xb2", b"{}")
    check("a non-ASCII digit ('\\u00b2') in Content-Length -> 400", code == 400)
    check("server keeps serving", raw(port, GET % b"/__stub/requests")[0] == 200)
finally:
    proc.kill()
    proc.wait()
print(f"{sum(PASS)}/{len(PASS)} passed")
sys.exit(0 if PASS and all(PASS) else 1)
