"""Tests for backend go2rtc unix socket calls and /ws proxy signalling filter (U-16).

Spec: docs/mac/SPEC.md SEC-b item 3; AC-014, AC-035, AC-037, AC-038, AC-039 (M100).

Runs a real local fake go2rtc HTTP + WebSocket server on a real AF_UNIX socket
(and on TCP 127.0.0.1:<port> for the secret-unset mode) using websockets.
Requires Authorization: Basic base64("sentinel:" + api_password) when secret is set
and records every received HTTP request, WS connection attempt, and WS message.

Pure Python, scratch SENTINEL_DATA dirs only; never touches data/ or real go2rtc.

   .venv/bin/python3 tools/test_go2rtc_calls.py
"""
import asyncio
import base64
import hashlib
import hmac
import io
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
from websockets.asyncio.server import unix_serve as ws_unix_serve
from websockets.datastructures import Headers
from websockets.http11 import Response

HERE = Path(__file__).resolve()
ROOT = HERE.parent.parent
APP = ROOT / "app"

TEST_SECRET = "AQgPFh0kKzI5QEdOVVxjanF4f4aNlJuiqbC3vsXM09o"
API_LABEL = "sentinel-eye/go2rtc-api/v1"
STREAM_LABEL = "sentinel-eye/go2rtc-stream/v1"
LAN_IP = "192.168.1.159"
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
# Real fake go2rtc HTTP + WebSocket server (AF_UNIX or TCP)
# ----------------------------------------------------------------------------

class FakeGo2rtcServer:
    """HTTP (/api/streams) + WebSocket (/api/ws?src=...) fake go2rtc server."""

    def __init__(
        self,
        *,
        unix_path: str | None = None,
        tcp_host: str = "127.0.0.1",
        tcp_port: int = 0,
        expected_auth: str | None = None,
        require_origin: bool = False,
        streams_payload: dict | None = None,
    ):
        self.unix_path = unix_path
        self.tcp_host = tcp_host
        self.tcp_port = tcp_port
        self.expected_auth = expected_auth
        self.require_origin = require_origin
        self.streams_payload = streams_payload or {}

        self.http_requests = []   # list of dicts: {path, query, headers, status}
        self.ws_connections = []  # list of dicts: {path, query, src, headers}
        self.ws_messages = []     # list of ("text", str) | ("bytes", bytes)

        self._loop = None
        self._thread = None
        self._ready = threading.Event()
        self._stop_event = None
        self._error = None
        self.bound_port = None

    def clear(self):
        self.http_requests.clear()
        self.ws_connections.clear()
        self.ws_messages.clear()

    def _auth_ok(self, headers) -> bool:
        if self.expected_auth is None:
            return True
        got = headers.get("Authorization")
        return got == self.expected_auth

    async def _process_request(self, connection, request):
        parsed = urllib.parse.urlsplit(request.path)
        hdrs = {k.lower(): v for k, v in request.headers.items()}
        auth_ok = self._auth_ok(request.headers)

        if parsed.path == "/api/streams":
            status = 200 if auth_ok else 401
            self.http_requests.append({
                "path": parsed.path,
                "query": parsed.query,
                "headers": hdrs,
                "status": status,
            })
            if not auth_ok:
                return Response(
                    401, "Unauthorized",
                    Headers([("Content-Type", "text/plain"), ("WWW-Authenticate", 'Basic realm="go2rtc"')]),
                    b"unauthorized",
                )
            body = json.dumps(self.streams_payload).encode("utf-8")
            return Response(
                200, "OK",
                Headers([("Content-Type", "application/json"), ("Content-Length", str(len(body)))]),
                body,
            )

        if parsed.path == "/api/ws":
            qs = urllib.parse.parse_qs(parsed.query)
            src = qs.get("src", [""])[0]
            if not auth_ok:
                self.http_requests.append({
                    "path": parsed.path,
                    "query": parsed.query,
                    "headers": hdrs,
                    "status": 401,
                })
                return Response(
                    401, "Unauthorized",
                    Headers([("Content-Type", "text/plain"), ("WWW-Authenticate", 'Basic realm="go2rtc"')]),
                    b"unauthorized",
                )
            if self.require_origin and not request.headers.get("Origin"):
                self.http_requests.append({
                    "path": parsed.path,
                    "query": parsed.query,
                    "headers": hdrs,
                    "status": 403,
                })
                return Response(
                    403, "Forbidden",
                    Headers([("Content-Type", "text/plain")]),
                    b"missing origin",
                )
            self.ws_connections.append({
                "path": parsed.path,
                "query": parsed.query,
                "src": src,
                "headers": hdrs,
            })
            return None  # proceed with WS upgrade

        self.http_requests.append({
            "path": parsed.path,
            "query": parsed.query,
            "headers": hdrs,
            "status": 404,
        })
        return Response(404, "Not Found", Headers([("Content-Type", "text/plain")]), b"not found")

    async def _ws_handler(self, websocket):
        async for message in websocket:
            if isinstance(message, bytes):
                self.ws_messages.append(("bytes", message))
            else:
                self.ws_messages.append(("text", message))
                try:
                    obj = json.loads(message)
                    if isinstance(obj, dict) and str(obj.get("type", "")).lower() == "mse":
                        await websocket.send(json.dumps({
                            "type": "mse",
                            "value": 'video/mp4; codecs="avc1.640029"',
                        }))
                except Exception:
                    pass

    async def _runner(self):
        self._stop_event = asyncio.Event()
        try:
            if self.unix_path is not None:
                async with ws_unix_serve(
                    self._ws_handler,
                    path=self.unix_path,
                    process_request=self._process_request,
                ):
                    self._ready.set()
                    await self._stop_event.wait()
            else:
                async with ws_tcp_serve(
                    self._ws_handler,
                    host=self.tcp_host,
                    port=self.tcp_port,
                    process_request=self._process_request,
                ) as srv:
                    self.bound_port = srv.sockets[0].getsockname()[1]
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
            raise RuntimeError("FakeGo2rtcServer failed to start")
        if self._error is not None:
            raise self._error

    def stop(self):
        if self._loop and self._stop_event:
            self._loop.call_soon_threadsafe(self._stop_event.set)
        if self._thread:
            self._thread.join(timeout=5)


