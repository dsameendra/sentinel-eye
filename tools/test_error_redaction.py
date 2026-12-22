"""Error messages never give a viewer or operator a channel path override, the recorder's address or its credentials
(U-84b, the error-message side of U-84 / docs/mac/PARITY.md B-009).

Surfaces: `error` frames go2rtc sends over WS /ws (the web player matches the leading `mse:` / `webrtc/offer:`, so
that stays and only the rest is replaced), `error` messages on WS /api/playback/ws, the 503 body of the event
thumbnail and the `error` of an export job. Admins, and an install with sign-in off, keep the detail: it is how the
recorder gets fixed. Messages the app wrote itself and that name nothing (recorder lockout, "can't play this many
cameras this fast", "playback sessions are all in use") still reach everyone.

Each mode runs `import server` in a child interpreter with its own scratch SENTINEL_DATA. The "recorder" is a fake
on localhost and go2rtc a fake WebSocket server; nothing here touches data/, a real go2rtc or a real recorder.

Every "no leak" check has a twin that shows an admin still getting the canary from the same fault, so a fault that
never happened cannot pass.

   pip install -r requirements-dev.txt
   .venv/bin/python3 tools/test_error_redaction.py
"""
import asyncio
import datetime
import json
import os
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse
from pathlib import Path

from websockets.asyncio.server import serve as ws_tcp_serve
from websockets.datastructures import Headers
from websockets.http11 import Response

HERE = Path(__file__).resolve()
ROOT = HERE.parent.parent
APP = ROOT / "app"

PW = "correct horse battery"
LAN = "192.168.1.50"
USER, DVR_PW, KEY = "canaryuser", "CANARYPW", "CANARYKEY"
SUB = "/SUBDIRX/102?token=CANARYSUB"
MAIN = "/MAINDIRX/101?token=CANARYMAIN"
PLAYBACK = "/PBDIRX/101?token=CANARYPB"
SECRETS = ("CANARYSUB", "CANARYMAIN", "CANARYPB", "SUBDIRX", "MAINDIRX", "PBDIRX", USER, DVR_PW, KEY)

# what the app already says today; each names nothing about the install
BANDWIDTH = "can't play this many cameras this fast"
BUSY = "playback sessions are all in use"

PASS = []


def check(name, ok, extra=""):
    PASS.append(bool(ok))
    extra = " ".join(str(extra).split())[:260]
    print(("PASS " if ok else "FAIL ") + name + (f"  [{extra}]" if extra and not ok else ""), flush=True)


def leaked(text, *more):
    return [s for s in (*SECRETS, *more) if s and s in text]


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


# ---------------------------------------------------------------------------- fake recorder (RTSP)

SDP = (b"v=0\r\no=- 1 1 IN IP4 127.0.0.1\r\ns=x\r\nt=0 0\r\nm=video 0 RTP/AVP 96\r\n"
       b"a=rtpmap:96 H265/90000\r\na=control:trackID=1\r\n")


class Recorder:
    """mode: notfound (404), reject (401 even with credentials), bandwidth (accepts, then 453 on PLAY)."""

    def __init__(self):
        self.mode = "notfound"
        self.sock = socket.socket()
        self.sock.bind(("127.0.0.1", 0))
        self.sock.listen(32)
        self.port = self.sock.getsockname()[1]
        threading.Thread(target=self._serve, daemon=True).start()

    def _serve(self):
        while True:
            c, _ = self.sock.accept()
            threading.Thread(target=self._client, args=(c,), daemon=True).start()

    def _client(self, c):
        buf = b""
        try:
            while True:
                d = c.recv(4096)
                if not d:
                    return
                buf += d
                while b"\r\n\r\n" in buf:
                    head, buf = buf.split(b"\r\n\r\n", 1)
                    if b"RTSP/1.0" in head:
                        self._reply(c, head)
        except OSError:
            pass
        finally:
            c.close()

    def _reply(self, c, head):
        verb = head.split(b" ")[0]
        seq = head.split(b"CSeq: ")[1].split(b"\r\n")[0]
        status, extra, body = b"200 OK", b"", b""
        if self.mode == "notfound":
            status = b"404 Not Found"
        elif self.mode == "reject":
            status = b"401 Unauthorized"
            extra = b'WWW-Authenticate: Digest realm="DVR", nonce="abc123"\r\n'
        elif verb == b"DESCRIBE":
            extra, body = b"Content-Type: application/sdp\r\n", SDP
        elif verb == b"SETUP":
            extra = b"Session: 1234;timeout=60\r\nTransport: RTP/AVP/TCP;unicast;interleaved=0-1\r\n"
        elif verb == b"PLAY":
            status = b"453 Not Enough Bandwidth"
        c.sendall(b"RTSP/1.0 " + status + b"\r\nCSeq: " + seq + b"\r\n" + extra
                  + b"Content-Length: %d\r\n\r\n" % len(body) + body)


