"""Companion M100 mutation-killer tests for backend go2rtc unix socket calls and /ws filter (U-16).

Kills all 9 U-16 mutation survivors:
  - M04: _parse_ws_client_message rejects non-string `type` (int, list, bool, dict, null).
  - M08: _strip_sdp_candidates strips uppercase A=CANDIDATE: and A=REMOTE-CANDIDATES: lines.
  - M09: _is_allowed_ice_candidate rejects CRLF/CR/LF/NUL injected inside foundation parts[0].
  - M11: _is_allowed_ice_candidate rejects an 8-token TCP candidate.
  - M12: _is_allowed_ice_candidate rejects an 8-token non-host candidate (e.g. srflx).
  - M15: _is_allowed_ice_candidate rejects 127.0.0.1 even when peer_ip == "127.0.0.1".
  - M18: ws_proxy closes 1008 with zero forwarding when a client WS text message exceeds
         _WS_MAX_CLIENT_MSG_BYTES (64 KiB).
  - M19: Go2rtc.status() drops an unmapped internal stream key returned by /api/streams.
  - M21: Go2rtc._get() raises OSError when /api/streams body exceeds _MAX_API_RESPONSE_BYTES.

Pure Python, scratch SENTINEL_DATA dirs only; never touches data/ or real go2rtc.

   .venv/bin/python3 tools/test_go2rtc_calls_m100.py
"""
import asyncio
import base64
import hashlib
import hmac
import json
import os
import subprocess
import sys
import tempfile
import threading
import urllib.parse
from pathlib import Path

from websockets.asyncio.server import unix_serve as ws_unix_serve
from websockets.datastructures import Headers
from websockets.http11 import Response

HERE = Path(__file__).resolve()
ROOT = HERE.parent.parent
APP = ROOT / "app"

TEST_SECRET = "AQgPFh0kKzI5QEdOVVxjanF4f4aNlJuiqbC3vsXM09o"
API_LABEL = "sentinel-eye/go2rtc-api/v1"
STREAM_LABEL = "sentinel-eye/go2rtc-stream/v1"
PEER_LAN_IP = "192.168.1.50"

PASS = []


def check(name: str, ok: bool, extra: str = ""):
    PASS.append(bool(ok))
    extra = " ".join(str(extra).split())[:260]
    print(("PASS " if ok else "FAIL ") + name + (f"  [{extra}]" if extra and not ok else ""))


def derive_api_password(secret: str) -> str:
    digest = hmac.new(secret.encode("ascii"), API_LABEL.encode("utf-8"), hashlib.sha256).digest()
    return base64.urlsafe_b64encode(digest).decode("ascii").rstrip("=")[:43]


def derive_stream(secret: str, public_name: str) -> str:
    msg = STREAM_LABEL.encode("utf-8") + b"\x00" + public_name.encode("utf-8")
    return hmac.new(secret.encode("ascii"), msg, hashlib.sha256).hexdigest()[:32]


def basic_auth_header(password: str, username: str = "sentinel") -> str:
    token = base64.b64encode(f"{username}:{password}".encode("utf-8")).decode("ascii")
    return f"Basic {token}"


# ----------------------------------------------------------------------------
# Pure helper survivor tests (M04, M08, M09, M11, M12, M15)
# ----------------------------------------------------------------------------

def test_m04_parse_ws_non_string_type(server):
    fn = server._parse_ws_client_message

    # Positive control
    try:
        t, v = fn(json.dumps({"type": "mse", "value": "avc1"}))
        check("M04 positive control valid string type", t == "mse" and v == "avc1", f"got={(t, v)!r}")
    except Exception as exc:
        check("M04 positive control valid string type", False, f"{type(exc).__name__}: {exc}")

    cases = [
        ("M04 reject int type", json.dumps({"type": 123})),
        ("M04 reject list type", json.dumps({"type": ["mse"]})),
        ("M04 reject bool type", json.dumps({"type": True})),
        ("M04 reject dict type", json.dumps({"type": {"a": 1}})),
        ("M04 reject null type", json.dumps({"type": None})),
    ]
    for label, raw in cases:
        rejected = False
        detail = ""
        try:
            res = fn(raw)
            detail = f"accepted as {res!r}"
        except ValueError:
            rejected = True
        except Exception as exc:
            detail = f"raised {type(exc).__name__}: {exc}"
        check(label, rejected, detail)


