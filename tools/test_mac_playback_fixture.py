"""U-03 / AC-401: the CLI, modes and READY protocol of tools/mac_playback_fixture.py, the fixture the Swift playback
client tests launch as a child process. The fixture runs the REAL `server.playback_ws` / `_ws_admit` with
`hikrelay.RtspClient` replaced by a scripted fake (pattern of tools/test_playback_feed.py). No recorder, no real
footage, scratch SENTINEL_DATA only.

   .venv/bin/python3 tools/test_mac_playback_fixture.py

Pinned contract (the implementer builds to this; the Swift tests rely on it):

  python3 tools/mac_playback_fixture.py --mode {no-accounts,accounts,blocked,uncalibrated}
                                        [--port N (default 0 = pick a free port)] [--cookies-out FILE]
                                        [--secret S] [--data-dir DIR]
  python3 tools/mac_playback_fixture.py --self-test     # exit 0, prints PASS/FAIL lines, no FAIL line

  * Binds 127.0.0.1 only. Uses a scratch SENTINEL_DATA (a fresh temp dir, or --data-dir), never the repo `data/`.
  * stdout, one item per line, flushed, in this order; each of these lines appears before READY:
        DATA <scratch data dir>                       (always)
        KEYFRAME ch2 <size> <sha256 hex>              (always; the AU bytes of ch2's FIRST binary frame, see below)
        READY <port>                                  (last; exactly this form; the server is accepting by then)
    Anything else the fixture prints must go to stderr.
  * Modes
      no-accounts   auth disabled: every client is admin.
      accounts      auth enabled with a viewer and an operator account. With --cookies-out FILE the fixture writes
                    {"viewer": "<se_session cookie value>", "operator": "<se_session cookie value>"} to FILE before
                    READY (the Swift tests send `Cookie: se_session=<value>` on the upgrade). No cookie = anonymous.
      blocked       as no-accounts, but the recorder lockout breaker is tripped (recorder_guard): the handler accepts,
                    sends {"type":"error",...} and closes.
      uncalibrated  as no-accounts, but no calibration/time zone is known: the handler closes BEFORE accept, so the
                    upgrade is refused with HTTP 403 (no WebSocket close code).
  * Channels: `ch1` and `ch2` are configured and enabled in the modes above. Any other id (`ch99`) is unknown: the
    handler refuses the upgrade (HTTP 403). A calibrated mode answers any start in [now - 6 h, now] (so a viewer's
    replay-window start of now - 15 s and an operator's now - 3600 s both play).
  * Footage: each session sends `playing` (JSON text) first, then binary frames [key u8][t float64 BE][Annex-B AU],
    a finite number of them (the first is a keyframe), and then ends by itself within 20 s with a normal close 1000
    and no message. ch2's first frame is a keyframe whose AU is at least 250 000 bytes: the KEYFRAME line gives its
    exact size and SHA-256 so "delivered intact" is checkable byte for byte.
  * `--secret S` turns the app-secret gate on (AC-009): an upgrade without the matching header is accepted and
    closed with 4401. (The header and the hello are U-92; only the "no header -> 4401" half is tested here.)
  * An unknown --mode or a missing --mode exits non-zero without printing READY. SIGTERM stops the fixture
    promptly (< 5 s) and cleanly.
"""
import base64
import hashlib
import json
import os
import select
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import time
from datetime import datetime, timezone

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
FIXTURE = os.path.join(ROOT, "tools", "mac_playback_fixture.py")
MODES = ("no-accounts", "accounts", "blocked", "uncalibrated")
PASS = []


def check(name, ok, extra=""):
    ok = bool(ok)
    PASS.append(ok)
    print(("PASS " if ok else "FAIL ") + name + (f"  [{extra}]" if extra else ""))


