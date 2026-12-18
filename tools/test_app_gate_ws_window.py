"""Replay-window edges and a viewer's review limits on /api/playback/ws (U-13; docs/mac/SPEC.md AC-009, W-001).

A viewer may open a playback socket only for a start inside the replay window (server._within_replay_window:
-30 s <= now - start... precisely  -30 <= age <= 120, age = now - start in seconds, both bounds inclusive; naive,
unparsable and empty starts are outside it); anything else needs operator (4403 for a viewer). Once admitted, a
viewer's "seek" is honoured only inside the window and its "speed" is ignored; an operator's are honoured;
"hold"/"resume" work for any role. Garbage JSON, non-objects, bad times and bad scales are ignored.

Time is frozen: the child swaps sys.modules["datetime"] for a shim whose datetime.now() is a fixed instant (the
function does `import datetime` locally), so the exact boundaries are observable and nothing is flaky.
PlaybackReader is a spy (no recorder, no ffmpeg); calibration, recorder time zone and the channel list are fakes;
users and sessions are created directly in a scratch SENTINEL_DATA. The window logic does not depend on the app
secret, so only the secret-unset configuration runs here (the secret gate is in test_app_gate_ws.py).

   .venv/bin/python3 tools/test_app_gate_ws_window.py
"""
import asyncio
import datetime
import json
import os
import subprocess
import sys
import tempfile
import threading
import types

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
PW = "correct horse battery"
# start = now + offset seconds (positive = in the future); age = -offset
STARTS = {"m119": -119, "m119_999": -119.999, "m120": -120, "m120_001": -120.001, "m121": -121, "p29": 29,
          "p29_5": 29.5, "p30": 30, "p30_001": 30.001, "p31": 31, "now": 0, "m10": -10}
EXTRA_STARTS = ["naive_m10", "garbage", "empty", "date_only", "bad_tz"]


def in_window(offset):
    age = -offset
    return -30 <= age <= 120


def fmt(t, z=True):
    return t.strftime("%Y-%m-%dT%H:%M:%S.%f") + ("Z" if z else "")


# ---------------------------------------------------------------------------------------------- child side