def test_m08_strip_sdp_uppercase_candidates(server):
    fn = server._strip_sdp_candidates

    lines_crlf = [
        "v=0",
        "o=- 123456 2 IN IP4 127.0.0.1",
        "s=-",
        "t=0 0",
        "m=video 9 UDP/TLS/RTP/SAVPF 96",
        "A=CANDIDATE:1 1 UDP 2122260223 192.168.1.50 54321 typ host",
        " A=CANDIDATE:2 1 UDP 2122260223 192.168.1.50 54322 typ host",
        "A=REMOTE-CANDIDATES:1 192.168.1.99 54323",
        "\tA=REMOTE-CANDIDATES:2 127.0.0.1 8007",
        "a=end-of-candidates",
        "a=rtpmap:96 H264/90000",
        "",
    ]
    expected_crlf = "\r\n".join([
        "v=0",
        "o=- 123456 2 IN IP4 127.0.0.1",
        "s=-",
        "t=0 0",
        "m=video 9 UDP/TLS/RTP/SAVPF 96",
        "a=end-of-candidates",
        "a=rtpmap:96 H264/90000",
        "",
    ])
    got = fn("\r\n".join(lines_crlf))
    check(
        "M08 strips uppercase A=CANDIDATE: and A=REMOTE-CANDIDATES: lines (CRLF)",
        got == expected_crlf,
        f"got={got!r} expected={expected_crlf!r}",
    )

    lines_lf = [
        "v=0",
        "m=video 9 UDP/TLS/RTP/SAVPF 96",
        "A=CANDIDATE:1 1 UDP 1 192.168.1.50 54321 typ host",
        "A=REMOTE-CANDIDATES:1 127.0.0.1 8007",
        "a=end-of-candidates",
        "",
    ]
    expected_lf = "\n".join([
        "v=0",
        "m=video 9 UDP/TLS/RTP/SAVPF 96",
        "a=end-of-candidates",
        "",
    ])
    got_lf = fn("\n".join(lines_lf))
    check(
        "M08 strips uppercase A=CANDIDATE: and A=REMOTE-CANDIDATES: lines (LF)",
        got_lf == expected_lf,
        f"got={got_lf!r} expected={expected_lf!r}",
    )


def test_m09_ice_foundation_control_chars(server):
    fn = server._is_allowed_ice_candidate

    # Positive control
    good = f"candidate:1 1 UDP 2122260223 {PEER_LAN_IP} 54321 typ host"
    check("M09 positive control clean foundation", fn(good, PEER_LAN_IP) is True, f"cand={good!r}")

    bad_cases = [
        ("M09 reject CRLF in foundation", f"candidate:1\r\nevil 1 UDP 2122260223 {PEER_LAN_IP} 54321 typ host"),
        ("M09 reject CR in foundation", f"candidate:1\revil 1 UDP 2122260223 {PEER_LAN_IP} 54321 typ host"),
        ("M09 reject LF in foundation", f"candidate:1\nevil 1 UDP 2122260223 {PEER_LAN_IP} 54321 typ host"),
        ("M09 reject NUL in foundation", f"candidate:1\x00evil 1 UDP 2122260223 {PEER_LAN_IP} 54321 typ host"),
    ]
    for label, cand in bad_cases:
        got = fn(cand, PEER_LAN_IP)
        check(label, got is False, f"cand={cand!r} got={got!r}")


def test_m11_m12_eight_token_candidates(server):
    fn = server._is_allowed_ice_candidate

    # Positive control: valid 8-token UDP host candidate matching peer_ip
    good = f"candidate:1 1 UDP 2122260223 {PEER_LAN_IP} 54321 typ host"
    check("M11/M12 positive control 8-token UDP host", fn(good, PEER_LAN_IP) is True, f"cand={good!r}")

    # M11: 8-token TCP candidate (no tcptype extension)
    tcp_cand = f"candidate:1 1 TCP 1518280447 {PEER_LAN_IP} 9 typ host"
    got_tcp = fn(tcp_cand, PEER_LAN_IP)
    check("M11 reject 8-token TCP candidate", got_tcp is False, f"cand={tcp_cand!r} got={got_tcp!r}")

    # M12: 8-token non-host (srflx) candidate
    srflx_cand = f"candidate:1 1 UDP 1686052607 {PEER_LAN_IP} 54321 typ srflx"
    got_srflx = fn(srflx_cand, PEER_LAN_IP)
    check("M12 reject 8-token non-host (srflx) candidate", got_srflx is False, f"cand={srflx_cand!r} got={got_srflx!r}")