# ---------------------------------------------------------------- running the fixture
class Fx:
    """A launched fixture. `lines` holds every stdout line read up to READY (or until it died / timed out)."""

    def __init__(self, *args, timeout=40.0, script=None):
        self.args = list(args)
        self.lines = []
        self.port = None
        self.err = ""
        script = script or FIXTURE
        if not os.path.exists(script):
            self.p = None
            self.err = f"No such file: {script}"
            return
        self.p = subprocess.Popen([sys.executable, script, *args], cwd=ROOT, stdin=subprocess.DEVNULL,
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, bufsize=1)
        # Read the raw fd and split lines here. Never mix select() on the fd with readline() on p.stdout: the
        # buffered wrapper can swallow several lines in one read and strand READY where select() cannot see it
        # (logged change, docs/mac/FROZEN.md). Line timing and chunking no longer matter.
        fd = self.p.stdout.fileno()
        buf = b""
        done = False
        end = time.time() + timeout
        while not done and time.time() < end:
            r, _, _ = select.select([fd], [], [], 0.2)
            if r:
                chunk = os.read(fd, 65536)
                if not chunk:
                    break
                buf += chunk
                while b"\n" in buf:
                    raw, buf = buf.split(b"\n", 1)
                    line = raw.decode("utf-8", "replace").rstrip("\r")
                    self.lines.append(line)
                    if line.startswith("READY "):
                        parts = line.split(" ")
                        if len(parts) == 2 and parts[1].isdigit():
                            self.port = int(parts[1])
                        done = True
                        break
            elif self.p.poll() is not None:
                break

    @property
    def ready(self):
        return self.port is not None

    def line(self, prefix):
        return [l for l in self.lines if l.split(" ")[0] == prefix]

    def stop(self):
        if self.p is None:
            return None
        if self.p.poll() is None:
            self.p.send_signal(signal.SIGTERM)
        try:
            self.p.wait(timeout=5)
        except subprocess.TimeoutExpired:
            self.p.kill()
            self.p.wait()
            return "killed"
        try:
            self.err += self.p.stderr.read()
        except Exception:
            pass
        return self.p.returncode


# ---------------------------------------------------------------- a minimal WebSocket client (stdlib only)
def iso(t):
    return datetime.fromtimestamp(t, timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3] + "Z"


class Conn:
    """A socket plus the bytes read past the HTTP response head."""

    def __init__(self, sock, rest=b""):
        self.sock = sock
        self.rest = rest

    def settimeout(self, t):
        self.sock.settimeout(t)

    def recv(self, n):
        return self.sock.recv(n)

    def close(self):
        self.sock.close()


def ws_connect(port, path, cookie=None, timeout=15.0):
    """Returns (status, sock). status is the HTTP status of the upgrade (101 or e.g. 403)."""
    s = socket.create_connection(("127.0.0.1", port), timeout=timeout)
    key = base64.b64encode(os.urandom(16)).decode()
    req = (f"GET {path} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
           f"Sec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n")
    if cookie:
        req += f"Cookie: se_session={cookie}\r\n"
    s.sendall((req + "\r\n").encode())
    buf = b""
    while b"\r\n\r\n" not in buf:
        d = s.recv(4096)
        if not d:
            break
        buf += d
    head, _, rest = buf.partition(b"\r\n\r\n")
    status = int(head.split(b" ")[1]) if head.startswith(b"HTTP/") else 0
    return status, Conn(s, rest)


def _read(s, n):
    while len(s.rest) < n:
        d = s.recv(65536)
        if not d:
            raise EOFError
        s.rest += d
    out, s.rest = s.rest[:n], s.rest[n:]
    return out


def ws_frames(s, limit_s=30.0):
    """Yield ('text', str) / ('bin', bytes) / ('close', code or None); stops after close or EOF."""
    end = time.time() + limit_s
    s.settimeout(limit_s)
    while time.time() < end:
        try:
            b0, b1 = _read(s, 2)
            n = b1 & 0x7F
            if n == 126:
                n = struct.unpack(">H", _read(s, 2))[0]
            elif n == 127:
                n = struct.unpack(">Q", _read(s, 8))[0]
            data = _read(s, n)
        except (EOFError, ConnectionError, socket.timeout):
            yield ("close", None)
            return
        op = b0 & 0x0F
        if op == 1:
            yield ("text", data.decode())
        elif op == 2:
            yield ("bin", data)
        elif op == 8:
            yield ("close", struct.unpack(">H", data[:2])[0] if len(data) >= 2 else None)
            return
        # continuation (op 0) frames are not used by the server for these sizes; ping/pong ignored