# ----------------------------------------------------------------------------
# ASGI WebSocket driver
# ----------------------------------------------------------------------------

async def drive_ws(app, path: str, query: str, client_messages: list, *, headers=None, peer="127.0.0.1", wait_after=0.15):
    """Drive server.app WebSocket directly and return {accepted, close_code, sent_texts, sent_bytes}."""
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
        if isinstance(msg, bytes):
            await queue.put({"type": "websocket.receive", "bytes": msg})
        else:
            await queue.put({"type": "websocket.receive", "text": msg})

    accepted = False
    close_code = None
    sent_texts = []
    sent_bytes = []

    async def receive():
        try:
            item = await asyncio.wait_for(queue.get(), timeout=wait_after)
            return item
        except asyncio.TimeoutError:
            return {"type": "websocket.disconnect", "code": 1000}

    async def send(event):
        nonlocal accepted, close_code
        etype = event.get("type")
        if etype == "websocket.accept":
            accepted = True
        elif etype == "websocket.close":
            close_code = event.get("code", 1000)
        elif etype == "websocket.send":
            if "text" in event and event["text"] is not None:
                sent_texts.append(event["text"])
            if "bytes" in event and event["bytes"] is not None:
                sent_bytes.append(event["bytes"])

    task = asyncio.create_task(app(scope, receive, send))
    try:
        await asyncio.wait_for(task, timeout=3.0)
    except asyncio.TimeoutError:
        task.cancel()
        try:
            await task
        except asyncio.CancelledError:
            pass
    except Exception as exc:
        return {"accepted": accepted, "close_code": close_code, "sent_texts": sent_texts,
                "sent_bytes": sent_bytes, "error": f"{type(exc).__name__}: {exc}"}

    return {
        "accepted": accepted,
        "close_code": close_code,
        "sent_texts": sent_texts,
        "sent_bytes": sent_bytes,
        "error": None,
    }


class _ExcludeWebsocketsDebug(logging.Filter):
    """Skip websockets library wire-level DEBUG traces while keeping app logs and websockets >= INFO."""

    def filter(self, record: logging.LogRecord) -> bool:
        if record.name == "websockets" or record.name.startswith("websockets."):
            return record.levelno >= logging.INFO
        return True


def make_log_capture():
    buf = io.StringIO()
    handler = logging.StreamHandler(buf)
    handler.setLevel(logging.DEBUG)
    handler.addFilter(_ExcludeWebsocketsDebug())
    root = logging.getLogger()
    old_level = root.level
    root.setLevel(logging.DEBUG)
    root.addHandler(handler)
    return buf, handler, root, old_level


