"""WebRTC signalling filter on the /ws proxy for every install (U-102, everyone-fix H-14; docs/mac/SPEC.md AC-040,
with the shape cases of AC-014 and the offer/candidate rules of AC-037).

SENTINEL_APP_SECRET and SENTINEL_WEBRTC_BIND are unset here: this is run.sh and Docker. A signed-in browser must
keep live view (`webrtc` with `mse` fallback) while the proxy stops forwarding its raw text, so the browser can no
longer name an address for go2rtc to send connectivity checks to.

Each scenario runs `import server` in a child interpreter with its own scratch SENTINEL_DATA, drives server.app's
/ws as raw ASGI (so the peer IP can be chosen) and records what a fake go2rtc on a random loopback TCP port receives.
Pure Python; never touches data/, a real go2rtc or the recorder.

Where "nothing was forwarded" matters, a marker `mse` message follows on the same socket and the check waits for it,
so a dropped message cannot pass just because nothing had arrived yet.

The Docker rule in AC-040 ("peer IP or .local") is the same as the native one, so no particular Docker detection is
assumed; the Docker scenario only sets the spec's example variable and uses the bridge gateway as the peer.

   .venv/bin/python3 tools/test_ws_signalling.py
"""
import asyncio
import itertools
import json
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

PEER = "192.168.1.50"       # a LAN browser
GATEWAY = "172.17.0.1"      # what a container sees behind the Docker bridge
PW = "correct horse battery"
REPLY = json.dumps({"type": "mse", "value": 'video/mp4; codecs="avc1.640029"'})

PASS = []
_MARK = itertools.count(1)


def check(name, ok, extra=""):
    PASS.append(bool(ok))
    extra = " ".join(str(extra).split())[:240]
    print(("PASS " if ok else "FAIL ") + name + (f"  [{extra}]" if extra and not ok else ""))


def canon(kind, value):
    return json.dumps({"type": kind, "value": value})


def host(ip, extra=""):
    return f"candidate:1 1 UDP 2122260223 {ip} 54321 typ host{extra}"


# ---------------------------------------------------------------------------- fake go2rtc (TCP, as with secret unset)

class FakeGo2rtc:
    def __init__(self):
        self.messages = []      # ("text", str) | ("bytes", bytes), in arrival order
        self.connections = []   # (query, headers)
        self.port = None
        self._ready = threading.Event()
        self._stop = None
        self._loop = None

    async def _process_request(self, connection, request):
        u = urllib.parse.urlsplit(request.path)
        if u.path == "/api/ws":
            self.connections.append((u.query, {k.lower(): v for k, v in request.headers.items()}))
            return None
        return Response(404, "Not Found", Headers([("Content-Type", "text/plain")]), b"not found")

    async def _handler(self, ws):
        async for m in ws:
            if isinstance(m, bytes):
                self.messages.append(("bytes", m))
                continue
            self.messages.append(("text", m))
            try:
                if json.loads(m).get("type") == "mse":
                    await ws.send(REPLY)
            except Exception:
                pass

    async def _run(self):
        self._stop = asyncio.Event()
        async with ws_tcp_serve(self._handler, "127.0.0.1", 0, process_request=self._process_request) as srv:
            self.port = srv.sockets[0].getsockname()[1]
            self._ready.set()
            await self._stop.wait()

    def start(self):
        def target():
            self._loop = asyncio.new_event_loop()
            self._loop.run_until_complete(self._run())
            self._loop.close()

        self._thread = threading.Thread(target=target, daemon=True)
        self._thread.start()
        if not self._ready.wait(5):
            raise RuntimeError("fake go2rtc did not start")

    def stop(self):
        self._loop.call_soon_threadsafe(self._stop.set)
        self._thread.join(5)


# ---------------------------------------------------------------------------- ASGI driver