def test_m15_reject_loopback_even_when_peer_is_loopback(server):
    fn = server._is_allowed_ice_candidate

    # Positive control: LAN host candidate matching LAN peer
    lan_cand = f"candidate:1 1 UDP 2122260223 {PEER_LAN_IP} 54321 typ host"
    check("M15 positive control LAN peer matches LAN candidate", fn(lan_cand, PEER_LAN_IP) is True, f"cand={lan_cand!r}")

    # Loopback must be rejected even when peer_ip is 127.0.0.1
    lo_cand = "candidate:1 1 UDP 2122260223 127.0.0.1 54321 typ host"
    got = fn(lo_cand, "127.0.0.1")
    check("M15 reject 127.0.0.1 even when peer_ip=127.0.0.1", got is False, f"cand={lo_cand!r} got={got!r}")

    # 127.0.0.2 is not in _DISALLOWED_CAND_IPS, so this kills the cand_ip.is_loopback mutant
    lo2_cand = "candidate:1 1 UDP 2122260223 127.0.0.2 54321 typ host"
    got2 = fn(lo2_cand, "127.0.0.2")
    check("M15 reject 127.0.0.2 even when peer_ip=127.0.0.2", got2 is False, f"cand={lo2_cand!r} got={got2!r}")


# ----------------------------------------------------------------------------
# Fake unix-socket go2rtc server + ASGI WS driver for M18, M19, M21
# ----------------------------------------------------------------------------

class FakeGo2rtcUnixServer:
    def __init__(self, unix_path: str, expected_auth: str, streams_payload: dict):
        self.unix_path = unix_path
        self.expected_auth = expected_auth
        self.streams_payload = streams_payload
        self.ws_connections = []
        self.ws_messages = []
        self._loop = None
        self._thread = None
        self._ready = threading.Event()
        self._stop_event = None
        self._error = None

    def clear(self):
        self.ws_connections.clear()
        self.ws_messages.clear()

    def _auth_ok(self, headers) -> bool:
        return headers.get("Authorization") == self.expected_auth

    async def _process_request(self, connection, request):
        parsed = urllib.parse.urlsplit(request.path)
        if not self._auth_ok(request.headers):
            return Response(401, "Unauthorized", Headers([("Content-Type", "text/plain")]), b"unauthorized")
        if parsed.path == "/api/streams":
            body = json.dumps(self.streams_payload).encode("utf-8")
            return Response(
                200, "OK",
                Headers([("Content-Type", "application/json"), ("Content-Length", str(len(body)))]),
                body,
            )
        if parsed.path == "/api/ws":
            self.ws_connections.append(parsed.query)
            return None
        return Response(404, "Not Found", Headers([("Content-Type", "text/plain")]), b"not found")

    async def _ws_handler(self, websocket):
        async for message in websocket:
            if isinstance(message, bytes):
                self.ws_messages.append(("bytes", message))
            else:
                self.ws_messages.append(("text", message))

    async def _runner(self):
        self._stop_event = asyncio.Event()
        try:
            async with ws_unix_serve(
                self._ws_handler,
                path=self.unix_path,
                process_request=self._process_request,
            ):
                self._ready.set()
                await self._stop_event.wait()
        except Exception as exc:
            self._error = exc
            self._ready.set()

    def start(self):
        def target():
            self._loop = asyncio.new_event_loop()
            asyncio.set_event_loop(self._loop)
            self._loop.run_until_complete(self._runner())
            self._loop.close()

        self._thread = threading.Thread(target=target, daemon=True)
        self._thread.start()
        if not self._ready.wait(timeout=5):
            raise RuntimeError("FakeGo2rtcUnixServer failed to start")
        if self._error is not None:
            raise self._error

    def stop(self):
        if self._loop and self._stop_event:
            self._loop.call_soon_threadsafe(self._stop_event.set)
        if self._thread:
            self._thread.join(timeout=5)