def end_log_capture(handler, root, old_level):
    root.removeHandler(handler)
    root.setLevel(old_level)


def make_settings_obj():
    from settings import Channel, Connection, Settings
    return Settings(
        connection=Connection(host="192.0.2.10", username="u", password="p"),
        channels=[Channel(id="c1", channel=1)],
    )


def run_child(mode: str, env_extra: dict, scratch: Path):
    env = {k: v for k, v in os.environ.items() if not k.startswith("SENTINEL_")}
    env["SENTINEL_DATA"] = str(scratch / "data")
    env["PYTHONDONTWRITEBYTECODE"] = "1"
    env.update(env_extra)
    r = subprocess.run(
        [sys.executable, str(HERE), "--child", mode],
        capture_output=True, text=True, env=env, timeout=60, cwd=str(ROOT),
    )
    return r


def child_main(mode: str):
    sys.path.insert(0, str(APP))

    if mode == "secret_lan_off":
        _child_secret_lan_off()
    elif mode == "secret_lan_on":
        _child_secret_lan_on()
    elif mode == "secret_unset":
        _child_secret_unset()
    elif mode == "lan_classification":
        _child_lan_classification()
    else:
        raise SystemExit(f"unknown mode: {mode}")


def _setup_app_with_fake(fake_streams, *, socket_dir: Path | None = None, api_port: int | None = None):
    import auth_api
    import go2rtc as g2mod
    import server
    import settings as cfg

    s = make_settings_obj()
    cfg.save(s)
    server.db.init()
    server.current = lambda: s

    g2 = g2mod.Go2rtc(lambda: s)
    if socket_dir is not None:
        g2._socket_dir = socket_dir
    if api_port is not None:
        g2mod.API_PORT = api_port
        g2mod.API = f"http://127.0.0.1:{api_port}"
        server.API_PORT = api_port
    server.state["go2rtc"] = g2
    return server, g2, g2mod, auth_api, s