def child():
    appdir = os.environ.get("GATE_APP_DIR") or os.path.join(ROOT, "app")
    sys.path.insert(0, appdir)
    import appsecret
    import auth
    import auth_api
    import server

    server.db.init()
    real_dt = datetime
    T0 = real_dt.datetime.now(real_dt.timezone.utc).replace(microsecond=0)

    class FrozenDT(real_dt.datetime):
        @classmethod
        def now(cls, tz=None):
            return cls.fromtimestamp(T0.timestamp(), tz) if tz else cls.utcfromtimestamp(T0.timestamp())
    shim = types.ModuleType("datetime")
    shim.__dict__.update(vars(real_dt))
    shim.datetime = FrozenDT
    sys.modules["datetime"] = shim

    calls, made = [], []

    class Q:
        def __init__(self):
            self.release = threading.Event()

        def get(self):
            self.release.wait(10)
            return None

    class Spy:
        waiting_for_slot = False
        speed = "1"

        def __init__(self, *a, **k):
            made.append(a)
            self.q = Q()

        def start(self): pass
        def stop(self): self.q.release.set()
        def seek(self, t, scale): calls.append(("seek", t, scale))
        def set_speed(self, sp): calls.append(("speed", sp))
        def hold(self): calls.append(("hold",))
        def resume(self): calls.append(("resume",))

    server.psess.PlaybackReader = Spy
    ch = types.SimpleNamespace(id="c1", enabled=True, channel=1, playback_path=None)
    server.current = lambda: types.SimpleNamespace(
        channels=[ch], connection=types.SimpleNamespace(model_dump=lambda: {}))
    server.hikrelay.conn_of = lambda d: None
    server.hikrelay.playback_path = lambda *a: "p"
    server._recorder_blocked = lambda: False
    server.psess.calibration_for_time = lambda *a: 1.0
    server._dvr_tz = lambda: real_dt.timezone.utc

    users = {r: auth.create_user(n, PW, r) for n, r in (("alice", "admin"), ("bob", "operator"), ("vic", "viewer"))}
    tokens = {r: auth.create_session(users[r]["id"], ip="192.168.1.9") for r in ("viewer", "operator")}

    async def drive(query, role, msgs=()):
        calls.clear()
        made.clear()
        headers = [(b"host", b"127.0.0.1:8007"),
                   (b"cookie", ("%s=%s" % (auth_api.COOKIE, tokens[role])).encode())]
        scope = {"type": "websocket", "asgi": {"version": "3.0"}, "http_version": "1.1", "scheme": "ws",
                 "path": "/api/playback/ws", "raw_path": b"/api/playback/ws", "root_path": "",
                 "query_string": query.encode(), "headers": headers, "client": ("192.168.1.9", 50000),
                 "server": ("127.0.0.1", 8007), "subprotocols": []}
        sent, marks, queue = [], [], list(msgs)
        state = {"n": 0}

        async def receive():
            if state["n"] == 0:
                state["n"] = 1
                return {"type": "websocket.connect"}
            marks.append(len(calls))
            if queue:
                m = queue.pop(0)
                await asyncio.sleep(0.01)
                return {"type": "websocket.receive", "text": m}
            await asyncio.sleep(0.05)
            return {"type": "websocket.disconnect", "code": 1005}

        async def send(m):
            sent.append(m)
        try:
            await asyncio.wait_for(server.app(scope, receive, send), 8)
        except Exception as e:
            return {"o": "error:%s" % type(e).__name__}
        close = next((m for m in sent if m["type"] == "websocket.close"), None)
        accepted = any(m["type"] == "websocket.accept" for m in sent)
        if made:
            o = "reader"
        elif close:
            o = ("accepted+close:%s" if accepted else "refused:%s") % close.get("code", 1000)
        else:
            o = "other"
        return {"o": o, "calls": [list(c) for c in calls], "marks": marks}

    loop = asyncio.new_event_loop()
    obs = {"T0": T0.isoformat(), "start": {}, "msg": {}}
    starts = {k: fmt(T0 + real_dt.timedelta(seconds=v)) for k, v in STARTS.items()}
    starts["naive_m10"] = fmt(T0 - real_dt.timedelta(seconds=10), z=False)
    starts.update({"garbage": "notatime", "empty": "", "date_only": "2026-01-01", "bad_tz": "2026-01-01T00:00:00+99:99"})
    for role in ("viewer", "operator"):
        for k, s in starts.items():
            obs["start"]["%s/%s" % (role, k)] = loop.run_until_complete(
                drive("channel=c1&speed=1&start=" + s.replace("+", "%2B"), role))
    obs["msg"] = {role: loop.run_until_complete(drive("channel=c1&speed=1&start=" + starts["m10"], role, build_msgs(T0)))
                  for role in ("viewer", "operator")}
    print("GATE_OBS " + json.dumps({"enabled": appsecret.enabled(), "obs": obs}))


def build_msgs(T0):
    """(label, raw text) pairs, in order; only the texts are sent."""
    def at(sec, z=True):
        return fmt(T0 + datetime.timedelta(seconds=sec), z)
    return [m[1] for m in MSGS(at)]


def MSGS(at):
    j = json.dumps
    return [
        ("seek_far", j({"type": "seek", "t": at(-3600), "scale": "2"})),
        ("seek_near", j({"type": "seek", "t": at(-5)})),
        ("seek_near_scale4", j({"type": "seek", "t": at(-5), "scale": 4})),
        ("seek_near_scale_bogus", j({"type": "seek", "t": at(-5), "scale": "bogus"})),
        ("seek_m120", j({"type": "seek", "t": at(-120)})),
        ("seek_m120_001", j({"type": "seek", "t": at(-120.001)})),
        ("seek_p30", j({"type": "seek", "t": at(30)})),
        ("seek_p30_001", j({"type": "seek", "t": at(30.001)})),
        ("seek_naive_near", j({"type": "seek", "t": at(-5, z=False)})),
        ("seek_garbage", j({"type": "seek", "t": "notatime"})),
        ("seek_missing_t", j({"type": "seek"})),
        ("speed_2", j({"type": "speed", "scale": "2"})),
        ("speed_bogus", j({"type": "speed", "scale": "3"})),
        ("speed_missing", j({"type": "speed"})),
        ("hold", j({"type": "hold"})),
        ("resume", j({"type": "resume"})),
        ("not_json", "{{{"),
        ("array", "[1, 2]"),
        ("unknown_type", j({"type": "frobnicate"})),
    ]