async def drive_ws(app, path: str, query: str, client_messages: list, *, headers=None, peer="127.0.0.1", wait_after=0.15):
    raw_headers = []
    for k, v in (headers or []):
        raw_headers.append((k.lower().encode("latin-1"), v.encode("latin-1") if isinstance(v, str) else v))

    scope = {
        "type": "websocket",
        "asgi": {"version": "3.0"},
        "http_version": "1.1",
        "scheme": "ws",
        "path": path,
        "raw_path": path.encode("ascii"),
        "root_path": "",
        "query_string": query.encode("ascii"),
        "headers": raw_headers,
        "client": (peer, 54321),
        "server": ("127.0.0.1", 18007),
        "subprotocols": [],
    }

    queue = asyncio.Queue()
    await queue.put({"type": "websocket.connect"})
    for msg in client_messages:
        await queue.put({"type": "websocket.receive", "text": msg})

    accepted = False
    close_code = None

    async def receive():
        try:
            return await asyncio.wait_for(queue.get(), timeout=wait_after)
        except asyncio.TimeoutError:
            return {"type": "websocket.disconnect", "code": 1000}

    async def send(event):
        nonlocal accepted, close_code
        if event.get("type") == "websocket.accept":
            accepted = True
        elif event.get("type") == "websocket.close":
            close_code = event.get("code", 1000)

    task = asyncio.create_task(app(scope, receive, send))
    try:
        await asyncio.wait_for(task, timeout=3.0)
    except asyncio.TimeoutError:
        task.cancel()
        try:
            await task
        except asyncio.CancelledError:
            pass
    return {"accepted": accepted, "close_code": close_code}


def child_secret_main():
    sys.path.insert(0, str(APP))
    import appsecret
    import go2rtc as g2mod
    import server
    import settings as cfg
    from settings import Channel, Connection, Settings

    check("precondition: appsecret enabled", appsecret.enabled())

    api_pw = derive_api_password(TEST_SECRET)
    int_sub = derive_stream(TEST_SECRET, "c1_sub")
    unmapped_key = "deadbeef000011112222333344445555"
    expected_auth = basic_auth_header(api_pw)

    streams_payload = {
        int_sub: {"producers": [{"id": 1}], "consumers": [{"id": 2}]},
        unmapped_key: {"producers": [{"id": 9}], "consumers": []},
    }
    raw_body_len = len(json.dumps(streams_payload).encode("utf-8"))

    with tempfile.TemporaryDirectory(prefix="se-m100-") as td:
        sock_dir = Path(td)
        sock_dir.chmod(0o700)
        sock_path = str(sock_dir / "g.sock")
        fake = FakeGo2rtcUnixServer(sock_path, expected_auth, streams_payload)
        fake.start()
        try:
            s = Settings(
                connection=Connection(host="192.0.2.10", username="u", password="p"),
                channels=[Channel(id="c1", channel=1)],
            )
            cfg.save(s)
            server.db.init()
            server.current = lambda: s

            g2 = g2mod.Go2rtc(lambda: s)
            g2._socket_dir = sock_dir
            server.state["go2rtc"] = g2

            # M19: Go2rtc.status() drops unmapped internal stream key
            st = g2.status()
            check(
                "M19 status() maps known internal key and drops unmapped key",
                "c1_sub" in st and int_sub not in st and unmapped_key not in st,
                f"keys={list(st.keys())!r}",
            )

            # M21: Go2rtc._get() raises OSError when response body exceeds _MAX_API_RESPONSE_BYTES
            orig_max = g2mod._MAX_API_RESPONSE_BYTES
            try:
                # Positive control: exact body length succeeds
                g2mod._MAX_API_RESPONSE_BYTES = raw_body_len
                ok_data = g2._get("/api/streams")
                check(
                    "M21 positive control _get succeeds at exact limit",
                    isinstance(ok_data, dict) and int_sub in ok_data,
                    f"got={ok_data!r}",
                )

                # Negative control: 1 byte over limit raises OSError
                g2mod._MAX_API_RESPONSE_BYTES = max(1, raw_body_len - 1)
                raised_os = False
                detail = ""
                try:
                    res = g2._get("/api/streams")
                    detail = f"returned {type(res).__name__}"
                except OSError:
                    raised_os = True
                except Exception as exc:
                    detail = f"raised {type(exc).__name__}: {exc}"
                check("M21 _get raises OSError when body exceeds _MAX_API_RESPONSE_BYTES", raised_os, detail)
            finally:
                g2mod._MAX_API_RESPONSE_BYTES = orig_max

            # M18: ws_proxy closes 1008 with zero forwarding when client WS text message exceeds 64 KiB
            limit = server._WS_MAX_CLIENT_MSG_BYTES
            check("M18 precondition: _WS_MAX_CLIENT_MSG_BYTES == 65536", limit == 65536, f"limit={limit!r}")

            loop = asyncio.new_event_loop()
            try:
                auth_hdr = [("X-Sentinel-App", TEST_SECRET)]

                # Positive control: normal small mse message forwarded
                fake.clear()
                small_msg = json.dumps({"type": "mse", "value": "avc1"})
                res_ok = loop.run_until_complete(drive_ws(
                    server.app, "/ws", "src=c1_sub", [small_msg], headers=auth_hdr,
                ))
                check(
                    "M18 positive control small mse message forwarded",
                    res_ok["accepted"] and res_ok["close_code"] != 1008 and fake.ws_messages == [("text", small_msg)],
                    f"res={res_ok!r} msgs={fake.ws_messages!r}",
                )

                # Oversized message: exact length limit + 1
                prefix = '{"type":"mse","value":"'
                suffix = '"}'
                pad_len = (limit + 1) - len(prefix) - len(suffix)
                oversized = prefix + ("a" * pad_len) + suffix
                assert len(oversized.encode("utf-8")) == limit + 1

                fake.clear()
                res_big = loop.run_until_complete(drive_ws(
                    server.app, "/ws", "src=c1_sub", [oversized], headers=auth_hdr,
                ))
                check(
                    "M18 oversized client WS message (>64 KiB) closes 1008 with zero forwarding",
                    res_big["close_code"] == 1008 and fake.ws_messages == [],
                    f"res={res_big!r} forwarded={len(fake.ws_messages)}",
                )
            finally:
                loop.close()
        finally:
            fake.stop()