def _child_secret_lan_off():
    from fastapi.testclient import TestClient

    import appsecret
    api_pw = derive_api_password(TEST_SECRET)
    int_sub = derive_stream(TEST_SECRET, "c1_sub")
    int_main = derive_stream(TEST_SECRET, "c1_main")
    int_h264 = derive_stream(TEST_SECRET, "c1_main_h264")
    expected_auth = basic_auth_header(api_pw)

    check("precondition: appsecret enabled", appsecret.enabled())

    streams_payload = {
        int_sub: {"producers": [{"id": 1}], "consumers": [{"id": 2}, {"id": 3}]},
        int_main: {"producers": [{"id": 4}], "consumers": []},
    }

    with tempfile.TemporaryDirectory(prefix="se-g2-") as td:
        sock_dir = Path(td)
        sock_dir.chmod(0o700)
        sock_path = str(sock_dir / "g.sock")
        assert len(sock_path.encode("utf-8")) <= 103, f"socket path too long: {sock_path}"

        fake = FakeGo2rtcServer(
            unix_path=sock_path,
            expected_auth=expected_auth,
            require_origin=True,
            streams_payload=streams_payload,
        )
        fake.start()
        try:
            server, g2, g2mod, _auth_api, _s = _setup_app_with_fake(streams_payload, socket_dir=sock_dir)
            log_buf, handler, root, old_level = make_log_capture()
            try:
                # 1. AC-014: Go2rtc._get, up(), status() with right password
                fake.clear()
                check("AC-014 up() True with right password on unix socket", g2.up() is True)
                req = fake.http_requests[-1] if fake.http_requests else {}
                check(
                    "AC-014 _get sends Authorization Basic sentinel:<api_pw>",
                    req.get("headers", {}).get("authorization") == expected_auth,
                    repr(req.get("headers", {}).get("authorization")),
                )

                st = g2.status()
                check(
                    "AC-014 status() translates internal keys to public names",
                    set(st.keys()) >= {"c1_sub", "c1_main"}
                    and int_sub not in st
                    and int_main not in st,
                    repr(list(st.keys())),
                )

                # /api/status must have zero internal stream names
                client = TestClient(server.app)
                r = client.get("/api/status", headers={"X-Sentinel-App": TEST_SECRET})
                body_text = r.text
                r_json = r.json() if r.status_code == 200 else {}
                check("AC-014 /api/status returns 200 go2rtc=true", r.status_code == 200 and r_json.get("go2rtc") is True, body_text)
                check(
                    "AC-035 /api/status contains ZERO internal stream names",
                    int_sub not in body_text and int_main not in body_text and int_h264 not in body_text,
                    body_text,
                )

                # Wrong password -> up() is False
                old_auth = fake.expected_auth
                fake.expected_auth = basic_auth_header("wrong-password-123456")
                check("AC-014 up() False with wrong password on unix socket", g2.up() is False)
                fake.expected_auth = old_auth

                # 2. AC-014 /ws proxy — LAN off, secret set
                loop = asyncio.new_event_loop()
                auth_hdr = [("X-Sentinel-App", TEST_SECRET)]

                # Forward {"type":"mse","value":"avc1"} with non-canonical spacing/key order
                fake.clear()
                res = loop.run_until_complete(drive_ws(
                    server.app, "/ws", "src=c1_sub",
                    ['{  "value" : "avc1" ,  "type" : "mse"  }'],
                    headers=auth_hdr,
                ))
                check(
                    "AC-014 ws_proxy dials unix socket /api/ws?src=<internal>",
                    len(fake.ws_connections) == 1
                    and fake.ws_connections[0]["src"] == int_sub,
                    repr(fake.ws_connections),
                )
                check(
                    "AC-014 ws_proxy sends Authorization Basic to fake go2rtc",
                    len(fake.ws_connections) == 1
                    and fake.ws_connections[0]["headers"].get("authorization") == expected_auth,
                    repr(fake.ws_connections[0]["headers"] if fake.ws_connections else None),
                )
                check(
                    "AC-014 ws_proxy sends matching Origin header to fake go2rtc",
                    len(fake.ws_connections) == 1
                    and bool(fake.ws_connections[0]["headers"].get("origin")),
                    repr(fake.ws_connections[0]["headers"] if fake.ws_connections else None),
                )
                expected_mse_bytes = json.dumps({"type": "mse", "value": "avc1"})
                check(
                    "AC-014 ws_proxy forwards mse re-serialised cleanly (json.dumps format)",
                    fake.ws_messages == [("text", expected_mse_bytes)],
                    repr(fake.ws_messages),
                )
                check(
                    "AC-014 ws_proxy does not close 1008 on valid mse",
                    res["accepted"] and res["close_code"] != 1008,
                    repr(res),
                )

                # Forward {"type":"mse"} with non-canonical spacing
                fake.clear()
                res = loop.run_until_complete(drive_ws(
                    server.app, "/ws", "src=c1_sub",
                    ['{  "type"  :  "mse"  }'],
                    headers=auth_hdr,
                ))
                expected_mse_noval = json.dumps({"type": "mse"})
                check(
                    "AC-014 ws_proxy forwards {'type':'mse'} re-serialised cleanly",
                    fake.ws_messages == [("text", expected_mse_noval)] and res["close_code"] != 1008,
                    f"msgs={fake.ws_messages!r} res={res!r}",
                )

                # Drop disallowed types & binary WITHOUT closing socket
                dropped_cases = [
                    ("webrtc/offer", json.dumps({"type": "webrtc/offer", "value": "v=0\r\nDROP_MARKER_OFFER\r\n"})),
                    ("webrtc/candidate", json.dumps({"type": "webrtc/candidate", "value": "candidate:1 1 UDP 1 192.168.1.50 5000 typ host DROP_MARKER_CAND"})),
                    ("mjpeg", json.dumps({"type": "mjpeg", "value": "DROP_MARKER_MJPEG"})),
                    ("hls", json.dumps({"type": "hls", "value": "DROP_MARKER_HLS"})),
                    ("mp4", json.dumps({"type": "mp4", "value": "DROP_MARKER_MP4"})),
                    ("binary", b"\x00\x01DROP_MARKER_BIN\xff"),
                ]
                for label, payload in dropped_cases:
                    fake.clear()
                    marker_tail = json.dumps({"type": "mse", "value": "after"})
                    res = loop.run_until_complete(drive_ws(
                        server.app, "/ws", "src=c1_sub",
                        [payload, marker_tail],
                        headers=auth_hdr,
                    ))
                    check(
                        f"AC-014 LAN off drops {label} without closing socket",
                        res["accepted"]
                        and res["close_code"] != 1008
                        and fake.ws_messages == [("text", marker_tail)],
                        f"msgs={fake.ws_messages!r} res={res!r}",
                    )

                # At most one log line per connection for multiple dropped messages, no payload
                fake.clear()
                drop_log_buf, drop_h, drop_root, drop_old = make_log_capture()
                try:
                    loop.run_until_complete(drive_ws(
                        server.app, "/ws", "src=c1_sub",
                        [
                            json.dumps({"type": "webrtc/offer", "value": "SECRET_PAYLOAD_A"}),
                            json.dumps({"type": "mjpeg", "value": "SECRET_PAYLOAD_B"}),
                            json.dumps({"type": "hls", "value": "SECRET_PAYLOAD_C"}),
                            b"SECRET_PAYLOAD_BIN",
                        ],
                        headers=auth_hdr,
                    ))
                finally:
                    end_log_capture(drop_h, drop_root, drop_old)
                drop_lines = [l for l in drop_log_buf.getvalue().splitlines() if "drop" in l.lower() or "filter" in l.lower() or "ws" in l.lower() or "signalling" in l.lower() or "webrtc" in l.lower()]
                drop_text = drop_log_buf.getvalue()
                check(
                    "AC-014 LAN off logs dropped messages at most once per connection",
                    len(drop_lines) <= 1,
                    repr(drop_lines),
                )
                check(
                    "AC-014 drop log contains NO payload",
                    all(m not in drop_text for m in ("SECRET_PAYLOAD_A", "SECRET_PAYLOAD_B", "SECRET_PAYLOAD_C", "SECRET_PAYLOAD_BIN")),
                    drop_text,
                )

                # 3. AC-014 shape violations (red-team F1) -> NEVER reach fake AND close 1008
                shape_violations = [
                    ("mixed-case dup type/Type", '{"type":"mse","Type":"webrtc/offer"}'),
                    ("mixed-case dup TYPE/type", '{"TYPE":"mse","type":"mse"}'),
                    ("same-case dup type", '{"type":"mse","type":"webrtc/offer"}'),
                    ("extra key src", '{"type":"mse","value":"x","src":"rtsp://x"}'),
                    ("non-string value int", '{"type":"mse","value":123}'),
                    ("non-string value dict", '{"type":"mse","value":{}}'),
                    ("non-string value null", '{"type":"mse","value":null}'),
                    ("non-string value list", '{"type":"mse","value":[]}'),
                    ("json array", '[]'),
                    ("non-json text", 'not valid json {{{'),
                ]
                for label, raw in shape_violations:
                    fake.clear()
                    res = loop.run_until_complete(drive_ws(
                        server.app, "/ws", "src=c1_sub",
                        [raw],
                        headers=auth_hdr,
                    ))
                    check(
                        f"AC-014 F1 shape violation ({label}) never forwarded & closes 1008",
                        fake.ws_messages == [] and res["close_code"] == 1008,
                        f"msgs={fake.ws_messages!r} res={res!r}",
                    )

                # Single case-variant key {"Type":"mse","Value":"avc1"} accepted & canonicalised
                fake.clear()
                res = loop.run_until_complete(drive_ws(
                    server.app, "/ws", "src=c1_sub",
                    ['{"Type":"mse","Value":"avc1"}'],
                    headers=auth_hdr,
                ))
                check(
                    "AC-014 F1 sole case-variant key canonicalised to lowercase",
                    fake.ws_messages == [("text", json.dumps({"type": "mse", "value": "avc1"}))]
                    and res["close_code"] != 1008,
                    f"msgs={fake.ws_messages!r} res={res!r}",
                )

                # 5. AC-038 src barrier -> close 1008 with ZERO connections to fake
                bad_srcs = [
                    ("ffmpeg scheme", "ffmpeg:rtsp://x"),
                    ("rtsp url", "rtsp://127.0.0.1:1/x"),
                    ("exec scheme", "exec:id"),
                    ("hash option", "c1_sub#video=h264"),
                    ("path traversal", "c1_sub/.."),
                    ("colon", "c1:sub"),
                    ("http url", "http://a"),
                    ("null byte", "c1_sub\x00"),
                    ("empty", ""),
                    ("space", "c1 sub"),
                    ("unconfigured valid name", "c99_sub"),
                    ("internal stream name", int_sub),
                ]
                for label, bad_src in bad_srcs:
                    fake.clear()
                    qs = "src=" + urllib.parse.quote(bad_src, safe="")
                    res = loop.run_until_complete(drive_ws(
                        server.app, "/ws", qs,
                        [json.dumps({"type": "mse", "value": "avc1"})],
                        headers=auth_hdr,
                    ))
                    check(
                        f"AC-038 src barrier rejects {label} with 1008 & zero fake connects",
                        res["close_code"] == 1008
                        and len(fake.ws_connections) == 0
                        and len(fake.http_requests) == 0,
                        f"res={res!r} conns={fake.ws_connections!r} http={fake.http_requests!r}",
                    )

                loop.close()
            finally:
                end_log_capture(handler, root, old_level)

            logs = log_buf.getvalue()
            check(
                "AC-035 logs contain ZERO internal stream names",
                int_sub not in logs and int_main not in logs and int_h264 not in logs,
                logs[:240],
            )
        finally:
            fake.stop()


