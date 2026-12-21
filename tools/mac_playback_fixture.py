"""Playback fixture for the macOS app's Swift tests (U-03, AC-401): the REAL `server.app` (so the real
`playback_ws`, `_ws_admit`, auth middleware, recorder_guard and app-secret gate) on 127.0.0.1, with `hikrelay.RtspClient`
replaced by a scripted fake recorder (the pattern of tools/test_playback_feed.py), go2rtc and the recorder-facing
background service stubbed out. No recorder, no footage, scratch SENTINEL_DATA only (never the repo `data/`).

    .venv/bin/python3 tools/mac_playback_fixture.py --mode {no-accounts,accounts,blocked,uncalibrated}
                       [--port N] [--cookies-out FILE] [--secret S] [--data-dir DIR]
    .venv/bin/python3 tools/mac_playback_fixture.py --self-test

The stdout / mode contract is pinned in the docstring of tools/test_mac_playback_fixture.py. Everything that is not
`DATA`, `KEYFRAME` or `READY` goes to stderr.
"""
import argparse
import base64
import hashlib
import json
import os
import secrets
import shutil
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
from datetime import datetime, timedelta, timezone

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
MARKER = ".sentinel-fixture"   # marks a directory as the fixture's own (AC-433)
MODES = ("no-accounts", "accounts", "blocked", "uncalibrated")

UTC = timezone.utc
TZ = timezone(timedelta(hours=5, minutes=30))   # the fake recorder's local time zone
FPS = 15
GOP_S = 2.0                # a short GOP so a session has frames after display_from, not only pre-roll
FRAMES = 60                # per session: finite on purpose, the feed then ends by itself (close 1000)
BIG_KEY = 250_000          # ch2's keyframes: a size the old 1 MiB URLSession default would not matter for, but 64 KiB reads would
A = time.time() - 30_000.123   # the fake recorder's RTP epoch (timebase a_const), constant for the whole run


def log(*a):
    print(*a, file=sys.stderr, flush=True)


_STDOUT = sys.stdout
sys.stdout = sys.stderr   # the backend's own prints (hwaccel, ...) must not reach the protocol channel


def out(line):
    print(line, file=_STDOUT, flush=True)


def big_nal(n):
    """Deterministic IDR NAL payload with no start code inside (the step 31 never yields two zero bytes in a row)."""
    return b"\x65" + bytes((i * 31 + 7) & 0xFF for i in range(n - 1))