def main():
    if len(sys.argv) == 2 and sys.argv[1] == "--child-secret":
        child_secret_main()
        n = sum(PASS)
        total = len(PASS)
        print(f"CHILD_RESULT {n}/{total}")
        sys.exit(0 if n == total else 1)

    print("=== U-16 go2rtc calls M100 mutation-killer suite ===")
    with tempfile.TemporaryDirectory(prefix="se-u16-m100-") as td:
        scratch = Path(td)
        os.environ["SENTINEL_DATA"] = str(scratch / "data")
        sys.path.insert(0, str(APP))
        import server

        test_m04_parse_ws_non_string_type(server)
        test_m08_strip_sdp_uppercase_candidates(server)
        test_m09_ice_foundation_control_chars(server)
        test_m11_m12_eight_token_candidates(server)
        test_m15_reject_loopback_even_when_peer_is_loopback(server)

        env = {k: v for k, v in os.environ.items() if not k.startswith("SENTINEL_")}
        env["SENTINEL_DATA"] = str(scratch / "secret-data")
        env["SENTINEL_APP_SECRET"] = TEST_SECRET
        env["PYTHONDONTWRITEBYTECODE"] = "1"
        r = subprocess.run(
            [sys.executable, str(HERE), "--child-secret"],
            capture_output=True, text=True, env=env, timeout=60, cwd=str(ROOT),
        )
        for line in r.stdout.splitlines():
            if line.startswith(("PASS ", "FAIL ")):
                PASS.append(line.startswith("PASS "))
                print(line)
        if r.returncode != 0 and not any(l.startswith("FAIL ") for l in r.stdout.splitlines()):
            check("M18/M19/M21 child process exited 0", False, f"rc={r.returncode} stderr={r.stderr[-220:]}")

    n = sum(PASS)
    total = len(PASS)
    print(f"=== result: {n}/{total} passed; overall={'PASS' if n == total else 'FAIL'} ===")
    sys.exit(0 if n == total else 1)


if __name__ == "__main__":
    main()
