"""Request-size limits of the stub backend tools/mac_stub_backend.py (docs/mac/PLAN.md U-02, red-team finding). Pure Python.

   .venv/bin/python3 tools/test_mac_stub_limits.py

Pinned: Content-Length "abc" -> 400; a negative Content-Length -> 400; more than 1 MiB (1048576 bytes) -> 413; after each,
the server keeps serving. Raw sockets, because urllib will not send a bad Content-Length. Ports 189xx, loopback only.
"""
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
    for p in range(18950, 18980):
        with socket.socket() as s:
            try:
                s.bind(("127.0.0.1", p))
                return p
            except OSError:
                continue
    raise SystemExit("no free port in 18950-18979")


def raw(port, head, body=b"", timeout=10):
    s = socket.create_connection(("127.0.0.1", port), timeout=timeout)
    try:
        try:
            s.sendall(head + b"\r\n\r\n" + body)
        except OSError:
            pass  # the server may answer and close before reading everything
        data = b""
        try:
            while b"\r\n" not in data:
                chunk = s.recv(4096)
                if not chunk:
                    break
                data += chunk
        except OSError:
            pass
        line = data.split(b"\r\n", 1)[0].decode("latin1")
        parts = line.split()
        return int(parts[1]) if len(parts) > 1 and parts[1].isdigit() else 0
    finally:
        s.close()


port = free_port()
proc = subprocess.Popen([sys.executable, str(STUB), "--port", str(port), "--scenario", "admin"],
                        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
try:
    for _ in range(100):
        try:
            socket.create_connection(("127.0.0.1", port), timeout=0.2).close()
            break
        except OSError:
            time.sleep(0.1)
    base = b"PUT /api/settings HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\nConnection: close\r\n"

    def still_serving():
        return raw(port, b"GET /api/status HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close") == 200

    check("control: GET /api/status answers 200", still_serving())
    check('Content-Length "abc" -> 400', raw(port, base + b"Content-Length: abc", b"{}") == 400)
    check("server keeps serving after a non-numeric Content-Length", still_serving())
    check("negative Content-Length -> 400", raw(port, base + b"Content-Length: -5", b"{}") == 400)
    check("server keeps serving after a negative Content-Length", still_serving())
    big = 1048576 + 1
    check("Content-Length above 1 MiB -> 413", raw(port, base + f"Content-Length: {big}".encode(), b"x" * big) == 413)
    check("server keeps serving after an oversized request", still_serving())
    check("Content-Length of 1 MiB + 1 declared without a body -> 413 (no wait for the body)",
          raw(port, base + f"Content-Length: {big}".encode(), b"", timeout=5) == 413)
    check("server keeps serving at the end", still_serving())
finally:
    proc.kill()
    proc.wait()
print(f"{sum(PASS)}/{len(PASS)} passed")
sys.exit(0 if PASS and all(PASS) else 1)