async def _drive(app, query, msgs, peer, headers, until):
    scope = {
        "type": "websocket", "asgi": {"version": "3.0"}, "http_version": "1.1", "scheme": "ws",
        "path": "/ws", "raw_path": b"/ws", "root_path": "", "query_string": query.encode("ascii"),
        "headers": [(k.lower().encode("latin-1"), v.encode("latin-1")) for k, v in headers],
        "client": (peer, 54321), "server": ("127.0.0.1", 8007), "subprotocols": [],
    }
    queue = asyncio.Queue()
    queue.put_nowait({"type": "websocket.connect"})
    for m in msgs:
        queue.put_nowait({"type": "websocket.receive", ("bytes" if isinstance(m, bytes) else "text"): m})
    res = {"accepted": False, "close_code": None, "sent": []}
    loop = asyncio.get_running_loop()

    async def receive():
        if not queue.empty():
            return queue.get_nowait()
        end = loop.time() + 1.5
        while loop.time() < end and not until(res):
            await asyncio.sleep(0.01)
        return {"type": "websocket.disconnect", "code": 1000}

    async def send(ev):
        if ev["type"] == "websocket.accept":
            res["accepted"] = True
        elif ev["type"] == "websocket.close":
            res["close_code"] = ev.get("code", 1000)
        elif ev["type"] == "websocket.send" and ev.get("text") is not None:
            res["sent"].append(ev["text"])

    task = asyncio.create_task(app(scope, receive, send))
    try:
        await asyncio.wait_for(task, 4.0)
    except asyncio.TimeoutError:
        pass
    except Exception as exc:
        res["error"] = f"{type(exc).__name__}: {exc}"
    await asyncio.sleep(0.03)   # let the fake finish reading what was sent before the close
    return res


class Ctx:
    def __init__(self, server, fake):
        self.server, self.fake = server, fake
        self.loop = asyncio.new_event_loop()

    def send(self, msgs, peer=PEER, headers=(), src="c1_sub", until=None):
        self.fake.messages.clear()
        self.fake.connections.clear()
        until = until or (lambda res: False)
        res = self.loop.run_until_complete(_drive(self.server.app, "src=" + src, msgs, peer, headers, until))
        return list(self.fake.messages), res

    def through(self, msgs, peer=PEER, headers=(), src="c1_sub"):
        """Send msgs then a marker. Returns (what go2rtc got before the marker, marker arrived, result)."""
        mark = canon("mse", f"marker-{next(_MARK)}")
        got, res = self.send(list(msgs) + [mark], peer, headers, src,
                             until=lambda r: ("text", mark) in self.fake.messages)
        arrived = ("text", mark) in got
        return [m for m in got if m != ("text", mark)], arrived, res

    # -- the three outcomes the spec allows
    def forwarded(self, name, raw, expected, **kw):
        got, arrived, res = self.through([raw], **kw)
        check(name, got == [("text", e) for e in expected] and arrived and res["close_code"] != 1008,
              f"got={got!r} marker={arrived} close={res['close_code']}")

    def dropped(self, name, raw, **kw):
        got, arrived, res = self.through([raw], **kw)
        check(name, got == [] and arrived and res["accepted"] and res["close_code"] != 1008,
              f"got={got!r} marker={arrived} close={res['close_code']}")

    def closed_1008(self, name, raw, **kw):
        mark = canon("mse", "after-violation")
        got, res = self.send([raw, mark], until=lambda r: r["close_code"] is not None
                             or ("text", mark) in self.fake.messages, **kw)
        check(name, got == [] and res["close_code"] == 1008, f"got={got!r} close={res['close_code']}")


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
    g2mod.API_PORT = fake.port
    g2mod.API = f"http://127.0.0.1:{fake.port}"
    server.API_PORT = fake.port
    server.state["go2rtc"] = g2mod.Go2rtc(lambda: s)
    check("precondition: the app secret is unset", not appsecret.enabled() and "SENTINEL_WEBRTC_BIND" not in os.environ)
    return server


OFFER_LINES = [
    "v=0",
    "o=- 123456 2 IN IP4 127.0.0.1",
    "s=-",
    "t=0 0",
    "a=group:BUNDLE 0",
    "m=video 9 UDP/TLS/RTP/SAVPF 96",
    "c=IN IP4 0.0.0.0",
    "a=candidate:1 1 udp 2122260223 192.168.1.77 54321 typ host generation 0",
    "a=candidate:2 1 udp 1686052607 203.0.113.7 54321 typ srflx raddr 192.168.1.50 rport 54321",
    f"a=candidate:3 1 udp 2122260223 {PEER} 54322 typ host",
    "a=end-of-candidates",
    "a=ice-ufrag:abcd",
    "a=recvonly",
    "a=rtpmap:96 H264/90000",
    "",
]