# ---------------------------------------------------------------------------- fake go2rtc

class FakeGo2rtc:
    def __init__(self):
        self.replies = []      # frames sent back for each client message
        self.port = None
        self._ready = threading.Event()

    async def _process_request(self, connection, request):
        if urllib.parse.urlsplit(request.path).path == "/api/ws":
            return None
        return Response(404, "Not Found", Headers([("Content-Type", "text/plain")]), b"not found")

    async def _handler(self, ws):
        async for _ in ws:
            for frame in self.replies:
                await ws.send(frame)

    async def _run(self):
        async with ws_tcp_serve(self._handler, "127.0.0.1", 0, process_request=self._process_request) as srv:
            self.port = srv.sockets[0].getsockname()[1]
            self._ready.set()
            await asyncio.Event().wait()

    def start(self):
        threading.Thread(target=lambda: asyncio.run(self._run()), daemon=True).start()
        if not self._ready.wait(5):
            raise RuntimeError("fake go2rtc did not start")


# ---------------------------------------------------------------------------- the app

class Ctx:
    """server.app plus the callers: `open` (sign-in off), then admin / operator / viewer / bypass."""

    def __init__(self, rtsp_port, host):
        import settings as cfg

        cfg.save(cfg.Settings(
            connection=cfg.Connection(host=host, rtsp_port=rtsp_port, http_port=free_port(), username=USER,
                                      password=DVR_PW, encrypted=False, key=KEY),
            channels=[cfg.Channel(id="c1", channel=1, sub_path=SUB, main_path=MAIN, playback_path=PLAYBACK)]))
        import auth
        import playback_session as psess
        import recorder_guard
        import server
        from fastapi.testclient import TestClient

        self.auth, self.server, self.psess, self.guard = auth, server, psess, recorder_guard
        self.client_class = TestClient
        server.db.init()
        server._dvr_tz = lambda: datetime.timezone.utc
        psess.calibration_for_time = lambda ch, t: 0.0
        self.loop = asyncio.new_event_loop()
        self.now = datetime.datetime.now(datetime.timezone.utc).replace(microsecond=0)
        self.who = {"open": (self.client(), "127.0.0.1", [])}
        self._events = 0

    def client(self, ip="127.0.0.1"):
        return self.client_class(self.server.app, client=(ip, 50000), raise_server_exceptions=False)

    def accounts(self):
        for name, role in (("ada", "admin"), ("opal", "operator"), ("vic", "viewer")):
            self.auth.create_user(name, PW, role)
            c = self.client()
            r = c.post("/api/auth/login", json={"username": name, "password": PW, "remember": False})
            check(f"precondition: {role} signed in", r.status_code == 200, r.status_code)
            self.who[role] = (c, "127.0.0.1", [("cookie", f"se_session={c.cookies.get('se_session')}")])

    def bypass(self, role):
        self.auth.set_config({"bypass_cidrs": ["192.168.1.0/24"], "bypass_role": role})
        c = self.client(LAN)
        check(f"precondition: the trusted-network peer is a {role}", c.get("/api/auth/me").json().get("role") == role)
        self.who["bypass " + role] = (c, LAN, [])

    def ws(self, who, path, query, msgs=(), until=lambda sent: False, limit=8.0):
        """Raw ASGI, so the peer can be chosen and every wait is bounded. Returns (text frames, close code)."""
        _, peer, headers = self.who[who]
        return self.loop.run_until_complete(self._ws(path, query, list(msgs), peer, headers, until, limit))

    async def _ws(self, path, query, msgs, peer, headers, until, limit):
        scope = {
            "type": "websocket", "asgi": {"version": "3.0"}, "http_version": "1.1", "scheme": "ws",
            "path": path, "raw_path": path.encode(), "root_path": "", "query_string": query.encode("ascii"),
            "headers": [(k.encode("latin-1"), v.encode("latin-1")) for k, v in headers],
            "client": (peer, 54321), "server": ("127.0.0.1", 8007), "subprotocols": [],
        }
        queue = [{"type": "websocket.connect"}] + [{"type": "websocket.receive", "text": m} for m in msgs]
        sent, close = [], [None]
        loop = asyncio.get_running_loop()
        end = loop.time() + limit

        async def receive():
            if queue:
                return queue.pop(0)
            while loop.time() < end and not until(sent) and close[0] is None:
                await asyncio.sleep(0.01)
            return {"type": "websocket.disconnect", "code": 1000}

        async def send(ev):
            if ev["type"] == "websocket.close":
                close[0] = ev.get("code", 1000)
            elif ev["type"] == "websocket.send" and ev.get("text") is not None:
                sent.append(ev["text"])

        try:
            await asyncio.wait_for(self.server.app(scope, receive, send), limit + 5)
        except asyncio.TimeoutError:
            pass
        except Exception as exc:
            sent.append(json.dumps({"type": "harness", "message": f"{type(exc).__name__}: {exc}"}))
        return sent, close[0]

    # -- the three recorder-backed surfaces

    def playback(self, who, limit=15.0):
        # seconds ago, and taken per call: a viewer may only replay the last moments (instant replay)
        start = (datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(seconds=5)).strftime("%Y-%m-%dT%H:%M:%SZ")

        def errored(sent):
            return any(json.loads(m).get("type") == "error" for m in sent)

        sent, close = self.ws(who, "/api/playback/ws", f"channel=c1&start={start}", until=errored, limit=limit)
        errors = [m for m in map(json.loads, sent) if m.get("type") == "error"]
        message = str(errors[0].get("message") or "") if errors else ""
        return message, "\n".join(sent), f"sent={sent!r} close={close}"

    def thumbnail(self, who):
        self._events += 1     # a fresh event each time, well clear of the merge window
        at = (self.now - datetime.timedelta(hours=2 * self._events)).isoformat()
        self.server.db.upsert_event("dvr-log", 1, "motion", at, at)
        eid = self.server.db.one("SELECT id FROM events WHERE start_utc = ?", (at,))["id"]
        r = self.who[who][0].get(f"/api/timeline/events/{eid}/thumbnail")
        try:
            detail = str(r.json().get("detail") or "")
        except ValueError:
            detail = ""
        return r.status_code, detail, r.text

    def export(self, who, limit=60.0):
        """Start an export as `who` and wait for the job to fail. Returns the job id (None if it never started)."""
        c = self.who[who][0]
        body = {"channels": ["c1"], "start_utc": (self.now - datetime.timedelta(minutes=5)).isoformat(),
                "end_utc": (self.now - datetime.timedelta(minutes=4)).isoformat()}
        r = c.post("/api/export", json=body)
        if r.status_code != 200:
            check(f"{who}: export started", False, f"{r.status_code} {r.text}")
            return None
        jid = r.json()["job_id"]
        end = time.monotonic() + limit
        while time.monotonic() < end:
            state = c.get(f"/api/export/{jid}").json().get("state")
            if state in ("error", "done"):
                break
            time.sleep(0.2)
        check(f"{who}: the export job failed", state == "error", state)
        return jid

    def job(self, who, jid):
        """[(label, status, state, error, whole body)] for the job itself and its row in the list."""
        c = self.who[who][0]
        out = []
        r = c.get(f"/api/export/{jid}")
        j = r.json() if r.status_code == 200 else {}
        out.append(("GET /api/export/{id}", r.status_code, j.get("state"), str(j.get("error") or ""), r.text))
        r = c.get("/api/export")
        rows = r.json() if r.status_code == 200 else []
        j = next((x for x in rows if x.get("id") == jid), {})
        out.append(("GET /api/export", r.status_code, j.get("state"), str(j.get("error") or ""), r.text))
        return out


