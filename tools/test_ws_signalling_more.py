"""Three /ws signalling cases tools/test_ws_signalling.py leaves open (U-84b; docs/mac/SPEC.md AC-040):

- with X-Forwarded-For present the peer address is not believed, even when it equals the header and the candidate:
  uvicorn's defaults take a loopback peer's address from that header, so the caller chose it. `.local` still passes
- a candidate whose priority is thousands of digits long is dropped like any other bad one, socket left open
- the browser's empty end-of-candidates message is ordinary, so it logs no warning

Each scenario runs `import server` in a child interpreter with its own scratch SENTINEL_DATA and drives server.app's
/ws as raw ASGI against a fake go2rtc on a random loopback port. Never touches data/, a real go2rtc or the recorder.

   .venv/bin/python3 tools/test_ws_signalling_more.py
"""
import asyncio
import itertools
import json
import logging
import os
import subprocess
import sys
import tempfile
import threading
import urllib.parse
from pathlib import Path

from websockets.asyncio.server import serve as ws_tcp_serve
from websockets.datastructures import Headers
from websockets.http11 import Response

HERE = Path(__file__).resolve()
ROOT = HERE.parent.parent
APP = ROOT / "app"

PEER = "192.168.1.50"
LOCAL = "candidate:2 1 UDP 2122260223 abc123.local 54321 typ host"
LONG = "7" * 5000       # past CPython's int() digit limit

PASS = []
WARNINGS = []
_MARK = itertools.count(1)


def check(name, ok, extra=""):
    PASS.append(bool(ok))
    extra = " ".join(str(extra).split())[:240]
    print(("PASS " if ok else "FAIL ") + name + (f"  [{extra}]" if extra and not ok else ""))


def capture_warnings():
    """Every logger's WARNING and above, including loggers that don't propagate to the root."""
    original = logging.Logger.callHandlers

    def call(self, record):
        if record.levelno >= logging.WARNING:
            WARNINGS.append(f"{record.name}: {record.getMessage()}")
        return original(self, record)

    logging.Logger.callHandlers = call


def canon(kind, value):
    return json.dumps({"type": kind, "value": value})


def cand(value):
    return canon("webrtc/candidate", value)


def host(ip, priority="2122260223"):
    return f"candidate:1 1 UDP {priority} {ip} 54321 typ host"


# ---------------------------------------------------------------------------- fake go2rtc and ASGI driver

class FakeGo2rtc:
    def __init__(self):
        self.messages = []
        self.port = None
        self._ready = threading.Event()

    async def _process_request(self, connection, request):
        if urllib.parse.urlsplit(request.path).path == "/api/ws":
            return None
        return Response(404, "Not Found", Headers([("Content-Type", "text/plain")]), b"not found")

    async def _handler(self, ws):
        async for m in ws:
            self.messages.append(m)

    async def _run(self):
        async with ws_tcp_serve(self._handler, "127.0.0.1", 0, process_request=self._process_request) as srv:
            self.port = srv.sockets[0].getsockname()[1]
            self._ready.set()
            await asyncio.Event().wait()

    def start(self):
        threading.Thread(target=lambda: asyncio.run(self._run()), daemon=True).start()
        if not self._ready.wait(5):
            raise RuntimeError("fake go2rtc did not start")


class Ctx:
    def __init__(self, server, fake):
        self.server, self.fake = server, fake
        self.loop = asyncio.new_event_loop()

    def through(self, msgs, headers=(), peer=PEER):
        """Send msgs then a marker. Returns (what go2rtc got besides the marker, marker arrived, close code, error)."""
        mark = canon("mse", f"marker-{next(_MARK)}")
        self.fake.messages.clear()
        close, error = self.loop.run_until_complete(self._drive(list(msgs) + [mark], peer, headers, mark))
        got = list(self.fake.messages)
        return [m for m in got if m != mark], mark in got, close, error

    async def _drive(self, msgs, peer, headers, mark):
        scope = {
            "type": "websocket", "asgi": {"version": "3.0"}, "http_version": "1.1", "scheme": "ws",
            "path": "/ws", "raw_path": b"/ws", "root_path": "", "query_string": b"src=c1_sub",
            "headers": [(k.encode("latin-1"), v.encode("latin-1")) for k, v in headers],
            "client": (peer, 54321), "server": ("127.0.0.1", 8007), "subprotocols": [],
        }
        queue = [{"type": "websocket.connect"}] + [{"type": "websocket.receive", "text": m} for m in msgs]
        close = [None]
        loop = asyncio.get_running_loop()

        async def receive():
            if queue:
                return queue.pop(0)
            end = loop.time() + 1.5
            while loop.time() < end and mark not in self.fake.messages and close[0] is None:
                await asyncio.sleep(0.01)
            return {"type": "websocket.disconnect", "code": 1000}

        async def send(ev):
            if ev["type"] == "websocket.close":
                close[0] = ev.get("code", 1000)

        error = ""
        try:
            await asyncio.wait_for(self.server.app(scope, receive, send), 4.0)
        except asyncio.TimeoutError:
            error = "timeout"
        except Exception as exc:
            error = f"{type(exc).__name__}: {str(exc)[:120]}"
        await asyncio.sleep(0.03)
        return close[0], error

    def forwarded(self, name, raw, **kw):
        got, arrived, close, error = self.through([raw], **kw)
        check(name, got == [raw] and arrived and not error, f"got={got!r} marker={arrived} close={close} {error}")

    def dropped(self, name, raw, **kw):
        got, arrived, close, error = self.through([raw], **kw)
        check(name, got == [] and arrived and close != 1008 and not error,
              f"got={[m[:80] for m in got]!r} marker={arrived} close={close} {error}")


