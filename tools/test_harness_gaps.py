"""Behaviour of the U-02 harness pieces that the first test files did not pin (found by the mutation run, docs/mac/PLAN.md U-02).
Pure Python, scratch dirs only, loopback only.

   .venv/bin/python3 tools/test_harness_gaps.py

Covers tools/mac_stub_backend.py (loopback-only bind, request counter shape, `match` needs ALL keys, hello validation and
no-store, a route without `status` answers 200) and tools/fake_playback_ws.py (queued notice past the speed budget of 16, refused
speed, hold/resume acknowledgements, a seek starts a new segment). The shell scripts are covered by tools/mac_it_harness_gaps.py.
"""
import asyncio
import base64
import datetime
import hashlib
import hmac
import json
import os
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
sys.path.insert(0, str(ROOT / "tools"))
PASS = []


def check(name, ok):
    print(("PASS " if ok else "FAIL ") + name)
    PASS.append(bool(ok))


def free_port():
    for p in range(18900, 18950):
        with socket.socket() as s:
            try:
                s.bind(("127.0.0.1", p))
                return p
            except OSError:
                continue
    raise SystemExit("no free port in 18900-18949")


def get(port, path, method="GET", body=None):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(f"http://127.0.0.1:{port}{path}", data=data, method=method,
                                 headers={"Content-Type": "application/json"} if data else {})
    try:
        with urllib.request.urlopen(req, timeout=10) as r:
            return r.status, r.read(), dict(r.headers)
    except urllib.error.HTTPError as e:
        return e.code, e.read(), dict(e.headers)


