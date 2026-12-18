"""serve.py, the Mac bundle's backend launcher (U-98; docs/mac/SPEC.md SEC-a2 "LAN bind", "Proxy headers", AC-027, AC-102,
D-18 rev 2, E1/E3/E4). Written from the spec only; pure Python and portable (no lsof, no kqueue).

Interface assumed by these tests (the spec fixes the mechanism but not the argv; the implementer must match or ask for a
logged change here):
    python -I -B Resources/launch.py script serve.py --port <P> --bind <ADDR> [--bind <ADDR> ...]
  * `--bind` is repeated once per socket; the supervisor passes 127.0.0.1 and, when LAN is on, the LAN interface address.
  * serve.py pre-binds one TCP socket per address on <P> and runs
        uvicorn.Server(uvicorn.Config(app, proxy_headers=False, ...)).serve(sockets=[...])
    (uvicorn.run, host=/port=/uds=/fd= arguments and the CLI are not usable, E4).
  * a wildcard (0.0.0.0, ::, empty, '*'), a hostname, a malformed address, a missing --port or --bind, or a bad port makes
    serve.py exit non-zero WITHOUT binding anything or starting a server, even when other --bind values are fine.
  * SENTINEL_HOST / SENTINEL_PORT in the environment are never read.
  * no socket sets SO_REUSEPORT; a second binder with SO_REUSEPORT on any of the sockets is refused (E1).

Part A drives serve.py through launch.py with uvicorn.Config / uvicorn.Server replaced by recorders (a driver script in the
scratch bundle), so the Config kwargs and the socket list are seen exactly. Part B launches the real thing on a high port
with a scratch SENTINEL_DATA and probes it from outside (no wildcard listener, reuse refused, hello verified, SIGTERM).

   .venv/bin/python3 tools/test_serve.py
"""
import json
import os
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
RES_SRC = ROOT / "mac" / "SentinelEye" / "Resources"
PY = sys.executable
PASS = []


def check(name, ok, extra=""):
    PASS.append(bool(ok))
    print(("PASS " if ok else "FAIL ") + name + ((f"  [{extra}]" if extra else "") if not ok else ""), flush=True)


WILDCARDS = ["0.0.0.0", "::", "", "*", "[::]", "::0", "0", "0.0.0.0/0"]
BAD_HOSTS = ["localhost", "256.1.1.1", "127.000.000.001", "example.com", "[::1]"]


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def lan_candidate():
    """A second, locally bindable address that is not 127.0.0.1: the primary interface address (UDP connect sends nothing),
    else 127.0.0.2 where the OS routes all of 127/8 to loopback (Linux)."""
    cands = []
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as u:
            u.connect(("192.0.2.1", 9))
            cands.append(u.getsockname()[0])
    except OSError:
        pass
    cands.append("127.0.0.2")
    for a in cands:
        if a.startswith("0."):
            continue
        try:
            with socket.socket() as s:
                s.bind((a, 0))
            return a
        except OSError:
            continue
    return None


def v6_available():
    try:
        with socket.socket(socket.AF_INET6) as s:
            s.bind(("::1", 0))
        return True
    except OSError:
        return False


def build_bundle(root):
    """Scratch bundle layout: Resources/{launch.py, serve.py, app/, web/ (a stub index)}. Nothing is written to the repository."""
    res = Path(root) / "Resources"
    res.mkdir(parents=True)
    shutil.copy(RES_SRC / "launch.py", res / "launch.py")
    if (RES_SRC / "serve.py").is_file():
        shutil.copy(RES_SRC / "serve.py", res / "serve.py")
    shutil.copytree(ROOT / "app", res / "app", ignore=shutil.ignore_patterns("__pycache__", "*.pyc"))
    (res / "bin").mkdir()      # app/go2rtc.py looks for <ROOT>/bin/go2rtc until SENTINEL_GO2RTC lands (U-05); a stand-in that sleeps
    (res / "bin" / "go2rtc").write_text("#!/bin/sh\nexec sleep 3600\n")
    (res / "bin" / "go2rtc").chmod(0o755)
    (res / "web").mkdir()      # server.py mounts <app dir>/../web; the bundle ships it as Resources/web
    (res / "web" / "index.html").write_text("<!doctype html><title>scratch</title>")
    return res


