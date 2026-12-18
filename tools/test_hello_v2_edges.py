"""Edge cases for the v2 hello and serve.py (U-98, added after the mutation run; SPEC SEC-a2, AC-025, AC-027, AC-102).

Ports are 1..65535 everywhere (hello_proof, serve.py); port 0, 65536, negatives and booleans are ValueError. Hosts must be
strings. The one case expected to FAIL until the implementer changes appsecret's port normaliser is marked KNOWN-OPEN in
its name: port 0 must raise ValueError. Everything else is pinned behaviour.

   .venv/bin/python3 tools/test_hello_v2_edges.py
"""
import base64
import json
import os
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
import test_serve as S          # noqa: E402  (scratch bundle, env, free port, probes)
import test_hello_binding as B  # noqa: E402  (b64u, read_response)

PASS = []
SECRET = "AQgPFh0kKzI5QEdOVVxjanF4f4aNlJuiqbC3vsXM09o"


def check(name, ok, extra=""):
    PASS.append(bool(ok))
    print(("PASS " if ok else "FAIL ") + name + ((f"  [{extra}]" if extra else "") if not ok else ""), flush=True)


# ---------------------------------------------------------------------------------------------- appsecret.hello_proof
CHILD = r'''
import json, sys
sys.path.insert(0, "app")
import appsecret
nb = bytes(range(32))
def call(server, client, purpose="http"):
    try:
        r = appsecret.hello_proof(nb, purpose, server, client)
        return "OK:%d" % len(r)
    except ValueError:
        return "ValueError"
    except BaseException as e:
        return type(e).__name__
L = "127.0.0.1"
cases = {
 "control": call((L, 8007), (L, 50000)),
 "port1": call((L, 1), (L, 1)), "port65535": call((L, 65535), (L, 65535)),
 "server True": call((L, True), (L, 5)), "client True": call((L, 5), (L, True)),
 "server False": call((L, False), (L, 5)),
 "server 65536": call((L, 65536), (L, 5)), "client 65536": call((L, 5), (L, 65536)),
 "server 0": call((L, 0), (L, 5)), "client 0": call((L, 5), (L, 0)),
 "server -1": call((L, -1), (L, 5)), "client -1": call((L, 5), (L, -1)),
 "server host int": call((5, 8007), (L, 5)), "client host int": call((L, 8007), (5, 5)),
 "server host None": call((None, 8007), (L, 5)), "client host None": call((L, 8007), (None, 5)),
 "server host bytes": call((b"127.0.0.1", 8007), (L, 5)),
}
print("EDGE " + json.dumps(cases))
'''


def appsecret_cases():
    data = tempfile.mkdtemp(prefix="se-edges-")
    env = {k: v for k, v in os.environ.items() if k not in ("SENTINEL_APP_SECRET", "SENTINEL_APP_MODE")}
    env.update({"SENTINEL_DATA": data, "SENTINEL_APP_SECRET": SECRET, "SENTINEL_APP_MODE": "1"})
    p = subprocess.run([sys.executable, "-c", CHILD], cwd=str(ROOT), env=env, capture_output=True, text=True, timeout=60)
    line = [l for l in p.stdout.splitlines() if l.startswith("EDGE ")]
    check("appsecret child ran", bool(line), (p.stdout + p.stderr)[-400:].replace(SECRET, "<S>"))
    return json.loads(line[0][5:]) if line else {}


# ---------------------------------------------------------------------------------------------- stub
def stub_hello(port, query, headers=()):
    s = socket.create_connection(("127.0.0.1", port), timeout=5)
    try:
        hs = "".join("%s: %s\r\n" % h for h in headers)
        s.sendall(("GET /api/app/hello?%s HTTP/1.1\r\nHost: x\r\n%s\r\n" % (query, hs)).encode())
        st, h, body = B.read_response(s)
        return st, body
    finally:
        s.close()