def _child_secret_lan_on():
    import appsecret
    import go2rtc as g2mod

    api_pw = derive_api_password(TEST_SECRET)
    int_sub = derive_stream(TEST_SECRET, "c1_sub")
    expected_auth = basic_auth_header(api_pw)

    # Fake local interfaces containing LAN_IP so lan_state(LAN_IP) == True
    g2mod.local_ipv4_interfaces = lambda: {"127.0.0.1", LAN_IP}

    check("AC-037 precondition: appsecret enabled", appsecret.enabled())
    check("AC-037 precondition: lan_state is True for LAN_IP", g2mod.lan_state(LAN_IP) is True)

    streams_payload = {int_sub: {"producers": [], "consumers": []}}
    with tempfile.TemporaryDirectory(prefix="se-g2-lan-") as td:
        sock_dir = Path(td)
        sock_dir.chmod(0o700)
        sock_path = str(sock_dir / "g.sock")
        fake = FakeGo2rtcServer(
            unix_path=sock_path,
            expected_auth=expected_auth,
            require_origin=True,
            streams_payload=streams_payload,
        )
        fake.start()
        try:
            server, _g2, _g2m, _aa, _s = _setup_app_with_fake(streams_payload, socket_dir=sock_dir)
            loop = asyncio.new_event_loop()
            auth_hdr = [("X-Sentinel-App", TEST_SECRET)]

            # webrtc/offer SDP: ALL a=candidate lines stripped, a=end-of-candidates kept, others byte-identical
            offer_lines = [
                "v=0",
                "o=- 123456 2 IN IP4 127.0.0.1",
                "s=-",
                "t=0 0",
                "m=video 9 UDP/TLS/RTP/SAVPF 96",
                "a=candidate:1 1 UDP 2122260223 192.168.1.50 54321 typ host",
                "a=candidate:2 1 UDP 1686052607 203.0.113.9 54321 typ srflx raddr 192.168.1.50 rport 54321",
                "a=end-of-candidates",
                "a=rtpmap:96 H264/90000",
                "",
            ]
            expected_sdp = "\r\n".join(l for l in offer_lines if not l.startswith("a=candidate:"))
            raw_sdp = "\r\n".join(offer_lines)

            fake.clear()
            res = loop.run_until_complete(drive_ws(
                server.app, "/ws", "src=c1_sub",
                [json.dumps({"type": "webrtc/offer", "value": raw_sdp})],
                headers=auth_hdr, peer=PEER_LAN_IP,
            ))
            got_sdp = None
            if fake.ws_messages and fake.ws_messages[0][0] == "text":
                try:
                    got_obj = json.loads(fake.ws_messages[0][1])
                    got_sdp = got_obj.get("value")
                except Exception:
                    pass
            check(
                "AC-037 LAN on strips ALL a=candidate lines, keeps a=end-of-candidates & other lines byte-identical",
                len(fake.ws_messages) == 1
                and got_sdp == expected_sdp
                and "a=candidate:" not in (got_sdp or "")
                and "a=end-of-candidates" in (got_sdp or ""),
                f"got={got_sdp!r} expected={expected_sdp!r} res={res!r}",
            )

            # webrtc/candidate table with client peer IP 192.168.1.50
            cand_forwarded = [
                ("peer IP host UDP", f"candidate:1 1 UDP 2122260223 {PEER_LAN_IP} 54321 typ host"),
                (".local mDNS host UDP", "candidate:2 1 UDP 2122260223 abc123.local 54321 typ host"),
            ]
            cand_dropped = [
                ("third-party LAN IP", "candidate:3 1 UDP 2122260223 192.168.1.77 54321 typ host"),
                ("public TEST-NET-3 IP", "candidate:4 1 UDP 2122260223 203.0.113.7 54321 typ host"),
                ("loopback 127.0.0.1", "candidate:5 1 UDP 2122260223 127.0.0.1 54321 typ host"),
                ("unspecified 0.0.0.0", "candidate:6 1 UDP 2122260223 0.0.0.0 54321 typ host"),
                ("unspecified ::", "candidate:7 1 UDP 2122260223 :: 54321 typ host"),
                ("typ srflx", f"candidate:8 1 UDP 1686052607 {PEER_LAN_IP} 54321 typ srflx raddr {PEER_LAN_IP} rport 54321"),
                ("typ relay", f"candidate:9 1 UDP 41885439 {PEER_LAN_IP} 54321 typ relay raddr {PEER_LAN_IP} rport 54321"),
                ("typ prflx", f"candidate:10 1 UDP 1853824767 {PEER_LAN_IP} 54321 typ prflx raddr {PEER_LAN_IP} rport 54321"),
                ("TCP candidate", f"candidate:11 1 TCP 1518280447 {PEER_LAN_IP} 9 typ host tcptype active"),
                ("unparsable candidate", "not a valid candidate line"),
            ]

            for label, cand in cand_forwarded:
                fake.clear()
                expected = json.dumps({"type": "webrtc/candidate", "value": cand})
                res = loop.run_until_complete(drive_ws(
                    server.app, "/ws", "src=c1_sub",
                    [expected], headers=auth_hdr, peer=PEER_LAN_IP,
                ))
                check(
                    f"AC-037 LAN on forwards candidate ({label})",
                    fake.ws_messages == [("text", expected)] and res["close_code"] != 1008,
                    f"msgs={fake.ws_messages!r} res={res!r}",
                )

            for label, cand in cand_dropped:
                fake.clear()
                res = loop.run_until_complete(drive_ws(
                    server.app, "/ws", "src=c1_sub",
                    [json.dumps({"type": "webrtc/candidate", "value": cand})],
                    headers=auth_hdr, peer=PEER_LAN_IP,
                ))
                check(
                    f"AC-037 LAN on drops candidate ({label})",
                    res["accepted"] and fake.ws_messages == [] and res["close_code"] != 1008,
                    f"msgs={fake.ws_messages!r} res={res!r}",
                )

            loop.close()
        finally:
            fake.stop()