# ---------------------------------------------------------------------------- scenario: WS /ws

DETAILS = {
    "relay, path in the message": f"streams: exec/rtsp\nrelay stopped: Stream not found ({SUB})\n",
    "ffmpeg, address and path": ("streams: exec/rtsp\n[in#0 @ 0x0] method OPTIONS failed: 404 (Not Found)\n"
                                 f"Error opening input file rtsp://***@192.0.2.10:10554{MAIN}.\n"),
    "dial error, address only": "streams: dial tcp 192.0.2.10:10554: connect: connection refused",
    "URL with credentials": f"streams: wrong response on DESCRIBE rtsp://{USER}:{DVR_PW}@192.0.2.10:10554{PLAYBACK}",
    "relay, the key": f"streams: exec/rtsp\nrelay stopped: bad key {KEY} for user {USER}\n",
}
WS_HIDDEN = ("192.0.2.10", "10554")
OFFER = json.dumps({"type": "webrtc/offer", "value": "v=0\r\n"})
MSE = json.dumps({"type": "mse", "value": "avc1.640029"})
CLIENT = {"mse:": MSE, "webrtc/offer:": OFFER}


def frame(value, kind="error"):
    return json.dumps({"type": kind, "value": value})


def scenario_ws(fake):
    ctx = Ctx(10554, "192.0.2.10")
    import go2rtc as g2mod
    g2mod.API_PORT = ctx.server.API_PORT = fake.port
    g2mod.API = f"http://127.0.0.1:{fake.port}"
    ctx.server.state["go2rtc"] = g2mod.Go2rtc(ctx.server.current)

    def relay(who, frames, ask=MSE, src="c1_sub"):
        fake.replies = frames
        sent, close = ctx.ws(who, "/ws", f"src={src}", [ask], until=lambda s: len(s) >= len(frames), limit=5.0)
        return sent, close

    def value_of(sent):
        try:
            m = json.loads(sent[0])
            return m["value"] if len(sent) == 1 and m.get("type") == "error" else None
        except (ValueError, KeyError, IndexError):
            return None

    def keeps_detail(who):
        for label, detail in DETAILS.items():
            for prefix, ask in CLIENT.items():
                sent, _ = relay(who, [frame(f"{prefix} {detail}")], ask)
                v = value_of(sent) or ""
                check(f"/ws {who}: keeps the detail ({prefix} {label})",
                      v.startswith(prefix) and detail.strip() in v, f"sent={sent!r}")

    def redacted(who):
        for prefix, ask in CLIENT.items():
            seen = {}
            for label, detail in DETAILS.items():
                sent, close = relay(who, [frame(f"{prefix} {detail}")], ask)
                v = value_of(sent)
                all_text = "\n".join(sent)
                check(f"/ws {who}: nothing private in the error ({prefix} {label})",
                      bool(sent) and not leaked(all_text, *WS_HIDDEN),
                      f"leaked={leaked(all_text, *WS_HIDDEN)} sent={sent!r} close={close}")
                check(f"/ws {who}: still an error frame starting `{prefix}` with some text ({label})",
                      v is not None and v.startswith(prefix) and v[len(prefix):].strip() != "",
                      f"sent={sent!r} close={close}")
                seen[label] = v
            check(f"/ws {who}: the rest of `{prefix}` is generic: the same whatever go2rtc said",
                  None not in seen.values() and len(set(seen.values())) == 1, seen)

    def others(who):
        for src in ("c1_main", "c1_main_h264"):
            sent, _ = relay(who, [frame("mse: " + DETAILS["ffmpeg, address and path"])], src=src)
            check(f"/ws {who}: src={src} too", bool(sent) and not leaked("\n".join(sent), *WS_HIDDEN), sent)
        # nothing to keep: whether it is replaced or dropped is open, it just must not leak
        for label, value in (("no known prefix", DETAILS["URL with credentials"]),
                             ("prefix not at the start", "x mse: " + DETAILS["URL with credentials"]),
                             ("a safe message followed by a path",
                              f"mse: streams: exec/rtsp\nrelay stopped: {ctx.guard.MESSAGE} ({SUB})\n")):
            sent, _ = relay(who, [frame(value)])
            check(f"/ws {who}: no leak with {label}", not leaked("\n".join(sent), *WS_HIDDEN), sent)
        ok = [frame('video/mp4; codecs="avc1.640029"', "mse"), frame("v=0\r\n", "webrtc/answer")]
        sent, _ = relay(who, ok)
        check(f"/ws {who}: mse and webrtc/answer frames pass unchanged", sent == ok, sent)

    keeps_detail("open")
    ctx.accounts()
    keeps_detail("admin")
    for who in ("viewer", "operator"):
        redacted(who)
        others(who)
    ctx.bypass("viewer")
    redacted("bypass viewer")