# ---------------------------------------------------------------------------------------------- parent side

PASS = []


def check(name, ok, extra=""):
    PASS.append(bool(ok))
    print(("PASS " if ok else "FAIL ") + name + (f"  [{extra}]" if extra else ""))


def iso(T0, sec):
    return (T0 + datetime.timedelta(seconds=sec)).isoformat()


def expected_calls(T0, role):
    """Per message label -> the reader calls the handler must make (current behaviour)."""
    review = role == "operator"
    exp = {}
    for label, sec in (("seek_far", -3600), ("seek_near", -5), ("seek_near_scale4", -5), ("seek_near_scale_bogus", -5),
                       ("seek_m120", -120), ("seek_m120_001", -120.001), ("seek_p30", 30), ("seek_p30_001", 30.001),
                       ("seek_naive_near", -5)):
        scale = {"seek_far": "2", "seek_near_scale4": "4"}.get(label)
        ok = review or in_window(sec)
        exp[label] = [["seek", iso(T0, sec), scale]] if ok else []
    for label in ("seek_garbage", "seek_missing_t", "speed_bogus", "speed_missing", "not_json", "array", "unknown_type"):
        exp[label] = []
    exp["speed_2"] = [["speed", "2"]] if review else []
    exp["hold"] = [["hold"]]
    exp["resume"] = [["resume"]]
    return exp


def main():
    if "--child" in sys.argv:
        return child()
    data = tempfile.mkdtemp(prefix="se-app-gate-win-")
    env = {k: v for k, v in os.environ.items() if k not in ("SENTINEL_APP_SECRET", "SENTINEL_APP_MODE")}
    env["SENTINEL_DATA"] = data
    p = subprocess.run([sys.executable, os.path.abspath(__file__), "--child"], cwd=ROOT, env=env,
                       capture_output=True, text=True, timeout=300)
    line = next((l for l in p.stdout.splitlines() if l.startswith("GATE_OBS ")), None)
    check("child ran", line is not None and p.returncode == 0, (p.stderr or "")[-400:])
    if not line:
        print(f"\n{sum(PASS)}/{len(PASS)} passed")
        sys.exit(1)
    r = json.loads(line[9:])
    obs = r["obs"]
    T0 = datetime.datetime.fromisoformat(obs["T0"])
    for role in ("viewer", "operator"):
        for k, off in STARTS.items():
            got = obs["start"]["%s/%s" % (role, k)]["o"]
            want = "reader" if (role == "operator" or in_window(off)) else "accepted+close:4403"
            check(f"{role} start {k} ({off:+g} s): {want}", got == want, got)
        for k in EXTRA_STARTS:
            got = obs["start"]["%s/%s" % (role, k)]["o"]
            if role == "viewer":
                want = "accepted+close:4403"            # never inside the window
            elif k in ("garbage", "empty", "date_only", "bad_tz"):
                want = "accepted+close:1008" if k != "date_only" else "reader"
            else:
                want = "reader"                         # a naive time is taken as UTC
            check(f"{role} start {k}: {want}", got == want, got)
    labels = [m[0] for m in MSGS(lambda s, z=True: "")]
    for role in ("viewer", "operator"):
        m = obs["msg"][role]
        check(f"{role} in-window connect admitted for the message run", m["o"] == "reader", m["o"])
        marks = m["marks"][1:] if len(m["marks"]) > len(labels) else m["marks"]
        # marks[i] = number of calls before message i is read; the final mark follows the last message
        marks = m["marks"]
        check(f"{role} one mark per message plus the final one", len(marks) == len(labels) + 1, len(marks))
        exp = expected_calls(T0, role)
        for i, label in enumerate(labels):
            lo, hi = marks[i], marks[i + 1] if i + 1 < len(marks) else len(m["calls"])
            got = m["calls"][lo:hi]
            check(f"{role} {label}: {exp[label]}", got == exp[label], got)


    print(f"\n{sum(PASS)}/{len(PASS)} passed")
    sys.exit(0 if all(PASS) else 1)


if __name__ == "__main__":
    main()
