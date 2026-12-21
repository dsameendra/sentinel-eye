"""serve.py must not log hello nonces, proofs or the secret (U-98 red-team; SPEC SEC-a2 Hygiene: "the nonce, proof and
secret are never logged"). uvicorn's access log writes the request line, which for the hello contains `n=<nonce>`.

Launches serve.py through launch.py in a scratch bundle (scratch SENTINEL_DATA, stand-in go2rtc, high port, secret set),
captures stdout and stderr, makes one hello (http), one hello (ws), a verified credentialed request and one other request,
stops it, and asserts the captured output holds no nonce, no proof, no secret, no cookie value and no `n=<value>` query.

   .venv/bin/python3 tools/test_serve_logging.py
"""
import os
import re
import secrets
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
sys.path.insert(0, str(HERE))
import test_serve as S          # noqa: E402
import test_hello_binding as B  # noqa: E402

PASS = []


def check(name, ok, extra=""):
    PASS.append(bool(ok))
    print(("PASS " if ok else "FAIL ") + name + ((f"  [{extra}]" if extra else "") if not ok else ""), flush=True)


def main():
    if not (ROOT / "mac/SentinelEye/Resources/serve.py").is_file():
        check("serve.py exists", False)
        sys.exit(1)
    root = Path(tempfile.mkdtemp(prefix="u98-log-", dir="/private/tmp/claude-501" if os.path.isdir("/private/tmp/claude-501") else None)).resolve()
    data = root / "data"
    data.mkdir()
    res = S.build_bundle(root / "bundle")
    secret = B.b64u(secrets.token_bytes(32))
    cookie = B.b64u(secrets.token_bytes(24))
    P = S.free_port()
    proc = subprocess.Popen([S.PY, "-I", "-B", str(res / "launch.py"), "script", "serve.py", "--port", str(P), "--bind", "127.0.0.1"],
                            env=S.env_for(data, secret=secret), cwd=str(data), stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    up = False
    for _ in range(200):
        if proc.poll() is not None:
            break
        if S.answers_http("127.0.0.1", P):
            up = True
            break
        time.sleep(0.3)
    check("serve.py started and answers", up)
    nonces, proofs = [], []
    if up:
        for purpose in ("http", "ws"):
            nb = secrets.token_bytes(32)
            s = socket.create_connection(("127.0.0.1", P), timeout=5)
            s.sendall(("GET /api/app/hello?n=%s&p=%s HTTP/1.1\r\nHost: x\r\n\r\n" % (B.b64u(nb), purpose)).encode())
            st, h, body = B.read_response(s)
            s.close()
            j = __import__("json").loads(body)
            check("hello %s answered 200 with a proof" % purpose, st == 200 and len(j.get("proof", "")) == 43, st)
            nonces.append(B.b64u(nb))
            proofs.append(j.get("proof", "?"))
        # a verified connection with credentials, then another ordinary request
        try:
            sk, info = B.verified_connect(("127.0.0.1", P), secret)
            nonces.append(B.b64u(info["nonce"]))
            proofs.append(info["proof"])
            B.credentialed_get(sk, "/api/auth/me", secret, cookie)
            sk.close()
        except B.Refused as e:
            print("note: verified connection refused: %s" % e)
        s = socket.create_connection(("127.0.0.1", P), timeout=5)
        s.sendall(b"GET /api/status HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
        B.read_response(s)
        s.close()
        time.sleep(1)
    proc.send_signal(signal.SIGTERM)
    try:
        out, _ = proc.communicate(timeout=20)
    except subprocess.TimeoutExpired:
        proc.kill()
        out, _ = proc.communicate()
    shown = out.replace(secret, "<SECRET>")
    check("the output holds the ordinary request (the log is on, so the check below means something)", "/api/status" in out or "api/status" in out,
          shown[-300:])
    for i, n in enumerate(nonces):
        check("output holds no nonce (request %d)" % i, n not in out)
    for i, pr in enumerate(proofs):
        check("output holds no proof (request %d)" % i, pr not in out)
    check("output holds no secret", secret not in out)
    check("output holds no cookie value", cookie not in out)
    check("output holds no hello query value (n=...)", re.search(r"[?&]n=[^&\s\"']+", out) is None,
          [l for l in out.splitlines() if "n=" in l][:2])
    shutil.rmtree(root, ignore_errors=True)
    print(f"{sum(PASS)}/{len(PASS)} passed")
    sys.exit(0 if all(PASS) else 1)


if __name__ == "__main__":
    main()