# ---------------------------------------------------------------------------- scenario: playback WS, thumbnail, export

def scenario_faults(mode):
    recorder = Recorder()
    port = recorder.port if mode == "notfound" else free_port()      # closed: nothing listens there
    ctx = Ctx(port, "127.0.0.1")
    hidden = ("127.0.0.1", str(port))
    # what an admin must still be told about this fault
    detail = ("PBDIRX", "CANARYPB") if mode == "notfound" else hidden

    def keeps_detail(who):
        msg, _, extra = ctx.playback(who)
        check(f"[{mode}] playback ws, {who}: keeps the detail", all(d in msg for d in detail), extra)
        status, text, raw = ctx.thumbnail(who)
        check(f"[{mode}] thumbnail, {who}: 503 keeps the detail", status == 503 and all(d in text for d in detail),
              f"{status} {raw}")

    def private(text, body):
        return leaked(body) + [h for h in hidden if h in text]

    def playback_redacted(who):
        msg, everything, extra = ctx.playback(who)
        check(f"[{mode}] playback ws, {who}: an error with some text still arrives", msg.strip() != "", extra)
        check(f"[{mode}] playback ws, {who}: nothing private in it",
              bool(msg) and not private(msg, everything), f"{private(msg, everything)} {extra}")

    def thumbnail_redacted(who):
        status, text, raw = ctx.thumbnail(who)
        check(f"[{mode}] thumbnail, {who}: still a 503 with a detail", status == 503 and text.strip() != "",
              f"{status} {raw}")
        check(f"[{mode}] thumbnail, {who}: nothing private in the body",
              status == 503 and not private(text, raw), f"{private(text, raw)} {raw}")

    keeps_detail("open")
    jid = ctx.export("open")
    for label, status, _, error, body in ctx.job("open", jid):
        check(f"[{mode}] {label}, open: job error keeps the detail", all(d in error for d in detail), body)

    ctx.accounts()
    keeps_detail("admin")
    for who in ("viewer", "operator"):
        playback_redacted(who)
    thumbnail_redacted("operator")

    jid = ctx.export("operator")
    # admin first, then the others, then admin again: redaction belongs to the answer, not to the stored job
    def admin_sees(when):
        for label, status, _, error, body in ctx.job("admin", jid):
            check(f"[{mode}] {label}, admin {when}: job error keeps the detail",
                  all(d in error for d in detail), f"{status} {body}")

    def job_redacted(who, may_be_refused=False):
        for label, status, state, error, body in ctx.job(who, jid):
            if not may_be_refused:
                check(f"[{mode}] {label}, {who}: the job still says it failed, with some text",
                      state == "error" and error.strip() != "", f"{status} {body}")
            check(f"[{mode}] {label}, {who}: nothing private in it", not private(error, body),
                  f"{private(error, body)} {status} {body}")

    admin_sees("before")
    job_redacted("operator")
    job_redacted("viewer", may_be_refused=True)
    ctx.bypass("viewer")
    playback_redacted("bypass viewer")
    job_redacted("bypass viewer", may_be_refused=True)
    ctx.bypass("operator")
    thumbnail_redacted("bypass operator")
    job_redacted("bypass operator")
    admin_sees("afterwards")