def session(port, channel, start, speed="1", cookie=None, limit_s=30.0):
    """Open one playback socket and drain it. Returns dict(status, texts, bins, close)."""
    path = f"/api/playback/ws?channel={channel}&start={start}&speed={speed}"
    status, s = ws_connect(port, path, cookie)
    out = {"status": status, "texts": [], "bins": [], "close": "none"}
    if status == 101:
        for kind, v in ws_frames(s, limit_s):
            if kind == "text":
                out["texts"].append(json.loads(v))
            elif kind == "bin":
                out["bins"].append(v)
            else:
                out["close"] = v
    s.close()
    return out


def types(sess):
    return [t.get("type") for t in sess["texts"]]


# ---------------------------------------------------------------- checks
def check_cli():
    check("fixture file exists (tools/mac_playback_fixture.py)", os.path.exists(FIXTURE), FIXTURE)
    for args, label in (([], "no --mode"), (["--mode", "bogus"], "unknown --mode")):
        f = Fx(*args, timeout=15)
        rc = f.stop() if f.p else None
        check(f"{label}: exits non-zero and never prints READY",
              f.p is not None and not f.ready and rc not in (0, None, "killed"), f"{rc} {f.lines} {f.err[-200:]!r}")
    if os.path.exists(FIXTURE):
        try:
            r = subprocess.run([sys.executable, FIXTURE, "--self-test"], cwd=ROOT, capture_output=True,
                               text=True, timeout=120)
            out = r.stdout
            check("--self-test exits 0 with PASS lines and no FAIL line",
                  r.returncode == 0 and "PASS" in out and "FAIL" not in out, f"rc={r.returncode} {r.stderr[-200:]!r}")
        except subprocess.TimeoutExpired:
            check("--self-test finishes within 120 s", False)
    else:
        check("--self-test exits 0 with PASS lines and no FAIL line", False, "No such file")


def check_ready_protocol(mode, f):
    check(f"{mode}: READY <port> printed within the timeout", f.ready, f"{f.lines} {f.err[-300:]!r}")
    if not f.ready:
        return
    check(f"{mode}: READY is the last line before the server is used and has exactly two fields",
          f.lines[-1] == f"READY {f.port}" and f.port > 0, f.lines)
    d = f.line("DATA")
    check(f"{mode}: DATA <dir> precedes READY and is a scratch dir (not the repo data/)",
          len(d) == 1 and f.lines.index(d[0]) < len(f.lines) - 1 and os.path.isabs(d[0][5:])
          and os.path.realpath(d[0][5:]) != os.path.realpath(os.path.join(ROOT, "data"))
          and not os.path.realpath(d[0][5:]).startswith(os.path.realpath(os.path.join(ROOT, "data")) + os.sep),
          d)
    k = f.line("KEYFRAME")
    parts = k[0].split(" ") if k else []
    check(f"{mode}: KEYFRAME ch2 <size >= 250000> <sha256> precedes READY",
          len(k) == 1 and len(parts) == 4 and parts[1] == "ch2" and parts[2].isdigit() and int(parts[2]) >= 250000
          and len(parts[3]) == 64 and all(c in "0123456789abcdef" for c in parts[3]), k)
    try:
        s = socket.create_connection(("127.0.0.1", f.port), timeout=5)
        s.close()
        ok = True
    except OSError:
        ok = False
    check(f"{mode}: accepts connections on 127.0.0.1:<port> as soon as READY is printed", ok)
    lan = None
    try:
        lan = socket.gethostbyname(socket.gethostname())
    except OSError:
        pass
    if lan and not lan.startswith("127."):
        try:
            socket.create_connection((lan, f.port), timeout=2).close()
            refused = False
        except OSError:
            refused = True
        check(f"{mode}: not reachable on the LAN address {lan} (binds 127.0.0.1 only)", refused)
    else:
        print("SKIP no non-loopback host address to probe")