def _child_lan_classification():
    import go2rtc as g2mod

    ifaces = {"127.0.0.1", "10.1.2.3", "172.16.0.5", "172.31.255.1", "192.168.1.159", "100.64.0.1", "203.0.113.7"}
    cases = [
        ("127.0.0.1", False),
        ("0.0.0.0", False),
        ("10.1.2.3", True),
        ("172.16.0.5", True),
        ("172.31.255.1", True),
        ("192.168.1.159", True),
        ("172.15.0.1", False),
        ("172.32.0.1", False),
        ("100.64.0.1", False),
        ("100.101.102.103", False),
        ("169.254.1.1", False),
        ("203.0.113.7", False),
        ("8.8.8.8", False),
        ("not-an-ip", False),
    ]
    for addr, want in cases:
        got = g2mod.lan_state(addr, ifaces)
        check(f"AC-039 lan_state({addr!r}, ifaces) is {want}", got is want, repr(got))
    check("AC-039 lan_state(192.168.1.159, empty) is False", g2mod.lan_state("192.168.1.159", set()) is False)


def _child_secret_unset():
    import appsecret

    check("unset precondition: appsecret disabled", not appsecret.enabled())

    streams_payload = {
        "c1_sub": {"producers": [{"id": 1}], "consumers": []},
        "c1_main": {"producers": [{"id": 2}], "consumers": []},
    }
    fake = FakeGo2rtcServer(
        tcp_host="127.0.0.1",
        tcp_port=0,
        expected_auth=None,
        require_origin=False,
        streams_payload=streams_payload,
    )
    fake.start()
    try:
        server, g2, _g2m, _aa, _s = _setup_app_with_fake(streams_payload, api_port=fake.bound_port)

        fake.clear()
        check("unset: up() True over TCP", g2.up() is True)
        req = fake.http_requests[-1] if fake.http_requests else {}
        check(
            "unset: _get sends NO Authorization header",
            "authorization" not in req.get("headers", {}),
            repr(req.get("headers", {})),
        )
        st = g2.status()
        check("unset: status() returns public names", set(st.keys()) >= {"c1_sub", "c1_main"}, repr(list(st.keys())))

        loop = asyncio.new_event_loop()
        raw_msgs = [
            json.dumps({"type": "mse", "value": "avc1"}),
            json.dumps({"type": "webrtc/offer", "value": "v=0\r\na=candidate:1 1 UDP 1 192.168.1.77 5000 typ host\r\n"}),
            json.dumps({"type": "webrtc/candidate", "value": "candidate:1 1 UDP 1 192.168.1.77 5000 typ host"}),
            json.dumps({"type": "mjpeg", "value": ""}),
            json.dumps({"type": "hls", "value": ""}),
            json.dumps({"type": "mp4", "value": ""}),
            b"\x01\x02\x03raw",
        ]
        fake.clear()
        res = loop.run_until_complete(drive_ws(
            server.app, "/ws", "src=c1_sub", raw_msgs, headers=[],
        ))
        check(
            "unset: ws_proxy connects over TCP with NO Authorization header",
            len(fake.ws_connections) == 1
            and fake.ws_connections[0]["src"] == "c1_sub"
            and "authorization" not in fake.ws_connections[0]["headers"],
            repr(fake.ws_connections),
        )
        # U-102 / AC-040: the filter also applies with the secret unset. The peer is 127.0.0.1, so the candidate
        # (another address) is dropped, as are mjpeg/hls/mp4 and binary; the offer loses its a=candidate line.
        expected = [
            ("text", json.dumps({"type": "mse", "value": "avc1"})),
            ("text", json.dumps({"type": "webrtc/offer", "value": "v=0\r\n"})),
        ]
        check(
            "unset: ws_proxy forwards only mse and the offer without a=candidate, socket stays open",
            fake.ws_messages == expected and res["accepted"] and res["close_code"] != 1008,
            f"got={fake.ws_messages!r}",
        )
        loop.close()
    finally:
        fake.stop()


