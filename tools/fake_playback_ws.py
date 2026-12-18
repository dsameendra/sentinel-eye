"""A fake /api/playback/ws for native-client tests (generalised from the playback spike's fake_ws.py; docs/mac/PLAN.md U-02).
Speaks the same protocol as app/server.py's playback_ws from synthetic footage, so a client can be built and tested without a
recorder. It reproduces what the real reader does that a client must cope with: a session starts at the keyframe BEFORE
the requested time (frames labelled with their true time; the request is `display_from`), the pre-roll is delivered at
the feed speed, delivery is bursty (0.5-1.5x of the feed speed, redrawn every second), `speed`/`hold`/`resume` are
acknowledged with {"type":"feed"} (speed refused when the sum of open sessions' speeds would pass the recorder's budget
of 16), a seek starts a new "segment", and the feed ends (socket closed) after the last frame. Optional faults: a first
connect refused before the handshake (what a close with 4409/4404 looks like to a non-browser client), a "queued"
notice, an "error" message.

    python3 tools/fake_playback_ws.py FOOTAGE_DIR [--port 8097] [--refuse-first N] [--queued S] [--error-channel ch3]
    python3 tools/fake_playback_ws.py --self-test     # builds tiny synthetic footage in a scratch dir, drives the server

FOOTAGE_DIR holds chN.json ({"codec", "frames": [[offset, length, key, label_utc_seconds], ...]}) and chN.annexb.
No authentication (the real server's cookie / bypass checks are out of scope), no real time zone, no network beyond
127.0.0.1. Needs the `websockets` package from requirements.txt.
"""
import argparse
import asyncio
import bisect
import datetime
import json
import random
import struct
import sys
from pathlib import Path
from urllib.parse import parse_qs, urlparse

from websockets.asyncio.server import serve
from websockets.exceptions import ConnectionClosed
from websockets.http11 import Response
from websockets.datastructures import Headers

NICE = ("0.125", "0.25", "0.5", "1", "2", "4", "8", "16")
BUDGET = 16.0


class Channel:
    def __init__(self, directory: Path, name: str):
        meta = json.loads((directory / f"{name}.json").read_text())
        self.name, self.codec = name, meta["codec"]
        self.blob = (directory / f"{name}.annexb").read_bytes()
        self.frames = meta["frames"]                       # [offset, length, key, label]
        self.labels = [f[3] for f in self.frames]
        self.keys = [i for i, f in enumerate(self.frames) if f[2]]

    def keyframe_before(self, t: float) -> int:
        """Index of the last keyframe labelled <= t; the first frame when t is before the footage (the recorder
        answers 200 OK and serves the next recording)."""
        k = bisect.bisect_right([self.labels[i] for i in self.keys], t) - 1
        return self.keys[max(k, 0)]

    def au(self, i: int) -> bytes:
        o, n = self.frames[i][0], self.frames[i][1]
        return self.blob[o:o + n]