def normal_session(f, channel="ch1", start=None, **kw):
    return session(f.port, channel, iso(start if start is not None else time.time() - 3600), **kw)


def check_no_accounts(f):
    m = "no-accounts"
    s = normal_session(f)
    check(f"{m}: ch1 upgrade accepted, first message is `playing`, then binary frames",
          s["status"] == 101 and types(s)[:1] == ["playing"] and len(s["bins"]) >= 3,
          f"{s['status']} {types(s)} bins={len(s['bins'])}")
    check(f"{m}: the feed ends by itself with a normal close 1000 and nothing after it", s["close"] == 1000, s["close"])
    if s["bins"]:
        b0 = s["bins"][0]
        t = struct.unpack(">d", b0[1:9])[0]
        check(f"{m}: wire frame layout (byte 0 = 1 on the first frame, bytes 1-8 a finite BE float64, AU after)",
              b0[0] == 1 and t == t and abs(t) != float("inf") and len(b0) > 9, f"{b0[:1]!r} t={t}")
        check(f"{m}: every frame flag is 0 or 1", all(b[0] in (0, 1) for b in s["bins"]))
    seg = next((t for t in s["texts"] if t.get("type") == "playing"), {})
    check(f"{m}: playing carries the granted scale and display_from", seg.get("scale") == "1" and "display_from" in seg, seg)

    s = normal_session(f, channel="ch2")
    k = f.line("KEYFRAME")
    exp = k[0].split(" ") if k else ["", "", "0", ""]
    au = s["bins"][0][9:] if s["bins"] else b""
    check("no-accounts: ch2's first frame is a keyframe of the advertised size", s["bins"] and s["bins"][0][0] == 1
          and len(au) == int(exp[2]) >= 250000, f"{len(au)} vs {exp[2]}")
    check("no-accounts: ch2's first AU matches the advertised SHA-256 byte for byte",
          hashlib.sha256(au).hexdigest() == exp[3])

    s = session(f.port, "ch1", "not-a-time")
    check(f"{m}: bad start -> accepted then 1008", s["status"] == 101 and s["close"] == 1008, f"{s['status']} {s['close']}")
    s = session(f.port, "ch1", iso(time.time() - 3600), speed="3")
    check(f"{m}: bad speed -> accepted then 1008", s["status"] == 101 and s["close"] == 1008, f"{s['status']} {s['close']}")
    s = session(f.port, "ch99", iso(time.time() - 3600))
    check(f"{m}: unknown channel -> upgrade refused with HTTP 403 (no close code)", s["status"] == 403, s["status"])
    s = normal_session(f, start=time.time() - 15)
    check(f"{m}: a start inside the replay window plays too", s["status"] == 101 and types(s)[:1] == ["playing"], types(s))


def check_accounts(f, cookies_path):
    m = "accounts"
    try:
        ck = json.load(open(cookies_path))
    except (OSError, ValueError) as e:
        ck = {}
        check(f"{m}: --cookies-out FILE written before READY as JSON", False, repr(e))
    else:
        check(f"{m}: --cookies-out FILE has non-empty `viewer` and `operator` strings",
              all(isinstance(ck.get(r), str) and ck[r] for r in ("viewer", "operator")) and ck["viewer"] != ck["operator"],
              list(ck))
    old, recent = time.time() - 3600, time.time() - 15
    s = normal_session(f, start=old)
    check(f"{m}: no cookie -> accepted then 4401", s["status"] == 101 and s["close"] == 4401 and not s["bins"],
          f"{s['status']} {s['close']}")
    s = normal_session(f, start=old, cookie="not-a-real-session")
    check(f"{m}: bogus cookie -> 4401", s["close"] == 4401, s["close"])
    s = normal_session(f, start=old, cookie=ck.get("viewer"))
    check(f"{m}: viewer asking for an old start -> accepted then 4403", s["status"] == 101 and s["close"] == 4403 and not s["bins"],
          f"{s['status']} {s['close']}")
    s = normal_session(f, start=recent, cookie=ck.get("viewer"))
    check(f"{m}: viewer inside the replay window plays", s["status"] == 101 and types(s)[:1] == ["playing"], types(s))
    s = normal_session(f, start=old, cookie=ck.get("operator"))
    check(f"{m}: operator asking for an old start plays", s["status"] == 101 and types(s)[:1] == ["playing"] and s["close"] == 1000,
          f"{types(s)} {s['close']}")
    s = normal_session(f, start=old, speed="3", cookie=ck.get("operator"))
    check(f"{m}: operator with a bad speed -> 1008", s["close"] == 1008, s["close"])