def setup(fake):
    import appsecret
    import go2rtc as g2mod
    import settings as cfg
    from settings import Channel, Connection, Settings

    s = Settings(connection=Connection(host="192.0.2.10", username="u", password="p"),
                 channels=[Channel(id="c1", channel=1)])
    cfg.save(s)
    import server
    server.db.init()
    server.current = lambda: s
    g2mod.API_PORT = server.API_PORT = fake.port
    g2mod.API = f"http://127.0.0.1:{fake.port}"
    server.state["go2rtc"] = g2mod.Go2rtc(lambda: s)
    check("precondition: the app secret is unset", not appsecret.enabled())
    return server


# ---------------------------------------------------------------------------- scenarios

def scenario_forwarded(ctx):
    ctx.forwarded("control: without the header, the peer's own address is forwarded", cand(host(PEER)))
    for label, value in (("equal to the peer", PEER), ("a list ending in the peer", f"203.0.113.7, {PEER}"),
                         ("a list starting with the peer", f"{PEER}, 203.0.113.7")):
        xff = [("x-forwarded-for", value)]
        ctx.dropped(f"X-Forwarded-For {label}: a candidate naming the peer address is dropped",
                    cand(host(PEER)), headers=xff)
        ctx.forwarded(f"X-Forwarded-For {label}: a .local candidate still passes", cand(LOCAL), headers=xff)


def scenario_long(ctx):
    ctx.forwarded("control: a candidate is forwarded", cand(host(PEER)))
    for label, value in (("peer address", host(PEER, LONG)), (".local", LOCAL.replace("2122260223", LONG))):
        ctx.dropped(f"5000-digit priority ({label}): dropped, socket left open", cand(value))
    got, arrived, close, error = ctx.through([cand(host(PEER, LONG)), cand(LOCAL)])
    check("5000-digit priority: the next candidate on the same socket still goes through",
          got == [cand(LOCAL)] and arrived and close != 1008 and not error,
          f"got={[m[:80] for m in got]!r} marker={arrived} close={close} {error}")


def scenario_end_of_candidates(ctx):
    log = logging.getLogger("u84b.selftest")
    log.propagate = False
    log.addHandler(logging.NullHandler())
    log.warning("seen")
    check("harness: a warning from a non-propagating logger is captured", any("seen" in w for w in WARNINGS))

    WARNINGS.clear()
    got, arrived, close, error = ctx.through([])
    check("control: a plain exchange logs no warning", arrived and not WARNINGS, WARNINGS)

    # first dropped-or-not message of this process, so a warn-once-per-connection cannot already be spent
    empty = cand("")
    WARNINGS.clear()
    got, arrived, close, error = ctx.through([empty])
    check("end-of-candidates keeps the socket open", arrived and close != 1008 and not error and got in ([], [empty]),
          f"got={got!r} close={close} {error}")
    check("end-of-candidates logs no warning", not WARNINGS, WARNINGS)

    WARNINGS.clear()
    got, arrived, close, error = ctx.through([cand(LOCAL), empty])
    check("a normal gathering (candidate, then the end marker) logs no warning",
          arrived and close != 1008 and cand(LOCAL) in got and not WARNINGS, f"got={got!r} {WARNINGS}")


SCENARIOS = {"forwarded": scenario_forwarded, "long": scenario_long, "end": scenario_end_of_candidates}


def child(mode):
    capture_warnings()
    sys.path.insert(0, str(APP))
    fake = FakeGo2rtc()
    fake.start()
    SCENARIOS[mode](Ctx(setup(fake), fake))


def main():
    if len(sys.argv) == 3 and sys.argv[1] == "--child":
        child(sys.argv[2])
        sys.exit(0 if all(PASS) else 1)

    for mode in SCENARIOS:
        with tempfile.TemporaryDirectory(prefix=f"se-u84b-{mode}-") as td:
            env = {k: v for k, v in os.environ.items() if not k.startswith("SENTINEL_")}
            env.update(SENTINEL_DATA=td, PYTHONDONTWRITEBYTECODE="1")
            r = subprocess.run([sys.executable, str(HERE), "--child", mode], capture_output=True, text=True,
                               env=env, cwd=str(ROOT), timeout=120)
        print(f"--- {mode}")
        lines = [l for l in r.stdout.splitlines() if l.startswith(("PASS ", "FAIL "))]
        for line in lines:
            PASS.append(line.startswith("PASS "))
            print(line)
        if not lines or (r.returncode != 0 and all(l.startswith("PASS ") for l in lines)):
            check(f"{mode}: child ran to completion", False, f"rc={r.returncode} {r.stderr[-600:]}")

    print(f"\n{sum(PASS)}/{len(PASS)} passed")
    sys.exit(0 if all(PASS) else 1)


if __name__ == "__main__":
    main()