class Server:
    def __init__(self, args):
        self.args = args
        d = Path(args.footage)
        self.ch = {p.stem: Channel(d, p.stem) for p in d.glob("ch*.json")}
        self.used = {}              # session id -> speed (the recorder's playback budget)
        self.refused_connects = 0
        self.next_id = 0
        self.log = open(args.log, "a") if args.log else None

    def say(self, *a):
        if self.log:
            print(*a, file=self.log, flush=True)

    def parse_start(self, s):
        try:
            dt = datetime.datetime.fromisoformat(s.replace("Z", "+00:00"))
        except (ValueError, AttributeError):
            return None
        return dt.timestamp() if dt.tzinfo else None

    async def process_request(self, connection, request):
        q = parse_qs(urlparse(request.path).query)
        ch = q.get("channel", [""])[0]
        if ch not in self.ch:   # real server: close(4404) before accept -> HTTP 403 to a non-browser client
            return Response(403, "Forbidden", Headers(), b"")
        if self.refused_connects < self.args.refuse_first:   # 4409 "not calibrated yet" looks the same
            self.refused_connects += 1
            return Response(403, "Forbidden", Headers(), b"")
        return None

    async def handler(self, ws):
        q = parse_qs(urlparse(ws.request.path).query)
        name = q["channel"][0]
        ch = self.ch[name]
        start = self.parse_start(q.get("start", [""])[0])
        speed = q.get("speed", ["1"])[0]
        if start is None or speed not in NICE:
            await ws.close(1008, "Invalid start time" if start is None else "Invalid speed")
            return
        sid = self.next_id = self.next_id + 1
        if name == self.args.error_channel:
            await ws.send(json.dumps({"type": "error", "message": "Synthetic recorder error"}))
            await ws.close()
            return
        if self.args.queued:
            await ws.send(json.dumps({"type": "queued", "busy": 4, "limit": 4}))
            await asyncio.sleep(self.args.queued)
        # The recorder allows 4 sessions and a speed budget of 16 in total (SessionPool): a new session waits up to
        # 25 s for room (telling the client with one "queued" note) — which is what happens when four panes seek at
        # once and the old sockets are still closing. Asked for more than 1x (a catch-up through the pre-roll), it
        # takes the fastest of the speeds up to it that fits.
        cand = [s for s in NICE if 1 <= float(s) <= float(speed)] if float(speed) > 1 else [speed]
        got, waited, told = None, 0.0, False
        while got is None and waited < 25:
            if len(self.used) < 4:
                got = next((s for s in reversed(cand) if sum(self.used.values()) + max(1.0, float(s)) <= BUDGET), None)
            if got is None:
                if not told:
                    await ws.send(json.dumps({"type": "queued", "busy": len(self.used), "limit": 4}))
                    told = True
                await asyncio.sleep(0.1)
                waited += 0.1
        if got is None:
            await ws.send(json.dumps({"type": "error", "message": "The recorder's playback sessions are all in use - try again shortly."}))
            await ws.close()
            return
        st = dict(scale=got, hold=False, seek=None, newscale=None, resume=asyncio.Event(), first=True)
        self.used[sid] = max(1.0, float(got))
        st["resume"].set()
        self.say(f"open {name} start={start:.3f} scale={got}")
        rng = random.Random(f"{name}-{sid}")
        recv = asyncio.create_task(self.reader(ws, st, name))
        try:
            await self.stream(ws, ch, st, start, rng, sid)
        except ConnectionClosed:
            pass
        finally:
            recv.cancel()
            self.used.pop(sid, None)
            self.say(f"close {name}")
        try:
            await ws.close()
        except Exception:
            pass

    async def reader(self, ws, st, name):
        try:
            async for m in ws:
                if isinstance(m, bytes):
                    continue
                try:
                    msg = json.loads(m)
                except ValueError:
                    continue
                if not isinstance(msg, dict):
                    continue
                t = msg.get("type")
                self.say(f"{name} <- {t} {msg.get('scale', '')}")
                if t == "seek":
                    s = self.parse_start(msg.get("t"))
                    if s is not None:
                        st["seek"] = s
                        if msg.get("scale") in NICE:
                            st["newscale"] = msg["scale"]
                        st["hold"] = False
                        st["resume"].set()
                elif t == "speed" and msg.get("scale") in NICE:
                    st["newscale"] = msg["scale"]
                    st["resume"].set()
                elif t == "hold":
                    st["hold"] = True
                elif t == "resume":
                    st["hold"] = False
                    st["resume"].set()
                    st["ack_resume"] = True
        except ConnectionClosed:
            pass
        finally:
            st["closed"] = True
            st["resume"].set()   # wake a held stream so it notices and frees its share of the budget

    def apply_speed(self, st, sid):
        """Mirror PlaybackReader._play_in_place: returns the ack to send (or None)."""
        want = st["newscale"]
        st["newscale"] = None
        if want is None or want == st["scale"]:
            return None
        others = sum(v for k, v in self.used.items() if k != sid)
        if others + max(1.0, float(want)) > BUDGET:
            return {"type": "feed", "scale": st["scale"], "hold": False, "refused": want}
        st["scale"] = want
        self.used[sid] = max(1.0, float(want))
        return {"type": "feed", "scale": want, "hold": False}

    async def stream(self, ws, ch, st, start, rng, sid):
        loop = asyncio.get_running_loop()
        first_segment = True
        while True:
            i = ch.keyframe_before(start)
            seg = {"codec": ch.codec, "time_source": "calibration", "approx": False, "display_from": start,
                   "first_utc": ch.labels[i], "bound_s": 0.5}
            extra = {"scale": st["scale"]} if first_segment else {}
            await ws.send(json.dumps({"type": "playing" if first_segment else "segment", **seg, **extra}))
            first_segment = False
            burst, burst_until = 1.0, 0.0
            due = loop.time()
            restart = False
            while i < len(ch.frames) and not restart:
                if st["seek"] is not None:
                    start, st["seek"] = st["seek"], None
                    if st["newscale"]:
                        self.apply_speed(st, sid)
                    restart = True
                    break
                if st["newscale"] is not None:
                    ack = self.apply_speed(st, sid)
                    if ack:
                        await ws.send(json.dumps(ack))
                    due = loop.time()
                if st["hold"]:
                    await ws.send(json.dumps({"type": "feed", "scale": st["scale"], "hold": True}))
                    while st["hold"] and st["seek"] is None and not st.get("closed"):
                        st["resume"].clear()
                        await st["resume"].wait()
                    if st.get("closed"):
                        return
                    if st.pop("ack_resume", False):
                        await ws.send(json.dumps({"type": "feed", "scale": st["scale"], "hold": False}))
                    due = loop.time()
                    continue
                now = loop.time()
                if now >= burst_until:
                    burst, burst_until = rng.uniform(0.5, 1.5), now + 1.0
                f = ch.frames[i]
                await ws.send(bytes([1 if f[2] else 0]) + struct.pack(">d", f[3]) + ch.au(i))
                i += 1
                if i < len(ch.frames):
                    due += (ch.labels[i] - ch.labels[i - 1]) / (float(st["scale"]) * burst)
                    while (delay := due - loop.time()) > 0:
                        await asyncio.sleep(min(delay, 0.02))   # short naps so a seek/speed/hold message acts promptly
                        if st["seek"] is not None or st["newscale"] is not None or st["hold"]:
                            break
            if restart:
                continue
            return   # footage exhausted: the feed ends, the socket closes (as the real handler does)