def check_blocked(f):
    s = normal_session(f)
    check("blocked: accepted, an `error` JSON with a message, no frames, then the socket closes",
          s["status"] == 101 and types(s)[:1] == ["error"] and s["texts"][0].get("message") and not s["bins"]
          and s["close"] != "none", f"{s['status']} {s['texts']} {s['close']}")


def check_uncalibrated(f):
    s = normal_session(f)
    check("uncalibrated: upgrade refused with HTTP 403 every time (a retry does not help)", s["status"] == 403, s["status"])
    s = normal_session(f)
    check("uncalibrated: still refused on a second try", s["status"] == 403, s["status"])


def check_secret():
    f = Fx("--mode", "no-accounts", "--secret", "fixture-secret-" + "x" * 24)
    try:
        check("--secret: READY still printed", f.ready, f.lines)
        if f.ready:
            s = normal_session(f)
            check("--secret: an upgrade without the header -> accepted then 4401, no frames",
                  s["status"] == 101 and s["close"] == 4401 and not s["bins"], f"{s['status']} {s['close']}")
    finally:
        f.stop()


def check_fixed_port():
    with socket.socket() as t:
        t.bind(("127.0.0.1", 0))
        port = t.getsockname()[1]
    f = Fx("--mode", "no-accounts", "--port", str(port))
    try:
        check("--port N is honoured in the READY line", f.port == port, f.lines)
    finally:
        f.stop()


def check_reader_one_burst():
    """The reader must see READY even when DATA, KEYFRAME and READY arrive in ONE write with no delay."""
    d = tempfile.mkdtemp(prefix="se-fixture-reader-")
    fake = os.path.join(d, "fake_fixture.py")
    with open(fake, "w") as fh:
        fh.write("import os, sys, time\n"
                 "os.write(1, b'DATA /tmp/x\\nKEYFRAME ch2 250000 " + "0" * 64 + "\\nREADY 4321\\n')\n"
                 "time.sleep(30)\n")
    f = Fx(script=fake, timeout=10.0)
    try:
        check("reader: DATA, KEYFRAME and READY in one write, no delay: READY is seen",
              f.ready and f.port == 4321, f.lines)
        check("reader: all three lines kept in order, READY last",
              [l.split(" ")[0] for l in f.lines] == ["DATA", "KEYFRAME", "READY"], f.lines)
    finally:
        f.stop()


def main():
    check_cli()
    check_reader_one_burst()
    if not os.path.exists(FIXTURE):
        print(f"FAIL fixture missing: No such file: {FIXTURE}")
        print(f"\n{sum(PASS)}/{len(PASS)} passed")
        sys.exit(1)
    tmp = tempfile.mkdtemp(prefix="se-fixture-test-")
    for mode in MODES:
        args = ["--mode", mode]
        cookies = os.path.join(tmp, "cookies.json")
        if mode == "accounts":
            args += ["--cookies-out", cookies]
        f = Fx(*args)
        try:
            check_ready_protocol(mode, f)
            if f.ready:
                {"no-accounts": check_no_accounts, "blocked": check_blocked, "uncalibrated": check_uncalibrated,
                 "accounts": lambda x: check_accounts(x, cookies)}[mode](f)
        finally:
            rc = f.stop()
            check(f"{mode}: SIGTERM stops it within 5 s", rc not in ("killed", None), rc)
    check_secret()
    check_fixed_port()
    print(f"\n{sum(PASS)}/{len(PASS)} passed")
    sys.exit(0 if all(PASS) else 1)


if __name__ == "__main__":
    main()