def stub_cases():
    import mac_stub_backend as M
    check("stub norm_host: IPv4-mapped ::ffff:1.2.3.4 -> 1.2.3.4", M.norm_host("::ffff:1.2.3.4") == "1.2.3.4", M.norm_host("::ffff:1.2.3.4"))
    check("stub norm_host: fe80::1%en0 -> fe80::1 (zone stripped)", M.norm_host("fe80::1%en0") == "fe80::1")
    check("stub norm_host: uppercase hex lowercased and compressed", M.norm_host("FE80:0:0:0:0:0:0:ABCD") == "fe80::abcd")
    port = S.free_port()
    p = subprocess.Popen([sys.executable, str(HERE / "mac_stub_backend.py"), "--port", str(port), "--scenario", "admin", "--secret", SECRET],
                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, cwd=str(ROOT))
    try:
        for _ in range(60):
            if S.answers_http("127.0.0.1", port):
                break
            time.sleep(0.1)
        nonce = B.b64u(bytes(range(32)))
        st, body = stub_hello(port, "n=%s&p=http" % nonce)
        check("stub control: a valid hello is 200 with a proof", st == 200 and b"proof" in body, (st, body[:60]))
        for h in ("X-Forwarded-Host", "X-Forwarded-Proto", "X-Forwarded-Server", "Via", "X-Original-Forwarded-For", "Forwarded-For",
                  "X-Cluster-Client-IP", "Fastly-Client-IP", "x-forwarded-anything"):
            st, body = stub_hello(port, "n=%s&p=http" % nonce, [(h, "x")])
            check("stub: %s -> 400 and no proof" % h, st == 400 and b"proof" not in body, (st, body[:60]))
        st, body = stub_hello(port, "n=%s=&p=http" % nonce)
        check("stub: n of 43 characters plus '=' -> 400", st == 400 and b"proof" not in body, st)
        st, body = stub_hello(port, "n=%s&p=x" % nonce)
        check("stub: p=x -> 400", st == 400 and b"proof" not in body, st)
    finally:
        p.terminate()
        p.wait(10)


# ---------------------------------------------------------------------------------------------- serve.py
def serve_cases():
    root = Path(tempfile.mkdtemp(prefix="u98-edges-", dir="/private/tmp/claude-501" if os.path.isdir("/private/tmp/claude-501") else None)).resolve()
    data = root / "data"
    data.mkdir()
    res = S.build_bundle(root / "bundle")

    def run(args, timeout=20):
        """A refusal exits within a second or two; a start that should have been refused keeps serving, so it is killed at the
        timeout and reported as returncode -9 (a failed check, never a crash of this script)."""
        try:
            return subprocess.run([S.PY, "-I", "-B", str(res / "launch.py"), "script", "serve.py", *args], env=S.env_for(data, secret=SECRET),
                                  cwd=str(data), capture_output=True, text=True, timeout=timeout)
        except subprocess.TimeoutExpired as e:
            return subprocess.CompletedProcess(args, -9, "", "serve: it kept running instead of refusing")

    def one_line(p, msg):
        lines = [l for l in p.stderr.splitlines() if l.strip()]
        return p.returncode == 2 and lines == [msg] and "Traceback" not in p.stderr

    P = S.free_port()
    p = run(["--port", "65536", "--bind", "127.0.0.1"])
    check("serve: --port 65536 -> exit 2, one line 'serve: refused: bad port', no traceback", one_line(p, "serve: refused: bad port"), (p.returncode, p.stderr[-200:]))
    p = run(["--port", "\u0668\u0660\u0660\u0660", "--bind", "127.0.0.1"])   # Arabic-Indic digits for 8000
    check("serve: non-ASCII digits as the port are refused (bad port, exit 2, one line)", one_line(p, "serve: refused: bad port"), (p.returncode, p.stderr[-200:]))
    p = run(["--bind", "fe80::1%lo0", "--port", str(P)])
    check("serve: --bind fe80::1%lo0 (zone id) is refused with exit 2, one 'serve: refused:' line, nothing listening",
          p.returncode == 2 and len(p.stderr.strip().splitlines()) == 1 and p.stderr.startswith("serve: refused:") and not S.listening_on("127.0.0.1", P),
          (p.returncode, p.stderr[-200:]))
    p = run(["--bind", "127.0.0.1%lo0", "--port", str(P)])
    check("serve: --bind 127.0.0.1%lo0 (a zone on a bindable address) is refused: exit 2, one 'serve: refused:' line, nothing listening",
          p.returncode == 2 and len(p.stderr.strip().splitlines()) == 1 and p.stderr.startswith("serve: refused:") and not S.listening_on("127.0.0.1", P),
          (p.returncode, p.stderr[-200:]))
    for label, args in (("--por 1 (no abbreviations)", ["--por", "1", "--bind", "127.0.0.1"]),
                        ("--bin 127.0.0.1 (no abbreviations)", ["--port", str(P), "--bin", "127.0.0.1"]),
                        ("no arguments", []), ("--port only", ["--port", str(P)]), ("unknown flag", ["--port", str(P), "--bind", "127.0.0.1", "--x"]),
                        ("positional argument", ["--port", str(P), "--bind", "127.0.0.1", "extra"]), ("--port without value", ["--bind", "127.0.0.1", "--port"])):
        p = run(args)
        check("serve: %s -> exit 2, one line 'serve: refused: bad arguments', no traceback" % label, one_line(p, "serve: refused: bad arguments"),
              (p.returncode, p.stderr[-200:]))

    # occupied port: exit 2 with 'cannot bind', and no listener left behind (the other socket is closed again)
    lan = S.lan_candidate()
    occ = socket.socket()
    occ.bind(("127.0.0.1", 0))
    occ.listen(1)
    PO = occ.getsockname()[1]
    try:
        binds = ["--bind", lan, "--bind", "127.0.0.1"] if lan else ["--bind", "127.0.0.1"]
        p = run(["--port", str(PO), *binds])
        check("serve: port occupied -> exit 2 and a 'serve: refused: ... cannot bind ...' line, no traceback",
              p.returncode == 2 and "cannot bind" in p.stderr and "Traceback" not in p.stderr and len(p.stderr.strip().splitlines()) == 1,
              (p.returncode, p.stderr[-200:]))
        if lan:
            check("serve: port occupied -> the address bound before the failure is not left listening", not S.listening_on(lan, PO))
        else:
            print("note: no second address; the 'no listener left' half is not exercised on this host")
    finally:
        occ.close()

    def start(args):
        return subprocess.Popen([S.PY, "-I", "-B", str(res / "launch.py"), "script", "serve.py", *args], env=S.env_for(data, secret=SECRET),
                                cwd=str(data), stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)

    def up(proc, port):
        for _ in range(200):
            if proc.poll() is not None:
                return False
            if S.answers_http("127.0.0.1", port):
                return True
            time.sleep(0.3)
        return False

    def down(proc):
        proc.send_signal(signal.SIGTERM)
        try:
            proc.wait(15)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()

    # the same address twice: exactly one listener, the server runs
    P2 = S.free_port()
    proc = start(["--port", str(P2), "--bind", "127.0.0.1", "--bind", "127.0.0.1"])
    ok = up(proc, P2)
    check("serve: --bind 127.0.0.1 twice starts and serves (one socket, no EADDRINUSE)", ok, proc.stderr.read()[-300:] if proc.poll() is not None else "")
    if ok and sys.platform == "darwin":
        out = subprocess.run(["/usr/sbin/lsof", "-nP", "-iTCP:%d" % P2, "-sTCP:LISTEN", "-Fn"], capture_output=True, text=True).stdout
        names = [l for l in out.splitlines() if l.startswith("n")]
        check("serve: --bind 127.0.0.1 twice -> exactly one listener on P", names == ["n127.0.0.1:%d" % P2], names)
    down(proc)

    # immediate restart on the same port after the server closed a connection (TIME_WAIT on the server side)
    P3 = S.free_port()
    proc = start(["--port", str(P3), "--bind", "127.0.0.1"])
    ok = up(proc, P3)
    if ok:
        c = socket.create_connection(("127.0.0.1", P3), timeout=5)
        c.sendall(b"GET /api/status HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")     # the server closes first
        c.settimeout(5)
        while c.recv(65536):
            pass
        c.close()
    down(proc)
    proc2 = start(["--port", str(P3), "--bind", "127.0.0.1"])
    ok2 = ok and up(proc2, P3)
    check("serve: an immediate restart on the same port (TIME_WAIT left by a closed connection) binds and serves", ok2,
          proc2.stderr.read()[-300:] if proc2.poll() is not None else "")
    down(proc2)
    shutil_rm(root)