def make_footage(d: Path, n=40, fps=10.0, gop=10, base=1_700_000_000.0):
    """Tiny synthetic footage: channels ch1/ch2, n frames, a keyframe every `gop` frames, 8 bytes per frame."""
    d.mkdir(parents=True, exist_ok=True)
    for name in ("ch1", "ch2"):
        blob, frames = b"", []
        for i in range(n):
            au = struct.pack(">I", i) + b"\0\0\0\1"
            frames.append([len(blob), len(au), 1 if i % gop == 0 else 0, base + i / fps])
            blob += au
        (d / f"{name}.annexb").write_bytes(blob)
        (d / f"{name}.json").write_text(json.dumps({"codec": "h264", "frames": frames}))
    return base


async def self_test():
    import tempfile
    from websockets.asyncio.client import connect
    from websockets.exceptions import InvalidStatus
    results = []

    def check(name, ok):
        print(("PASS " if ok else "FAIL ") + name)
        results.append(bool(ok))

    with tempfile.TemporaryDirectory(prefix="fakews-") as td:
        base = make_footage(Path(td))
        ns = argparse.Namespace(footage=td, port=0, refuse_first=1, queued=0.0, error_channel="ch2", log="")
        s = Server(ns)
        async with serve(s.handler, "127.0.0.1", 0, process_request=s.process_request, max_size=None,
                         compression=None) as srv:
            port = srv.sockets[0].getsockname()[1]
            url = f"ws://127.0.0.1:{port}/api/playback/ws"
            iso = datetime.datetime.fromtimestamp(base + 1.5, datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%fZ")
            try:
                async with connect(f"{url}?channel=ch1&start={iso}&speed=16"):
                    check("first connect refused", False)
            except InvalidStatus as e:
                check("first connect refused before the handshake (403)", e.response.status_code == 403)
            async with connect(f"{url}?channel=ch1&start={iso}&speed=16") as ws:
                first = json.loads(await ws.recv())
                check("first message is playing with display_from", first.get("type") == "playing"
                      and abs(first["display_from"] - (base + 1.5)) < 1e-6)
                check("session starts at the keyframe before the request (pre-roll)", first["first_utc"] == base + 1.0)
                frames = []
                try:
                    async for m in ws:
                        if isinstance(m, bytes):
                            frames.append(m)
                except ConnectionClosed:
                    pass
                check("all frames delivered, feed then closes", len(frames) == 30)
                check("frame = flag byte + big-endian double label + payload",
                      frames and frames[0][0] == 1 and struct.unpack(">d", frames[0][1:9])[0] == base + 1.0)
            async with connect(f"{url}?channel=ch2&start={iso}") as ws:
                msg = json.loads(await ws.recv())
                check("error channel sends an error message", msg.get("type") == "error")
            try:
                async with connect(f"{url}?channel=nope&start={iso}"):
                    check("unknown channel refused", False)
            except InvalidStatus as e:
                check("unknown channel refused (403)", e.response.status_code == 403)
            async with connect(f"{url}?channel=ch1&start=garbage") as ws:
                try:
                    await ws.recv()
                except ConnectionClosed as e:
                    check("bad start closes 1008", e.rcvd is not None and e.rcvd.code == 1008)
    print(f"{sum(results)}/{len(results)} passed")
    sys.exit(0 if results and all(results) else 1)


async def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("footage", nargs="?")
    ap.add_argument("--self-test", action="store_true")
    ap.add_argument("--port", type=int, default=8097)
    ap.add_argument("--refuse-first", type=int, default=0)
    ap.add_argument("--queued", type=float, default=0.0)
    ap.add_argument("--error-channel", default="")
    ap.add_argument("--log", default="")
    a = ap.parse_args()
    if a.self_test:
        return await self_test()
    if not a.footage:
        ap.error("FOOTAGE_DIR is required (or use --self-test)")
    s = Server(a)
    async with serve(s.handler, "127.0.0.1", a.port, process_request=s.process_request, max_size=None, compression=None):
        print(f"fake playback ws on ws://127.0.0.1:{a.port}/api/playback/ws channels={sorted(s.ch)}", flush=True)
        await asyncio.Future()


if __name__ == "__main__":
    try:
        asyncio.run(main())
    except KeyboardInterrupt:
        sys.exit(0)