def start_stub(*args):
    port = free_port()
    p = subprocess.Popen([sys.executable, str(STUB), "--port", str(port), *args], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    for _ in range(100):
        try:
            socket.create_connection(("127.0.0.1", port), timeout=0.2).close()
            return p, port
        except OSError:
            time.sleep(0.1)
    p.kill()
    raise SystemExit("stub did not start")


# ---------------------------------------------------------------- stub backend
with tempfile.TemporaryDirectory(prefix="gaps-routes-") as rd:
    Path(rd, "t.json").write_text(json.dumps([
        {"method": "POST", "path": "/m", "match": {"a": 1, "b": 2}, "status": 201, "body": {"ok": True}},
        {"method": "GET", "path": "/nostatus", "body": {"x": 1}},
    ]))
    secret = base64.urlsafe_b64encode(os.urandom(32)).rstrip(b"=").decode()
    # "--secret=VALUE": a random urlsafe-base64 secret can start with "-", which argparse would read as an option
    p, port = start_stub("--scenario", "viewer", f"--secret={secret}", "--routes-dir", rd)
    try:
        code, body, _ = get(port, "/__stub/requests")
        check("the first request counts as 1", code == 200 and json.loads(body).get("count") == 1)
        check("/__stub/requests is exactly {count, scenario}", json.loads(body) == {"count": 1, "scenario": "viewer"})
        code, body, _ = get(port, "/__stub/requests")
        check("the second request counts as 2", json.loads(body)["count"] == 2)

        code, body, _ = get(port, "/m", "POST", {"a": 1, "b": 2})
        check("control: every match key satisfied -> the entry answers (201)", code == 201)
        check("match with only one of two keys satisfied -> 404", get(port, "/m", "POST", {"a": 1, "b": 3})[0] == 404)
        check("match with the other key satisfied only -> 404", get(port, "/m", "POST", {"a": 0, "b": 2})[0] == 404)
        check("match with a missing key -> 404", get(port, "/m", "POST", {"a": 1})[0] == 404)
        check("match with no body -> 404", get(port, "/m", "POST")[0] == 404)
        check("a route without `status` answers 200", get(port, "/nostatus")[0] == 200)

        nonce = base64.urlsafe_b64encode(os.urandom(32)).rstrip(b"=").decode()
        code, body, hdr = get(port, f"/api/app/hello?n={nonce}&p=http")
        check("hello 200 for a valid nonce", code == 200)
        check("hello 200 carries Cache-Control: no-store", {k.lower(): v for k, v in hdr.items()}.get("cache-control") == "no-store")
        check("a 44-character nonce ending in '=' -> 400", len(nonce + "=") == 44 and get(port, f"/api/app/hello?n={nonce}=&p=http")[0] == 400)
        check("a 42-character nonce -> 400", get(port, f"/api/app/hello?n={nonce[:42]}&p=http")[0] == 400)
        check("purpose foo -> 400", get(port, f"/api/app/hello?n={nonce}&p=foo")[0] == 400)
        check("missing purpose -> 400", get(port, f"/api/app/hello?n={nonce}")[0] == 400)
        check("missing nonce -> 400", get(port, "/api/app/hello?p=http")[0] == 400)

        # listens on loopback only: the same port on this host's other interface addresses refuses
        addrs = set()
        try:
            for info in socket.getaddrinfo(socket.gethostname(), None, socket.AF_INET):
                addrs.add(info[4][0])
        except OSError:
            pass
        try:
            with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as u:
                u.connect(("192.0.2.1", 9))   # a UDP "connect" sends nothing; it only picks the outgoing address
                addrs.add(u.getsockname()[0])
        except OSError:
            pass
        others = sorted(a for a in addrs if not a.startswith("127.") and a != "0.0.0.0")
        if not others:
            print("skipped: no non-loopback address on this host")
        for a in others:
            try:
                socket.create_connection((a, port), timeout=2).close()
                refused = False
            except OSError:
                refused = True
            check(f"stub is not reachable on {a} (loopback only)", refused)
    finally:
        p.kill()
        p.wait()

p, port = start_stub("--scenario", "admin")
try:
    check("without --secret the hello path is a 404", get(port, "/api/app/hello?n=" + "A" * 43 + "&p=http")[0] == 404)
finally:
    p.kill()
    p.wait()

# ---------------------------------------------------------------- fake playback websocket
try:
    import fake_playback_ws as fp
    from websockets.asyncio.client import connect
    from websockets.asyncio.server import serve
except ImportError as e:
    print(f"skipped: fake playback ws needs `websockets` ({e})")
    fp = None


async def ws_tests():
    import argparse
    with tempfile.TemporaryDirectory(prefix="gaps-ws-") as td:
        base = fp.make_footage(Path(td), n=4000)
        ns = argparse.Namespace(footage=td, port=0, refuse_first=0, queued=0.0, error_channel="", log="")
        s = fp.Server(ns)
        async with serve(s.handler, "127.0.0.1", 0, process_request=s.process_request, max_size=None, compression=None) as srv:
            port = srv.sockets[0].getsockname()[1]
            url = f"ws://127.0.0.1:{port}/api/playback/ws"

            def iso(off):
                return datetime.datetime.fromtimestamp(base + off, datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%fZ")

            async def next_json(ws, want, timeout=8):
                """First JSON message whose type is `want` (binary frames skipped); None on timeout/close."""
                async def go():
                    while True:
                        m = await ws.recv()
                        if isinstance(m, bytes):
                            continue
                        d = json.loads(m)
                        if d.get("type") == want:
                            return d
                try:
                    return await asyncio.wait_for(go(), timeout)
                except (asyncio.TimeoutError, Exception):
                    return None

            # the budget: A takes 16, so B (speed 1) is told it is queued
            async with connect(f"{url}?channel=ch1&start={iso(1.5)}&speed=16") as a:
                pa = await next_json(a, "playing")
                check("A at speed 16 is admitted at scale 16", pa is not None and str(pa.get("scale")) == "16")
                async with connect(f"{url}?channel=ch2&start={iso(1.5)}&speed=1") as b:
                    q = await asyncio.wait_for(b.recv(), 5)
                    check("a session that would push the total past 16 gets a `queued` note",
                          json.loads(q).get("type") == "queued")
            await asyncio.sleep(0.3)

            # a refused speed change, and an accepted one
            async with connect(f"{url}?channel=ch1&start={iso(1.5)}&speed=8") as a:
                await next_json(a, "playing")
                async with connect(f"{url}?channel=ch2&start={iso(1.5)}&speed=4") as b:
                    await next_json(b, "playing")
                    await b.send(json.dumps({"type": "speed", "scale": "16"}))
                    f = await next_json(b, "feed")
                    check("a speed that would pass the budget is answered with a feed note carrying `refused`",
                          f is not None and f.get("refused") == "16" and str(f.get("scale")) == "4")
                    await b.send(json.dumps({"type": "speed", "scale": "2"}))
                    f = await next_json(b, "feed")
                    check("a speed that fits is acknowledged with the new scale and no `refused`",
                          f is not None and str(f.get("scale")) == "2" and "refused" not in f)
            await asyncio.sleep(0.3)

            # hold / resume / seek on one session
            async with connect(f"{url}?channel=ch1&start={iso(1.5)}&speed=1") as w:
                await next_json(w, "playing")
                await w.send(json.dumps({"type": "hold"}))
                f = await next_json(w, "feed")
                check("hold is acknowledged with a feed note, hold true", f is not None and f.get("hold") is True)
                await w.send(json.dumps({"type": "resume"}))

                async def resumed():
                    while True:
                        m = await w.recv()
                        if not isinstance(m, bytes):
                            d = json.loads(m)
                            if d.get("type") == "feed" and d.get("hold") is False:
                                return d
                try:
                    f = await asyncio.wait_for(resumed(), 8)
                except Exception:
                    f = None
                check("resume is acknowledged with a feed note, hold false", f is not None and f.get("hold") is False)
                await w.send(json.dumps({"type": "seek", "t": iso(200.5)}))
                seg = await next_json(w, "segment")
                check("a seek starts a new segment (type \"segment\")", seg is not None)
                check("the new segment's display_from is the seek time",
                      seg is not None and abs(seg["display_from"] - (base + 200.5)) < 1e-3)


if fp is not None:
    asyncio.run(asyncio.wait_for(ws_tests(), 90))

print(f"{sum(PASS)}/{len(PASS)} passed")
sys.exit(0 if PASS and all(PASS) else 1)