DRIVER = r'''
import json, os, runpy, sys
import uvicorn
import uvicorn.config, uvicorn.server
rec = {"configs": [], "serves": [], "run_called": False}
def prim(v):
    return v if isinstance(v, (str, int, float, bool, type(None))) else "<%s>" % type(v).__name__
class FakeConfig:
    def __init__(self, app=None, *a, **kw):
        rec["configs"].append({"app": app if isinstance(app, str) else "<%s>" % type(app).__name__,
                               "args": [prim(x) for x in a], "kw": {k: prim(v) for k, v in kw.items()}})
def describe(socks):
    out = []
    for s in (socks or []):
        import socket as so
        d = {"family": s.family.name, "type": s.type.name, "name": list(s.getsockname())[:2]}
        for nm in ("SO_REUSEPORT", "SO_REUSEADDR"):
            try:
                d[nm] = s.getsockopt(so.SOL_SOCKET, getattr(so, nm))
            except (OSError, AttributeError):
                d[nm] = None
        out.append(d)
    return out
class FakeServer:
    def __init__(self, config=None, *a, **kw):
        self.config = config
        self.should_exit = False
        self.force_exit = False
    async def serve(self, sockets=None):
        rec["serves"].append({"via": "serve", "sockets": describe(sockets)})
    def run(self, sockets=None):
        rec["serves"].append({"via": "run", "sockets": describe(sockets)})
def fake_run(*a, **kw):
    rec["run_called"] = True
    raise SystemExit(99)
for mod in (uvicorn, uvicorn.config):
    mod.Config = FakeConfig
for mod in (uvicorn, uvicorn.server):
    mod.Server = FakeServer
uvicorn.run = fake_run
res = os.path.dirname(os.path.realpath(__file__))
code = 0
sys.argv = [os.path.join(res, "serve.py")] + sys.argv[1:]
try:
    runpy.run_path(os.path.join(res, "serve.py"), run_name="__main__")
except SystemExit as e:
    code = e.code if isinstance(e.code, int) else (0 if e.code is None else 1)
sys.stdout.write("DRIVER " + json.dumps(rec) + "\n")
sys.stdout.flush()
os._exit(code)
'''


def env_for(data, secret="x" * 43, extra=None):
    # the lifespan starts go2rtc: a fake executable (sleeps) stands in for it so no real go2rtc, camera or network is used
    fake = Path(data) / "fake-go2rtc"
    if not fake.exists():
        fake.write_text("#!/bin/sh\nexec sleep 3600\n")
        fake.chmod(0o755)
    e = {"SENTINEL_GO2RTC": str(fake), "PATH": os.environ.get("PATH", "/usr/bin:/bin"), "SENTINEL_DATA": str(data), "SENTINEL_APP_SECRET": secret,
         "SENTINEL_APP_MODE": "1", "HOME": str(data), "TMPDIR": str(data)}
    if extra:
        e.update(extra)
    return e


def drive(res, data, args, extra_env=None, timeout=90):
    p = subprocess.run([PY, "-I", "-B", str(res / "launch.py"), "script", "_drive_serve.py", *args],
                       env=env_for(data, extra=extra_env), cwd=str(data), capture_output=True, text=True, timeout=timeout)
    line = [l for l in p.stdout.splitlines() if l.startswith("DRIVER ")]
    rec = json.loads(line[0][7:]) if line else None
    return p, rec


def listening_on(host, port, timeout=0.5):
    try:
        socket.create_connection((host, port), timeout).close()
        return True
    except OSError:
        return False


def answers_http(host, port):
    """True once the app itself answers (the pre-bound sockets accept in the kernel before uvicorn starts serving)."""
    try:
        s = socket.create_connection((host, port), 2)
    except OSError:
        return False
    try:
        s.sendall(b"GET /api/status HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
        s.settimeout(3)
        return s.recv(16).startswith(b"HTTP/1.")
    except OSError:
        return False
    finally:
        s.close()


def bind_probe(host, port, reuseport, reuseaddr=True):
    """Try to bind a second socket; returns None if it bound, else the errno."""
    fam = socket.AF_INET6 if ":" in host else socket.AF_INET
    s = socket.socket(fam, socket.SOCK_STREAM)
    try:
        if reuseaddr:
            s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        if reuseport:
            s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEPORT, 1)
        s.bind((host, port))
        s.listen(1)
        return None
    except OSError as e:
        return e.errno
    finally:
        s.close()