# ---------------------------------------------------------------------------- scenario: the messages that must survive

def scenario_safe(_):
    recorder = Recorder()
    ctx = Ctx(recorder.port, "127.0.0.1")
    ctx.accounts()

    def passes(kind, sentence, surface, who, text, body, extra):
        check(f"{kind}: {surface}, {who} still gets the app's message", sentence in text, extra)
        check(f"{kind}: {surface}, {who}: and nothing private", not leaked(body), f"{leaked(body)} {extra}")

    def export_passes(kind, sentence):
        jid = ctx.export("operator")
        for label, status, _, error, body in ctx.job("operator", jid):
            passes(kind, sentence, label, "operator", error, body, f"{status} {body}")

    for mode, kind, sentence in (("reject", "lockout", ctx.guard.MESSAGE), ("bandwidth", "bandwidth", BANDWIDTH)):
        recorder.mode = mode
        for who in ("viewer", "operator"):
            ctx.guard.clear()
            msg, everything, extra = ctx.playback(who, limit=25.0)
            passes(kind, sentence, "playback ws", who, msg, everything, extra)
        ctx.guard.clear()
        status, text, raw = ctx.thumbnail("operator")
        passes(kind, sentence, "thumbnail 503", "operator", text if status == 503 else "", raw, f"{status} {raw}")
        ctx.guard.clear()
        export_passes(kind, sentence)

    # every recorder session taken: the request waits for one, then gives up
    recorder.mode = "notfound"
    ctx.guard.clear()
    held = [ctx.psess.pool.acquire(timeout=1) for _ in range(ctx.psess.pool.limit)]
    check("busy: precondition: all playback sessions are held", all(held), held)
    try:
        msg, everything, extra = ctx.playback("viewer", limit=60.0)
        passes("busy", BUSY, "playback ws", "viewer", msg, everything, extra)
        export_passes("busy", BUSY)
    finally:
        for ok in held:
            if ok:
                ctx.psess.pool.release()