def offer(sep="\r\n"):
    return sep.join(OFFER_LINES)


def stripped(sep="\r\n"):
    return sep.join(l for l in OFFER_LINES if not l.startswith("a=candidate:"))


CHROME = ("candidate:842163049 1 udp 1677729535 1f4712db-ea17-4bcf-a596-105139dfd8bf.local 54321 typ host "
          "generation 0 ufrag sXPv network-cost 999")
SAFARI = "candidate:1 1 udp 2113937151 9b36eaac-bb2e-49bb-bb78-21c41c499900.local 54321 typ host generation 0"
LOCAL = "candidate:2 1 UDP 2122260223 abc123.local 54321 typ host"


# ---------------------------------------------------------------------------- scenario: run.sh (native), no accounts

def scenario_native(ctx):
    # -- controls: the existing live view keeps working
    mse = canon("mse", "avc1.640029,hvc1.1.6.L153.B0")
    got, res = ctx.send([mse], until=lambda r: REPLY in r["sent"])
    check("control: mse is forwarded", got == [("text", mse)], f"got={got!r} res={res!r}")
    if got != [("text", mse)]:
        check("control failed: the remaining checks would be meaningless, stopping", False)
        return
    check("control: go2rtc's answer reaches the browser", res["sent"] == [REPLY], res["sent"])
    conns = list(ctx.fake.connections)
    check("control: upstream is /api/ws?src=c1_sub on TCP with no Authorization (secret unset)",
          len(conns) == 1 and conns[0][0] == "src=c1_sub" and "authorization" not in conns[0][1], conns)
    ctx.forwarded("control: src=c1_main still works", canon("mse", "a"), [canon("mse", "a")], src="c1_main")

    # -- never the client's own text
    ctx.forwarded("re-serialised: odd spacing and key order come out as json.dumps",
                  '{  "value" : "avc1" ,  "type" : "mse"  }', [canon("mse", "avc1")])
    ctx.forwarded("re-serialised: JSON escapes are decoded, not passed through",
                  '{"type":"m\\u0073e","value":"av\\u0063\\u0031"}', [canon("mse", "avc1")])
    ctx.forwarded("re-serialised: a sole case-variant key pair is canonicalised to lowercase",
                  '{"Type":"mse","Value":"avc1"}', [canon("mse", "avc1")])
    ctx.forwarded("re-serialised: webrtc/offer with odd spacing comes out as json.dumps",
                  '{ "value" : "v=0\\r\\n" , "type" : "webrtc/offer" }', [canon("webrtc/offer", "v=0\r\n")])

    # -- shape violations: nothing forwarded (not even what follows) and 1008
    violations = [
        ("duplicate type/Type (go2rtc reads keys case-insensitively)", '{"type":"mse","Type":"webrtc/offer"}'),
        ("duplicate TYPE/type", '{"TYPE":"mse","type":"mse"}'),
        ("same-case duplicate type", '{"type":"mse","type":"webrtc/offer"}'),
        ("smuggled candidate behind a case variant",
         '{"type":"mse","value":"x","Type":"webrtc/candidate","Value":"%s"}' % host("203.0.113.7")),
        ("duplicate value/Value", '{"type":"mse","value":"x","Value":"y"}'),
        ("same-case duplicate value", '{"type":"mse","value":"x","value":"y"}'),
        ("extra key src", '{"type":"mse","value":"x","src":"rtsp://192.0.2.1/x"}'),
        ("value is a number", '{"type":"mse","value":123}'),
        ("value is an object", '{"type":"webrtc","value":{"type":"offer","sdp":"v=0"}}'),
        ("value is null", '{"type":"mse","value":null}'),
        ("value is a list", '{"type":"mse","value":[]}'),
        ("type is not a string", '{"type":1,"value":"x"}'),
        ("no type key", '{"value":"x"}'),
        ("empty object", "{}"),
        ("JSON array", '[{"type":"mse","value":"x"}]'),
        ("JSON string", '"mse"'),
        ("not JSON", "not valid json {{{"),
        ("deeply nested JSON", "[" * 30000 + "]" * 30000),
    ]
    for label, raw in violations:
        ctx.closed_1008(f"1008, nothing forwarded: {label}", raw)

    # -- types outside mse / webrtc/offer / webrtc/candidate
    for t in ("mjpeg", "hls", "mp4", "webrtc/answer", "streams"):
        ctx.dropped(f"dropped, socket open: type {t}", canon(t, "x"))
    ctx.dropped("dropped, socket open: binary message", b'{"type":"webrtc/candidate","value":"x"}')

    # -- offers
    ctx.forwarded("offer: every a=candidate line stripped, all other lines byte-identical (CRLF)",
                  canon("webrtc/offer", offer()), [canon("webrtc/offer", stripped())])
    ctx.forwarded("offer: stripped with LF line endings too",
                  canon("webrtc/offer", offer("\n")), [canon("webrtc/offer", stripped("\n"))])
    ctx.forwarded("offer: one without candidates arrives unchanged",
                  canon("webrtc/offer", stripped()), [canon("webrtc/offer", stripped())])

    # -- candidates, browser at PEER
    for label, cand in [("peer IP, UDP host", host(PEER)),
                        ("peer IP with browser extension tokens", host(PEER, " generation 0 ufrag sXPv")),
                        ("mDNS .local", LOCAL),
                        ("Chrome's .local form", CHROME),
                        ("Safari's .local form", SAFARI)]:
        ctx.forwarded(f"candidate forwarded: {label}", canon("webrtc/candidate", cand),
                      [canon("webrtc/candidate", cand)])
    srflx = f"raddr {PEER} rport 54321"
    for label, cand in [("another LAN address", host("192.168.1.77")),
                        ("public address", host("203.0.113.7")),
                        ("loopback", host("127.0.0.1")),
                        ("0.0.0.0", host("0.0.0.0")),
                        ("::", host("::")),
                        ("a DNS hostname", host("evil.example.com")),
                        (".local only as an inner label", host("abc.local.example.com")),
                        ("typ srflx", f"candidate:8 1 UDP 1686052607 {PEER} 54321 typ srflx {srflx}"),
                        ("typ relay naming a third party", f"candidate:9 1 UDP 41885439 203.0.113.7 54321 typ relay {srflx}"),
                        ("typ prflx", f"candidate:10 1 UDP 1853824767 {PEER} 54321 typ prflx {srflx}"),
                        ("typ srflx with a .local name", f"candidate:8 1 UDP 1 abc.local 54321 typ srflx {srflx}"),
                        ("TCP, peer IP", f"candidate:11 1 TCP 1518280447 {PEER} 9 typ host tcptype active"),
                        ("unparsable", "not a candidate line")]:
        ctx.dropped(f"candidate dropped: {label}", canon("webrtc/candidate", cand))

    # the browser's end-of-candidates marker names no address: it must never cost the viewer the socket
    empty = canon("webrtc/candidate", "")
    got, arrived, res = ctx.through([empty])
    check("end-of-candidates (empty value) keeps the socket open", arrived and res["close_code"] != 1008
          and got in ([], [("text", empty)]), f"got={got!r} close={res['close_code']}")

    # -- loopback browser (the user on the server itself)
    ctx.forwarded("loopback browser: .local candidate forwarded", canon("webrtc/candidate", LOCAL),
                  [canon("webrtc/candidate", LOCAL)], peer="127.0.0.1")
    ctx.dropped("loopback browser: 127.0.0.1 candidate still dropped",
                canon("webrtc/candidate", host("127.0.0.1")), peer="127.0.0.1")
    ctx.dropped("loopback browser: a LAN address that is not the peer is dropped",
                canon("webrtc/candidate", host("192.168.1.77")), peer="127.0.0.1")

    # -- no forwarded-for logic
    xff = [("x-forwarded-for", "203.0.113.7"), ("x-real-ip", "203.0.113.7"), ("forwarded", "for=203.0.113.7")]
    ctx.dropped("X-Forwarded-For / X-Real-IP / Forwarded do not change the peer IP",
                canon("webrtc/candidate", host("203.0.113.7")), headers=xff)

    # -- one whole web live-view exchange on one socket
    msgs = [mse, canon("webrtc/offer", offer()), canon("webrtc/candidate", CHROME),
            canon("webrtc/candidate", host("203.0.113.7")), canon("webrtc/candidate", host(PEER))]
    want = [("text", mse), ("text", canon("webrtc/offer", stripped())), ("text", canon("webrtc/candidate", CHROME)),
            ("text", canon("webrtc/candidate", host(PEER)))]
    got, arrived, res = ctx.through(msgs)
    check("whole exchange: mse, stripped offer and allowed candidates arrive in order, the third-party one does not",
          got == want and arrived and res["close_code"] != 1008, f"got={got!r}")