def finish():
    ok = sum(PASS)
    print(f"{ok}/{len(PASS)} passed")
    sys.exit(0 if ok == len(PASS) else 1)


def main():
    check("mac/SentinelEye/Resources/serve.py exists (new bundle resource)", (RES_SRC / "serve.py").is_file())
    scratch = Path(tempfile.mkdtemp(prefix="u98-serve-", dir="/private/tmp/claude-501" if os.path.isdir("/private/tmp/claude-501") else None)).resolve()
    data = scratch / "data"
    data.mkdir()
    res = build_bundle(scratch / "bundle")
    (res / "_drive_serve.py").write_text(DRIVER)
    if not (res / "serve.py").is_file():
        print("no serve.py in the scratch bundle: the remaining checks cannot run")
        finish()
    lan = lan_candidate()
    print("note: second bindable address for the LAN-on cases: %s" % (lan or "none (LAN-on checks reported as unavailable)"))

    # =================================================================== Part A: Config kwargs and socket list
    P = free_port()
    p, rec = drive(res, data, ["--port", str(P), "--bind", "127.0.0.1"])
    check("A1 LAN off: serve.py runs to completion with a server started", p.returncode == 0 and rec is not None and len(rec["serves"]) == 1,
          (p.returncode, (p.stdout + p.stderr)[-600:]))
    if rec and rec["serves"]:
        socks = rec["serves"][0]["sockets"]
        check("A1 LAN off: served through Server.serve(sockets=...) , uvicorn.run not used", rec["serves"][0]["via"] in ("serve", "run") and not rec["run_called"])
        check("A1 LAN off: exactly one socket, 127.0.0.1:P, AF_INET, SOCK_STREAM",
              len(socks) == 1 and socks[0]["name"] == ["127.0.0.1", P] and socks[0]["family"] == "AF_INET" and socks[0]["type"] == "SOCK_STREAM", socks)
        check("A1 no socket sets SO_REUSEPORT", all(not s["SO_REUSEPORT"] for s in socks), socks)
        cfgs = rec["configs"]
        check("A1 exactly one uvicorn.Config", len(cfgs) == 1, cfgs)
        kw = cfgs[0]["kw"] if cfgs else {}
        check("A1 Config(proxy_headers=False) is passed explicitly (E3)", kw.get("proxy_headers") is False, kw)
        check("A1 Config does not turn lifespan off (go2rtc start and PlaybackService need it)", kw.get("lifespan", "auto") in ("auto", "on"), kw)
        check("A1 Config carries no wildcard host, no uds, no fd",
              kw.get("host", "127.0.0.1") not in WILDCARDS and "uds" not in kw and "fd" not in kw, kw)
        check("A1 Config gets the app object or flat module string of the backend",
              cfgs[0]["app"] in ("<FastAPI>", "server:app") or cfgs[0]["app"].startswith("<"), cfgs[0]["app"])

    # LAN on
    if lan:
        P2 = free_port()
        p, rec = drive(res, data, ["--port", str(P2), "--bind", "127.0.0.1", "--bind", lan])
        socks = rec["serves"][0]["sockets"] if rec and rec["serves"] else []
        check("A2 LAN on: exactly two sockets, 127.0.0.1:P and <LAN address>:P (any order)",
              p.returncode == 0 and sorted(tuple(s["name"]) for s in socks) == sorted([("127.0.0.1", P2), (lan, P2)]),
              (p.returncode, socks, (p.stdout + p.stderr)[-300:]))
        check("A2 LAN on: no socket sets SO_REUSEPORT and none is a wildcard",
              all(not s["SO_REUSEPORT"] and s["name"][0] not in WILDCARDS for s in socks), socks)
        check("A2 LAN on: still proxy_headers=False", bool(rec and rec["configs"] and rec["configs"][0]["kw"].get("proxy_headers") is False))
        # order independence and a repeated address
        p, rec = drive(res, data, ["--port", str(P2), "--bind", lan, "--bind", "127.0.0.1"])
        socks = rec["serves"][0]["sockets"] if rec and rec["serves"] else []
        check("A2 LAN on, reversed argument order: the same two sockets",
              sorted(tuple(s["name"]) for s in socks) == sorted([("127.0.0.1", P2), (lan, P2)]))
    else:
        print("SKIP A2 (no second local IPv4 address available on this host)")

    # IPv6 loopback bind is allowed and kept explicit
    if v6_available():
        P3 = free_port()
        p, rec = drive(res, data, ["--port", str(P3), "--bind", "127.0.0.1", "--bind", "::1"])
        socks = rec["serves"][0]["sockets"] if rec and rec["serves"] else []
        check("A3 --bind ::1 is honoured as an explicit AF_INET6 socket (never '::')",
              sorted(tuple(s["name"]) for s in socks) == sorted([("127.0.0.1", P3), ("::1", P3)]) and all(not s["SO_REUSEPORT"] for s in socks), socks)

    # never a wildcard, even when asked: exit non-zero, nothing served, nothing left bound
    for bad in WILDCARDS + BAD_HOSTS:
        Pw = free_port()
        p, rec = drive(res, data, ["--port", str(Pw), "--bind", bad])
        check("A4 --bind %r: refused, exit non-zero, no server started, nothing listening on the port" % bad,
              p.returncode != 0 and (rec is None or not rec["serves"]) and not listening_on("127.0.0.1", Pw), (p.returncode, rec))
    for bad in ("0.0.0.0", "::"):
        Pw = free_port()
        p, rec = drive(res, data, ["--port", str(Pw), "--bind", "127.0.0.1", "--bind", bad])
        check("A4 --bind 127.0.0.1 --bind %s: the whole start is refused (no partial bind of the good address)" % bad,
              p.returncode != 0 and (rec is None or not rec["serves"]) and not listening_on("127.0.0.1", Pw), (p.returncode, rec))
    for label, args in (("no --port", ["--bind", "127.0.0.1"]), ("no --bind", ["--port", str(free_port())]),
                        ("port 0", ["--port", "0", "--bind", "127.0.0.1"]), ("port 65536", ["--port", "65536", "--bind", "127.0.0.1"]),
                        ("port abc", ["--port", "abc", "--bind", "127.0.0.1"]), ("port -1", ["--port", "-1", "--bind", "127.0.0.1"]),
                        ("port 08000", ["--port", "08000", "--bind", "127.0.0.1"]), ("no arguments", [])):
        p, rec = drive(res, data, args)
        check("A5 %s: refused, exit non-zero, no server started" % label,
              p.returncode != 0 and (rec is None or not rec["serves"]), (p.returncode, rec))
    # environment never selects the bind
    Pe = free_port()
    p, rec = drive(res, data, ["--port", str(Pe), "--bind", "127.0.0.1"],
                   extra_env={"SENTINEL_HOST": "0.0.0.0", "SENTINEL_PORT": str(Pe + 1), "HOST": "0.0.0.0", "PORT": str(Pe + 2),
                              "UVICORN_HOST": "0.0.0.0", "UVICORN_PORT": str(Pe + 3)})
    socks = rec["serves"][0]["sockets"] if rec and rec["serves"] else []
    check("A6 SENTINEL_HOST/SENTINEL_PORT/UVICORN_* in the environment are ignored: still exactly 127.0.0.1:P",
          [tuple(s["name"]) for s in socks] == [("127.0.0.1", Pe)], socks)
    # no secret in the output
    check("A7 serve.py prints nothing containing the app secret", "x" * 43 not in (p.stdout.replace(json.dumps(rec), "") + p.stderr))

    # =================================================================== Part B: the real thing
    import test_hello_binding as B

    def launch(args, secret):
        e = env_for(data, secret=secret)
        proc = subprocess.Popen([PY, "-I", "-B", str(res / "launch.py"), "script", "serve.py", *args], env=e, cwd=str(data),
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        return proc

    def wait_up(proc, port, timeout=60):
        t0 = time.time()
        while time.time() - t0 < timeout:
            if proc.poll() is not None:
                return False
            if answers_http("127.0.0.1", port):
                return True
            time.sleep(0.3)
        return False

    def stop(proc):
        if proc.poll() is None:
            proc.send_signal(signal.SIGTERM)
            try:
                proc.wait(15)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()
                return "hung"
        return proc.returncode

    secret = B.b64u(os.urandom(32))
    # ---- LAN off
    P = free_port()
    proc = launch(["--port", str(P), "--bind", "127.0.0.1"], secret)
    up = wait_up(proc, P)
    check("B1 LAN off: the backend started through launch.py script serve.py and listens on 127.0.0.1:P", up,
          (proc.stderr.read()[-800:] if proc.poll() is not None else "").replace(secret, "<S>"))
    try:
        if up:
            s, info = B.must_verify(("127.0.0.1", P), secret)
            check("B1 hello v2 verifies on 127.0.0.1:P (the proof is bound to this connection's endpoints)",
                  s is not None and info["proof"] == info["want"])
            s and s.close()
            check("B1 no proxy-header trust: the hello with X-Forwarded-For is refused with 400",
                  _xff_status(("127.0.0.1", P)) == 400)
            for err, nm in ((bind_probe("127.0.0.1", P, reuseport=True), "SO_REUSEPORT + SO_REUSEADDR"),
                            (bind_probe("127.0.0.1", P, reuseport=True, reuseaddr=False), "SO_REUSEPORT alone"),
                            (bind_probe("127.0.0.1", P, reuseport=False), "SO_REUSEADDR only (E1)")):
                check("B1 a second binder on 127.0.0.1:P with %s is refused" % nm, err is not None, err)
            if lan:
                check("B1 LAN off: nothing listens on %s:P (no wildcard socket)" % lan, not listening_on(lan, P))
            if v6_available():
                check("B1 LAN off: nothing listens on [::1]:P (no [::] socket)", not listening_on("::1", P))
    finally:
        rc = stop(proc)
    check("B1 SIGTERM stops serve.py within 15 s (graceful, exit 0 or re-raised SIGTERM), port released",
          rc in (0, -signal.SIGTERM) and not listening_on("127.0.0.1", P), rc)

    # ---- LAN on
    if lan:
        P = free_port()
        proc = launch(["--port", str(P), "--bind", "127.0.0.1", "--bind", lan], secret)
        up = wait_up(proc, P)
        check("B2 LAN on: the backend started with two explicit sockets", up,
              (proc.stderr.read()[-800:] if proc.poll() is not None else "").replace(secret, "<S>"))
        try:
            if up:
                for addr in ("127.0.0.1", lan):
                    s, info = B.must_verify((addr, P), secret)
                    check("B2 hello v2 verifies on %s:P" % addr, s is not None and info["proof"] == info["want"])
                    s and s.close()
                    for nm, rp, ra in (("SO_REUSEPORT", True, True), ("SO_REUSEPORT without REUSEADDR", True, False),
                                       ("SO_REUSEADDR only", False, True)):
                        err = bind_probe(addr, P, reuseport=rp, reuseaddr=ra)
                        check("B2 a second binder on %s:P with %s is refused" % (addr, nm), err is not None, err)
                if v6_available():
                    check("B2 LAN on: nothing listens on [::1]:P", not listening_on("::1", P))
        finally:
            rc = stop(proc)
        check("B2 SIGTERM stops the LAN-on backend within 15 s, both ports released",
              rc in (0, -signal.SIGTERM) and not listening_on("127.0.0.1", P) and not listening_on(lan, P), rc)
    else:
        print("SKIP B2 (no second local IPv4 address available on this host)")

    # ---- a wildcard request through the real launcher binds nothing
    Pw = free_port()
    proc = launch(["--port", str(Pw), "--bind", "0.0.0.0"], secret)
    try:
        rc = proc.wait(60)
    except subprocess.TimeoutExpired:
        rc = None
        proc.kill()
    check("B3 --bind 0.0.0.0 through the real launcher: exits non-zero and nothing listens on the port",
          rc not in (None, 0) and not listening_on("127.0.0.1", Pw) and not (lan and listening_on(lan, Pw)), rc)
    shutil.rmtree(scratch, ignore_errors=True)
    finish()


def _xff_status(addr):
    s = socket.create_connection(addr, timeout=5)
    try:
        s.sendall(("GET /api/app/hello?n=%s&p=http HTTP/1.1\r\nHost: x\r\nX-Forwarded-For: 10.9.9.9\r\n\r\n"
                   % ("A" * 43)).encode())
        import test_hello_binding as B
        return B.read_response(s)[0]
    finally:
        s.close()


if __name__ == "__main__":
    main()