def shutil_rm(p):
    import shutil
    shutil.rmtree(p, ignore_errors=True)


def main():
    if not (ROOT / "mac" / "SentinelEye" / "Resources" / "serve.py").is_file():
        check("serve.py exists", False)
        print(f"{sum(PASS)}/{len(PASS)} passed")
        sys.exit(1)
    r = appsecret_cases()
    ok_vals = lambda k: r.get(k, "").startswith("OK:")
    check("appsecret control: a valid call returns a 43-character proof", r.get("control") == "OK:43", r.get("control"))
    check("appsecret: ports 1 and 65535 are valid", r.get("port1") == "OK:43" and r.get("port65535") == "OK:43", (r.get("port1"), r.get("port65535")))
    for k in ("server True", "client True", "server False", "server 65536", "client 65536", "server -1", "client -1",
              "server host int", "client host int", "server host None", "client host None", "server host bytes"):
        check("appsecret: %s -> ValueError" % k, r.get(k) == "ValueError", r.get(k))
    for k in ("server 0", "client 0"):
        check("KNOWN-OPEN appsecret: %s -> ValueError (ports are 1..65535)" % k, r.get(k) == "ValueError", r.get(k))
    stub_cases()
    serve_cases()
    print(f"{sum(PASS)}/{len(PASS)} passed")
    sys.exit(0 if all(PASS) else 1)


if __name__ == "__main__":
    main()