# ---------------------------------------------------------------------------- scenario: signed-in viewer

def scenario_accounts(ctx):
    import auth
    from fastapi.testclient import TestClient

    auth.create_user("ada", PW, "admin")
    auth.create_user("vic", PW, "viewer")
    c = TestClient(ctx.server.app)
    r = c.post("/api/auth/login", json={"username": "vic", "password": PW, "remember": False})
    tok = c.cookies.get("se_session")
    check("precondition: viewer signed in", r.status_code == 200 and bool(tok), r.status_code)
    h = [("cookie", f"se_session={tok}")]

    got, res = ctx.send([canon("mse", "avc1")], headers=[])
    check("control: signed out is refused 4401, nothing forwarded", got == [] and res["close_code"] == 4401, res)
    ctx.forwarded("viewer: mse works", canon("mse", "avc1"), [canon("mse", "avc1")], headers=h)
    ctx.forwarded("viewer: webrtc/offer works, candidates stripped",
                  canon("webrtc/offer", offer()), [canon("webrtc/offer", stripped())], headers=h)
    ctx.forwarded("viewer: .local candidate works", canon("webrtc/candidate", LOCAL),
                  [canon("webrtc/candidate", LOCAL)], headers=h)
    ctx.dropped("viewer cannot name a third-party address for go2rtc to contact",
                canon("webrtc/candidate", host("203.0.113.7")), headers=h)
    ctx.closed_1008("viewer: duplicate type/Type closes 1008", '{"type":"mse","Type":"webrtc/offer"}', headers=h)