def main():
    if len(sys.argv) == 3 and sys.argv[1] == "--child":
        child_main(sys.argv[2])
        n = sum(PASS)
        print(f"CHILD {sys.argv[2]}: {n}/{len(PASS)} passed")
        sys.exit(0 if n == len(PASS) else 1)

    print("=== U-16 go2rtc unix socket calls & /ws signalling filter ===")

    # Static AC-038 check on server.py src barrier
    srv_text = (APP / "server.py").read_text(encoding="utf-8")
    check(
        "AC-038 server.py keeps [A-Za-z0-9_]+ src regex",
        "[A-Za-z0-9_]+" in srv_text,
    )
    check(
        "AC-038 server.py checks desired_streams membership",
        "desired_streams" in srv_text,
    )

    modes = [
        ("secret_lan_off", {"SENTINEL_APP_SECRET": TEST_SECRET, "SENTINEL_WEBRTC_BIND": "127.0.0.1"}),
        ("secret_lan_on", {"SENTINEL_APP_SECRET": TEST_SECRET, "SENTINEL_WEBRTC_BIND": LAN_IP}),
        ("lan_classification", {"SENTINEL_APP_SECRET": TEST_SECRET, "SENTINEL_WEBRTC_BIND": "127.0.0.1"}),
        ("secret_unset", {}),
    ]
    all_ok = True
    for mode, env_extra in modes:
        with tempfile.TemporaryDirectory(prefix=f"se-u16-{mode}-") as td:
            r = run_child(mode, env_extra, Path(td))
            print(f"--- {mode} (rc={r.returncode}) ---")
            for line in r.stdout.splitlines():
                print(line)
            if r.stderr.strip():
                print(r.stderr.strip()[-600:])
            if r.returncode != 0:
                all_ok = False

    n = sum(PASS)
    print(f"=== parent checks: {n}/{len(PASS)} passed; overall={'PASS' if all_ok and n == len(PASS) else 'FAIL'} ===")
    sys.exit(0 if all_ok and n == len(PASS) else 1)


if __name__ == "__main__":
    main()