# ---------------------------------------------------------------------------- runner

def child(mode):
    sys.path.insert(0, str(APP))
    if mode == "ws":
        fake = FakeGo2rtc()
        fake.start()
        scenario_ws(fake)
    elif mode == "safe":
        scenario_safe(mode)
    else:
        scenario_faults(mode)


def main():
    if len(sys.argv) == 3 and sys.argv[1] == "--child":
        child(sys.argv[2])
        sys.stdout.flush()
        os._exit(0 if all(PASS) else 1)     # reader and export threads must not hold the child open

    for mode in ("ws", "notfound", "closed", "safe"):
        with tempfile.TemporaryDirectory(prefix=f"se-u84b-{mode}-", ignore_cleanup_errors=True) as td:
            env = {k: v for k, v in os.environ.items() if not k.startswith("SENTINEL_")}
            env.update(SENTINEL_DATA=td, PYTHONDONTWRITEBYTECODE="1")
            try:
                r = subprocess.run([sys.executable, str(HERE), "--child", mode], capture_output=True, text=True,
                                   env=env, cwd=str(ROOT), timeout=400)
                rc, out, err = r.returncode, r.stdout, r.stderr
            except subprocess.TimeoutExpired as exc:
                rc, out, err = -1, (exc.stdout or b"").decode("utf-8", "replace"), "timed out"
        print(f"--- {mode}")
        lines = [l for l in out.splitlines() if l.startswith(("PASS ", "FAIL "))]
        for line in lines:
            PASS.append(line.startswith("PASS "))
            print(line)
        if not lines or (rc != 0 and all(l.startswith("PASS ") for l in lines)):
            check(f"{mode}: child ran to completion", False, f"rc={rc} {err[-600:]}")

    print(f"\n{sum(PASS)}/{len(PASS)} passed")
    sys.exit(0 if all(PASS) else 1)


if __name__ == "__main__":
    main()