# ---------------------------------------------------------------------------- scenario: Docker bridge

def scenario_docker(ctx):
    kw = {"peer": GATEWAY}
    ctx.forwarded("Docker: mse works", canon("mse", "avc1"), [canon("mse", "avc1")], **kw)
    ctx.forwarded("Docker: offer works, candidates stripped", canon("webrtc/offer", offer()),
                  [canon("webrtc/offer", stripped())], **kw)
    for label, cand in [(".local (what a LAN phone sends)", CHROME), ("the peer (gateway) IP", host(GATEWAY))]:
        ctx.forwarded(f"Docker: candidate forwarded: {label}", canon("webrtc/candidate", cand),
                      [canon("webrtc/candidate", cand)], **kw)
    for label, cand in [("a LAN address that is not the peer", host(PEER)),
                        ("another address on the bridge", host("172.17.0.2")),
                        ("public address", host("203.0.113.7"))]:
        ctx.dropped(f"Docker: candidate dropped: {label}", canon("webrtc/candidate", cand), **kw)
    ctx.dropped("Docker: X-Forwarded-For is not trusted to widen the rule", canon("webrtc/candidate", host(PEER)),
                headers=[("x-forwarded-for", PEER)], **kw)


SCENARIOS = {"native": (scenario_native, {}),
             "accounts": (scenario_accounts, {}),
             "docker": (scenario_docker, {"SENTINEL_DOCKER": "1"})}


def child(mode):
    sys.path.insert(0, str(APP))
    fake = FakeGo2rtc()
    fake.start()
    try:
        SCENARIOS[mode][0](Ctx(setup(fake), fake))
    finally:
        fake.stop()


def main():
    if len(sys.argv) == 3 and sys.argv[1] == "--child":
        child(sys.argv[2])
        sys.exit(0 if all(PASS) else 1)

    for mode, (_fn, extra) in SCENARIOS.items():
        with tempfile.TemporaryDirectory(prefix=f"se-u102-{mode}-") as td:
            env = {k: v for k, v in os.environ.items() if not k.startswith("SENTINEL_")}
            env.update(extra, SENTINEL_DATA=td, PYTHONDONTWRITEBYTECODE="1")
            r = subprocess.run([sys.executable, str(HERE), "--child", mode], capture_output=True, text=True,
                               env=env, cwd=str(ROOT), timeout=240)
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