# ------------------------------------------------------------------------------------------ the server, wired up
def build(args):
    """Import the real backend against the scratch data dir and install the fakes. Returns (server module, state)."""
    if args.secret:
        os.environ["SENTINEL_APP_SECRET"] = args.secret   # appsecret reads (and pops) it at import
    sys.path.insert(0, os.path.join(ROOT, "app"))
    import settings as cfg
    import auth
    import db
    import hikrelay
    import hwaccel
    import playback_session as psess
    import recorder_guard
    import timebase as tb

    conn = cfg.Connection(host="10.0.0.9", username="fixture", password="fixture-not-a-real-password")
    chans = [cfg.Channel(id="ch1", channel=1, name="One"), cfg.Channel(id="ch2", channel=2, name="Two")]
    cfg.save(cfg.Settings(connection=conn, channels=chans, display=cfg.Display(order=["ch1", "ch2"])))
    db.init()
    if args.mode != "uncalibrated":
        now = time.time()
        for ch in (1, 2):
            for k in range(-8, 9):   # every 6 h across 48 h: any start in [now - 6 h, now] has a nearby calibration
                m = now + k * 6 * 3600
                db.set_calibration(ch, A, 0.1, "osd_tick", datetime.fromtimestamp(m, UTC).isoformat())

    def rtp_for(t):
        return int(round((t - A) * tb.RTP_HZ)) % tb.WRAP

    def packet(seq, ts, nal):
        return struct.pack(">BBHII", 0x80, 96, seq & 0xFFFF, ts, 0x1234) + nal

    active = {}   # reader thread id -> its PlaybackReader, so the fake can end the feed the way a normal end does

    class FxReader(psess.PlaybackReader):
        def _play_loop(self):
            active[threading.get_ident()] = self
            return super()._play_loop()

    class Fake:
        """hikrelay.RtspClient stand-in: H.264 at FPS from the GOP keyframe before the requested time, FRAMES
        pictures, then the footage is exhausted. ch2 (channel 2) keyframes are BIG_KEY bytes."""

        def __init__(self, host, port, user, pw, path, timeout=10, guarded=True):
            self.codec, self.sdp, self.sock = "h264", "", None
            self.channel = 2 if "/201" in path else 1
            self.paused = False
            self._i = 0
            self._from = 0.0

        def _seek(self, rng):
            local = datetime.strptime(rng.split("=")[1].split("-")[0], "%Y%m%dT%H%M%SZ").replace(tzinfo=TZ)
            t = local.timestamp()
            self._from = t - (t % GOP_S)
            self._i = 0

        def open(self, play_range="", scale=None, idle_timeout=8):
            self._seek(play_range)
            return self

        def play(self, range_="", scale=None, keep=False):
            if not range_.startswith("npt=now"):
                self._seek(range_)
            self.paused = False
            return "RTSP/1.0 200 OK"

        def pause(self):
            self.paused = True
            return "RTSP/1.0 200 OK"

        def keepalive(self):
            return "RTSP/1.0 200 OK"

        def packets(self):
            seq = 0
            per_gop = int(GOP_S * FPS)
            reader = active.get(threading.get_ident())
            while self._i < FRAMES:
                while self.paused:
                    time.sleep(0.01)
                ts = rtp_for(self._from + self._i / FPS)
                if self._i % per_gop == 0:
                    idr = big_nal(BIG_KEY) if self.channel == 2 else b"\x65\x88\x84\x10"
                    for nal in (b"\x67\x42\xe0\x1e", b"\x68\xce\x3c\x80", idr):
                        seq += 1
                        yield packet(seq, ts, nal)
                else:
                    seq += 1
                    yield packet(seq, ts, b"\x41\x9a\x02")
                self._i += 1
                time.sleep(0.0005)
            # Footage exhausted. The reader never ends a queue by itself (a real recorder's end is an error note),
            # so mark the end as stop() does: the handler then closes normally (1000) with no message.
            if reader is not None:
                reader._put(None)
                while not reader._stop.is_set():
                    time.sleep(0.02)
            yield packet(seq + 1, rtp_for(self._from + self._i / FPS), b"\x41\x9a\x02")   # lets the loop see the stop

        def teardown(self):
            pass

        def close(self):
            pass

    hikrelay.RtspClient = Fake
    psess.PlaybackReader = FxReader
    hwaccel.current = lambda: ("libx264", None)   # no encoder probing

    import server
    import go2rtc  # noqa: F401  (server.Go2rtc is the name the lifespan uses)

    class NoGo2rtc:
        def __init__(self, *a, **k):
            pass

        def start(self):
            pass

        def stop(self):
            pass

    class NoPlaybackService:
        """Stands in for the recorder-facing PlaybackService: only the recorder's time zone is needed."""
        tz = TZ

        def __init__(self, *a, **k):
            pass

        def start(self):
            pass

        def stop(self):
            pass

    server.Go2rtc = NoGo2rtc
    server.PlaybackService = NoPlaybackService

    if args.mode == "accounts":
        pw = secrets.token_urlsafe(18)
        users = {r: auth.create_user(f"fixture-{r}", pw, r) for r in ("viewer", "operator")}
        cookies = {r: auth.create_session(u["id"], kind="browser", label="fixture") for r, u in users.items()}
        if args.cookies_out:
            fd = os.open(args.cookies_out, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            with os.fdopen(fd, "w") as f:
                json.dump(cookies, f)
    if args.mode == "blocked":
        c = server.current().connection
        recorder_guard.trip(recorder_guard.fingerprint(c.host, c.username, c.password), "fixture")

    # The advertised first keyframe of ch2: what the real handler would send, not what the fake was told to produce.
    r = FxReader(hikrelay.conn_of({"connection": server.current().connection.model_dump()}), 2,
                 hikrelay.playback_path(2, ""), A, datetime.fromtimestamp(time.time() - 3600, UTC).isoformat(), TZ, "1")
    keyframe = None
    if args.mode != "uncalibrated":
        r.start()
        deadline = time.time() + 20
        import queue
        while time.time() < deadline and keyframe is None:
            try:
                it = r.q.get(timeout=0.2)
            except queue.Empty:
                continue
            if psess.is_frame(it):
                keyframe = it.data
            elif it is None or it[0] == "error":
                break
        r.stop()
        r.thread.join(timeout=5)
    if keyframe is None:   # uncalibrated has no session to ask: build the same bytes by hand
        keyframe = b"".join(b"\x00\x00\x00\x01" + n for n in (b"\x67\x42\xe0\x1e", b"\x68\xce\x3c\x80", big_nal(BIG_KEY)))
    return server, keyframe


def serve(args):
    import uvicorn
    server, keyframe = build(args)
    sock = socket.socket()
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    sock.bind(("127.0.0.1", args.port))   # 127.0.0.1 only, never the LAN
    sock.listen(64)
    port = sock.getsockname()[1]
    srv = uvicorn.Server(uvicorn.Config(server.app, log_level="warning", ws_max_size=64 * 1024 * 1024))
    thread = threading.Thread(target=lambda: srv.run(sockets=[sock]), daemon=True)
    stop = threading.Event()
    signal.signal(signal.SIGTERM, lambda *_: stop.set())
    signal.signal(signal.SIGINT, lambda *_: stop.set())
    thread.start()
    deadline = time.time() + 30
    while not srv.started and thread.is_alive() and time.time() < deadline:
        time.sleep(0.02)
    if not srv.started:
        log("fixture: the server did not start")
        return 1
    out(f"KEYFRAME ch2 {len(keyframe)} {hashlib.sha256(keyframe).hexdigest()}")
    out(f"READY {port}")
    stop.wait()
    srv.should_exit = True
    thread.join(timeout=3)
    return 0


# ------------------------------------------------------------------------------------------ --self-test
def _ws_session(port, channel, start):
    s = socket.create_connection(("127.0.0.1", port), timeout=15)
    key = base64.b64encode(os.urandom(16)).decode()
    s.sendall((f"GET /api/playback/ws?channel={channel}&start={start}&speed=1 HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\n"
               f"Upgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: {key}\r\n"
               "Sec-WebSocket-Version: 13\r\n\r\n").encode())
    buf = b""
    while b"\r\n\r\n" not in buf:
        d = s.recv(4096)
        if not d:
            break
        buf += d
    head, _, rest = buf.partition(b"\r\n\r\n")
    res = {"status": int(head.split(b" ")[1]), "texts": [], "bins": [], "close": None}
    if res["status"] != 101:
        return res
    state = {"rest": rest}

    def need(n):
        while len(state["rest"]) < n:
            d = s.recv(65536)
            if not d:
                raise EOFError
            state["rest"] += d
        b, state["rest"] = state["rest"][:n], state["rest"][n:]
        return b

    try:
        while True:
            b0, b1 = need(2)
            n = b1 & 0x7F
            n = struct.unpack(">H", need(2))[0] if n == 126 else struct.unpack(">Q", need(8))[0] if n == 127 else n
            data = need(n)
            op = b0 & 0x0F
            if op == 1:
                res["texts"].append(json.loads(data))
            elif op == 2:
                res["bins"].append(data)
            elif op == 8:
                res["close"] = struct.unpack(">H", data[:2])[0] if len(data) >= 2 else None
                break
    except (EOFError, OSError):
        pass
    s.close()
    return res


def self_test():
    ok = []

    def check(name, cond, extra=""):
        ok.append(bool(cond))
        out(("PASS " if cond else "FAIL ") + name + (f"  [{extra}]" if extra else ""))

    p = subprocess.Popen([sys.executable, os.path.abspath(__file__), "--mode", "no-accounts"], stdout=subprocess.PIPE,
                         stderr=subprocess.DEVNULL, text=True)
    lines = []
    try:
        deadline = time.time() + 60
        while time.time() < deadline:
            line = p.stdout.readline()
            if not line:
                break
            lines.append(line.strip())
            if line.startswith("READY "):
                break
        check("READY printed", bool(lines) and lines[-1].startswith("READY "), lines)
        if lines and lines[-1].startswith("READY "):
            port = int(lines[-1].split()[1])
            kf = next((l.split() for l in lines if l.startswith("KEYFRAME ch2 ")), ["", "", "0", ""])
            iso = lambda t: datetime.fromtimestamp(t, UTC).strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3] + "Z"
            r = _ws_session(port, "ch2", iso(time.time() - 3600))
            check("session: playing first, frames, then close 1000",
                  r["status"] == 101 and r["texts"][:1] and r["texts"][0].get("type") == "playing" and len(r["bins"]) >= 3
                  and r["close"] == 1000, (r["status"], [t.get("type") for t in r["texts"]], len(r["bins"]), r["close"]))
            au = r["bins"][0][9:] if r["bins"] else b""
            check("first frame is a keyframe matching the KEYFRAME line",
                  r["bins"] and r["bins"][0][0] == 1 and len(au) == int(kf[2]) >= 250_000
                  and hashlib.sha256(au).hexdigest() == kf[3], (len(au), kf[2]))
            check("an unknown channel is refused with HTTP 403", _ws_session(port, "ch99", iso(time.time() - 3600))["status"] == 403)
    finally:
        p.terminate()
        try:
            p.wait(timeout=10)
        except subprocess.TimeoutExpired:
            p.kill()
    with tempfile.TemporaryDirectory(prefix="se-fixture-guard-") as tmp:   # AC-433
        foreign = os.path.join(tmp, "foreign")
        os.makedirs(foreign)
        open(os.path.join(foreign, "notes.txt"), "w").close()
        r = subprocess.run([sys.executable, os.path.abspath(__file__), "--mode", "no-accounts", "--data-dir", foreign],
                           capture_output=True, text=True, timeout=60)
        check("a non-empty --data-dir without the marker is refused and left untouched",
              r.returncode != 0 and "READY" not in r.stdout and os.listdir(foreign) == ["notes.txt"], (r.returncode, os.listdir(foreign)))
    out(f"{sum(ok)}/{len(ok)} passed")
    return 0 if ok and all(ok) else 1


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--mode", choices=MODES)
    ap.add_argument("--port", type=int, default=0)
    ap.add_argument("--cookies-out")
    ap.add_argument("--secret")
    ap.add_argument("--data-dir")
    ap.add_argument("--self-test", action="store_true")
    args = ap.parse_args()
    if args.self_test:
        sys.exit(self_test())
    if not args.mode:
        ap.error("--mode is required")
    made = None
    if args.data_dir:
        data = os.path.abspath(args.data_dir)
        if os.path.realpath(data) == os.path.realpath(os.path.join(ROOT, "data")):
            ap.error("refusing to use the repo data/ directory")
        # AC-433: never adopt a directory that is not the fixture's own (it would be filled with settings and a
        # database). Checked before anything is created or written.
        if os.path.exists(data) and not os.path.isdir(data):
            ap.error("--data-dir is not a directory")
        if os.path.isdir(data) and os.listdir(data) and not os.path.exists(os.path.join(data, MARKER)):
            print(f"mac_playback_fixture: refusing --data-dir: it is not empty and has no {MARKER} marker", file=sys.stderr)
            sys.exit(2)
        os.makedirs(data, exist_ok=True)
    else:
        data = made = tempfile.mkdtemp(prefix="se-mac-fixture-")
    open(os.path.join(data, MARKER), "a").close()
    os.environ["SENTINEL_DATA"] = data
    out(f"DATA {data}")
    rc = 1
    try:
        rc = serve(args)
    finally:
        if made:
            shutil.rmtree(made, ignore_errors=True)
        _STDOUT.flush()
        sys.stderr.flush()
    os._exit(rc)   # the playback reader's cut-off timers are non-daemon threads: don't wait for them


if __name__ == "__main__":
    main()
