"""macOS integration tests for go2rtc exposure with SENTINEL_APP_SECRET set (docs/mac/PLAN.md U-18,
docs/mac/SPEC.md AC-015, AC-031..AC-034, AC-036, AC-039, AC-110, M-005, W-006).

Runs cleanly with NO arguments (defaults to `--encoder libx264`; optional `--encoder videotoolbox`):

   .venv/bin/python3 tools/mac_it_go2rtc_auth.py
   .venv/bin/python3 tools/mac_it_go2rtc_auth.py --encoder videotoolbox

Uses scratch directories under /private/tmp and random free non-default ports. Never touches data/,
the real recorder, or default ports (8007, 1984, 8554, 8555). Prints `MEASURED lan_off_secret ...`
and ends with `N/N passed`.
"""
import argparse
import asyncio
import base64
import http.client
import ipaddress
import json
import os
import re
import secrets
import shutil
import signal
import socket
import stat
import struct
import subprocess
import sys
import tempfile
import time
import urllib.parse
from pathlib import Path

HERE = Path(__file__).resolve()
ROOT = HERE.parent.parent
APP = ROOT / "app"
VECTORS_LISTENERS = ROOT / "tools" / "vectors" / "listeners.json"

FORBIDDEN_PORTS = {
    8007, 1984, 8554, 8555, 8081, 1990, 1994, 8654, 8656, 8664, 8665, 18007, 18555,
}
SYNTH_SECRET = "u18-go2rtc-secret-" + "K9m2P4r6" * 4   # 50 chars, synthetic test secret only
SYNTH_DVR_USER = "riguser"
SYNTH_DVR_PASS = "rigpass-7f3a!"   # includes URL-special char to also verify quoted form absent from argv

_RFC1918 = (
    ipaddress.IPv4Network("10.0.0.0/8"),
    ipaddress.IPv4Network("172.16.0.0/12"),
    ipaddress.IPv4Network("192.168.0.0/16"),
)

PASS = []


def check(name, ok, extra=""):
    PASS.append(bool(ok))
    extra = " ".join(str(extra).split())[:300]
    print(("PASS " if ok else "FAIL ") + name + (f"  [{extra}]" if extra and not ok else ""))


def finish():
    print(f"{sum(PASS)}/{len(PASS)} passed")
    sys.exit(0 if PASS and all(PASS) else 1)


def resolve_go2rtc_bin() -> tuple[Path | None, str | None]:
    """Return (path, error). Explicit SENTINEL_GO2RTC_BIN / SENTINEL_GO2RTC fails fast if missing."""
    for env_key in ("SENTINEL_GO2RTC_BIN", "SENTINEL_GO2RTC"):
        val = os.environ.get(env_key)
        if val:
            p = Path(val)
            if p.is_file():
                return p, None
            return None, f"{env_key} points to nonexistent file: {val}"
    cand = ROOT / "bin" / "go2rtc"
    if cand.is_file():
        return cand, None
    return None, f"go2rtc binary not found at {cand}"


def free_port(exclude=FORBIDDEN_PORTS) -> int:
    for _ in range(100):
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
            s.bind(("127.0.0.1", 0))
            port = s.getsockname()[1]
        if port not in exclude:
            return port
    raise RuntimeError("could not allocate a free non-default port")


def ffmpeg_has_encoder(ffmpeg_bin: str, enc_name: str) -> bool:
    try:
        r = subprocess.run(
            [ffmpeg_bin, "-hide_banner", "-encoders"],
            capture_output=True, text=True, timeout=10,
        )
        return any(re.search(rf"\b{re.escape(enc_name)}\b", line) for line in r.stdout.splitlines())
    except (OSError, subprocess.SubprocessError):
        return False


def primary_lan_ipv4() -> str | None:
    """Return a local non-loopback RFC 1918 IPv4 address if one exists."""
    try:
        out = subprocess.check_output(["ifconfig"], stderr=subprocess.DEVNULL, timeout=3)
    except (OSError, subprocess.SubprocessError):
        return None
    for m in re.finditer(r"\binet\s+(\d+\.\d+\.\d+\.\d+)\b", out.decode("utf-8", errors="ignore")):
        try:
            ip = ipaddress.IPv4Address(m.group(1))
        except ValueError:
            continue
        if any(ip in net for net in _RFC1918):
            return str(ip)
    return None


def parse_ps(text: str) -> list[tuple[int, int, str]]:
    rows = []
    for line in text.splitlines():
        parts = line.strip().split(None, 2)
        if len(parts) < 3 or not (parts[0].isdigit() and parts[1].isdigit()):
            continue
        rows.append((int(parts[0]), int(parts[1]), parts[2]))
    return rows


def collect_descendants(rows: list[tuple[int, int, str]], root_pid: int) -> list[tuple[int, int, str]]:
    by_pid = {}
    children = {}
    for pid, ppid, args in rows:
        by_pid[pid] = (pid, ppid, args)
        children.setdefault(ppid, []).append(pid)
    visited = set()
    stack = [root_pid]
    out = []
    while stack:
        pid = stack.pop()
        if pid in visited:
            continue
        visited.add(pid)
        if pid in by_pid:
            out.append(by_pid[pid])
        for c in children.get(pid, ()):
            if c not in visited:
                stack.append(c)
    return out


def scan_argv_secrets(root_pid: int, secrets_map: dict[str, str]) -> list[tuple[int, str]]:
    out = subprocess.check_output(["ps", "-ww", "-axo", "pid,ppid,args"], stderr=subprocess.DEVNULL, timeout=5)
    rows = parse_ps(out.decode("utf-8", errors="replace"))
    hits = []
    for pid, _ppid, args in collect_descendants(rows, root_pid):
        for label, token in secrets_map.items():
            if token and token in args:
                hits.append((pid, label))
    return hits


def _assert_pid_alive(pid: int) -> None:
    try:
        os.kill(pid, 0)
    except OSError as exc:
        raise RuntimeError(f"PID {pid} is not alive: {exc}") from exc


def lsof_inet_sockets(pid: int) -> tuple[list[tuple[str, str, int]], list[str]]:
    """Return (listeners, connected_udp) for pid. Fails loudly if pid is dead or lsof errors."""
    _assert_pid_alive(pid)
    r = subprocess.run(
        ["lsof", "-nP", "-a", "-p", str(pid), "-iTCP", "-iUDP", "-FpfnPT"],
        capture_output=True, text=True, timeout=5,
    )
    if r.returncode not in (0, 1) or (r.returncode == 1 and r.stderr.strip()):
        raise RuntimeError(f"lsof failed for pid {pid} (rc={r.returncode}): {r.stderr.strip()}")
    recs, rec = [], None
    for ln in r.stdout.splitlines():
        t, v = ln[:1], ln[1:]
        if t == "f":
            rec = {"state": None}
            recs.append(rec)
        elif rec is not None and t == "P":
            rec["proto"] = v.lower()
        elif rec is not None and t == "n":
            rec["name"] = v
        elif rec is not None and t == "T" and v.startswith("ST="):
            rec["state"] = v[3:]
    listeners = []
    connected_udp = []
    for rec in recs:
        name = rec.get("name", "")
        if not name:
            continue
        proto = rec.get("proto")
        if "->" in name:
            if proto == "udp":
                connected_udp.append(name)
            continue
        if proto == "tcp" and rec.get("state") != "LISTEN":
            continue
        addr, _, port = name.rpartition(":")
        if port.isdigit():
            listeners.append((proto, addr.strip("[]"), int(port)))
    return sorted(set(listeners)), sorted(set(connected_udp))


def lsof_inet_listeners(pid: int) -> list[tuple[str, str, int]]:
    listeners, _ = lsof_inet_sockets(pid)
    return listeners


def lsof_unix_paths(pid: int, suffix: str = "g.sock") -> list[str]:
    _assert_pid_alive(pid)
    r = subprocess.run(
        ["lsof", "-U", "-a", "-p", str(pid), "-Fn"],
        capture_output=True, text=True, timeout=5,
    )
    if r.returncode not in (0, 1) or (r.returncode == 1 and r.stderr.strip()):
        raise RuntimeError(f"lsof -U failed for pid {pid} (rc={r.returncode}): {r.stderr.strip()}")
    paths = []
    for ln in r.stdout.splitlines():
        if ln.startswith("n") and ln[1:].endswith(suffix):
            paths.append(ln[1:])
    return sorted(set(paths))


def nettop_udp_bytes_out(pid: int) -> tuple[bool, int | None, object]:
    if not shutil.which("nettop"):
        return False, None, "nettop not available"
    try:
        r = subprocess.run(
            ["nettop", "-p", str(pid), "-m", "udp", "-L", "1", "-x"],
            capture_output=True, text=True, timeout=10,
        )
    except Exception as exc:
        return False, None, f"nettop failed: {exc}"
    if r.returncode != 0:
        return False, None, f"nettop exited {r.returncode}: {r.stderr.strip()}"
    lines = [ln for ln in r.stdout.splitlines() if ln.strip()]
    if not lines:
        return False, None, "nettop returned no output"
    header = lines[0].split(",")
    try:
        idx_out = header.index("bytes_out")
    except ValueError:
        return False, None, f"unexpected nettop header: {lines[0]}"
    rows = []
    total = 0
    for line in lines[1:]:
        cols = line.split(",")
        if len(cols) <= idx_out:
            continue
        raw = cols[idx_out].strip()
        if not raw:
            continue
        try:
            val = int(raw)
        except ValueError:
            continue
        total += val
        rows.append((cols[1] if len(cols) > 1 else "", val))
    return True, total, rows


def parse_bmff_box_types(buf: bytes) -> list[bytes]:
    """Walk top-level ISO BMFF box headers in buf and return the 4CC types found."""
    types = []
    off = 0
    n = len(buf)
    while off + 8 <= n:
        size, btype = struct.unpack(">I4s", buf[off:off + 8])
        if size == 1:
            if off + 16 > n:
                break
            size = struct.unpack(">Q", buf[off + 8:off + 16])[0]
            if size < 16:
                break
        elif size == 0:
            types.append(btype)
            break
        elif size < 8:
            break
        if off + size > n:
            break
        types.append(btype)
        off += size
    return types


class _UnixConn(http.client.HTTPConnection):
    def __init__(self, sock_path: str, timeout: float = 5.0):
        super().__init__("localhost", timeout=timeout)
        self._sock_path = sock_path

    def connect(self):
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.settimeout(self.timeout)
        s.connect(self._sock_path)
        self.sock = s


def unix_get(sock_path: str, path: str, auth_header: str | None = None, timeout: float = 5.0) -> tuple[int, bytes]:
    conn = _UnixConn(sock_path, timeout=timeout)
    try:
        headers = {}
        if auth_header is not None:
            headers["Authorization"] = auth_header
        conn.request("GET", path, headers=headers)
        resp = conn.getresponse()
        body = resp.read()
        return resp.status, body
    finally:
        conn.close()


def basic_header(user: str, password: str) -> str:
    tok = base64.b64encode(f"{user}:{password}".encode("utf-8")).decode("ascii")
    return f"Basic {tok}"


async def unix_ws_status(sock_path: str, path: str, auth_header: str | None = None, timeout: float = 5.0) -> int:
    import websockets
    headers = {}
    if auth_header is not None:
        headers["Authorization"] = auth_header
    try:
        async with websockets.unix_connect(
            sock_path,
            f"ws://localhost{path}",
            additional_headers=headers,
            origin="http://localhost",
            open_timeout=timeout,
            max_size=None,
        ):
            return 101
    except Exception as exc:
        resp = getattr(exc, "response", None)
        if resp is not None and hasattr(resp, "status_code"):
            return int(resp.status_code)
        code = getattr(exc, "status_code", None)
        if code is not None:
            return int(code)
        raise


def rtsp_send(port: int, method: str, path: str, timeout: float = 3.0) -> str:
    req = (
        f"{method} rtsp://127.0.0.1:{port}{path} RTSP/1.0\r\n"
        f"CSeq: 1\r\n"
        f"User-Agent: u18-test\r\n"
        f"\r\n"
    ).encode("ascii")
    with socket.create_connection(("127.0.0.1", port), timeout=timeout) as s:
        s.settimeout(timeout)
        s.sendall(req)
        data = s.recv(4096).decode("latin1", errors="replace")
    return data.splitlines()[0] if data else ""


def rtsp_status_code(status_line: str) -> int | None:
    m = re.match(r"RTSP/\d\.\d\s+(\d{3})\b", status_line)
    return int(m.group(1)) if m else None


MINIMAL_OFFER_SDP = "\r\n".join([
    "v=0",
    "o=- 42 2 IN IP4 127.0.0.1",
    "s=-",
    "t=0 0",
    "a=group:BUNDLE 0",
    "a=extmap-allow-mixed",
    "a=msid-semantic: WMS",
    "m=video 9 UDP/TLS/RTP/SAVPF 96",
    "c=IN IP4 0.0.0.0",
    "a=rtcp:9 IN IP4 0.0.0.0",
    "a=ice-ufrag:u180",
    "a=ice-pwd:u180testpassword0123456789",
    "a=ice-options:trickle",
    "a=fingerprint:sha-256 " + ":".join(["00"] * 32),
    "a=setup:actpass",
    "a=mid:0",
    "a=recvonly",
    "a=rtcp-mux",
    "a=rtpmap:96 H264/90000",
    "",
])


def parse_ice_candidates(text: str) -> list[tuple[str, str]]:
    """Return all (ip, typ) pairs from SDP/candidate text (handles multiple candidates per line)."""
    return re.findall(r"candidate:\S+\s+\d+\s+\S+\s+\d+\s+(\S+)\s+\d+\s+typ\s+(\S+)", text)


def wait_http_api(port: int, path: str = "/api/status", timeout: float = 15.0) -> bool:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            conn = http.client.HTTPConnection("127.0.0.1", port, timeout=1.0)
            conn.request("GET", path)
            r = conn.getresponse()
            r.read()
            conn.close()
            if r.status < 500:
                return True
        except Exception:
            time.sleep(0.15)
    return False


async def ws_send_offer_expect_dropped(url: str, headers: dict, timeout: float = 2.0) -> bool:
    """Connect to backend /ws, send webrtc/offer; verify no webrtc/answer or webrtc/candidate returns."""
    import websockets
    async with websockets.connect(url, additional_headers=headers, open_timeout=5.0, max_size=None) as ws:
        await ws.send(json.dumps({"type": "webrtc/offer", "value": MINIMAL_OFFER_SDP}))
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            rem = max(0.1, deadline - time.monotonic())
            try:
                msg = await asyncio.wait_for(ws.recv(), timeout=rem)
            except asyncio.TimeoutError:
                return True
            if isinstance(msg, str) and "webrtc/" in msg:
                return False
        return True


def start_fake_rtsp_camera(go2rtc_bin: Path, scratch: Path, ffmpeg_bin: str, enc_flag: str):
    """Start a scratch go2rtc acting as a synthetic camera (no real DVR)."""
    used = set(FORBIDDEN_PORTS)
    cam_api = free_port(used)
    used.add(cam_api)
    cam_rtsp = free_port(used)
    used.add(cam_rtsp)
    cam_webrtc = free_port(used)
    src = (
        f"exec:{ffmpeg_bin} -re -f lavfi -i testsrc=size=160x120:rate=10 "
        f"-an -c:v {enc_flag} -pix_fmt yuv420p -g 10 "
        + ("-preset ultrafast -tune zerolatency " if enc_flag == "libx264" else "-realtime 1 ")
        + "-f rtsp {output}"
    )
    cfg = (
        f'api:\n  listen: "127.0.0.1:{cam_api}"\n'
        f'rtsp:\n  listen: "127.0.0.1:{cam_rtsp}"\n'
        f'webrtc:\n  listen: "127.0.0.1:{cam_webrtc}"\n'
        f"  ice_servers: []\n"
        f"log:\n  level: info\n"
        f"streams:\n"
        f"  cam1_main: {json.dumps(src)}\n"
        f"  cam1_sub: {json.dumps(src)}\n"
    )
    cfg_path = scratch / "fake_cam.yaml"
    log_path = scratch / "fake_cam.log"
    cfg_path.write_text(cfg, encoding="utf-8")
    log_f = open(log_path, "wb")
    proc = subprocess.Popen(
        [str(go2rtc_bin), "-config", str(cfg_path)],
        stdout=log_f, stderr=subprocess.STDOUT, start_new_session=True,
    )
    return proc, log_f, cam_api, cam_rtsp


def stop_proc(proc, log_f=None):
    try:
        if proc is not None:
            try:
                os.killpg(proc.pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
            if proc.poll() is None:
                try:
                    proc.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    try:
                        os.killpg(proc.pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
                    proc.wait(timeout=5)
    finally:
        if log_f is not None:
            log_f.close()


def _direct_webrtc_offer_candidates(api_port: int, stream: str) -> str:
    async def _offer():
        import websockets
        uri = f"ws://127.0.0.1:{api_port}/api/ws?src={urllib.parse.quote(stream)}"
        async with websockets.connect(uri, open_timeout=5.0) as ws:
            await ws.send(json.dumps({"type": "webrtc/offer", "value": MINIMAL_OFFER_SDP}))
            text = []
            got_answer = False
            deadline = time.monotonic() + 5.0
            while time.monotonic() < deadline:
                wait_s = 0.8 if got_answer else max(0.1, deadline - time.monotonic())
                try:
                    raw = await asyncio.wait_for(ws.recv(), timeout=wait_s)
                except asyncio.TimeoutError:
                    break
                msg = json.loads(raw)
                if msg.get("type") in ("webrtc/answer", "webrtc/candidate"):
                    text.append(msg.get("value", ""))
                    if msg.get("type") == "webrtc/answer":
                        got_answer = True
            return "\n".join(text)
    return asyncio.run(_offer())


def run_direct_lo0_filter_test(go2rtc_bin: Path, scratch: Path, ffmpeg_bin: str, enc_flag: str):
    """AC-015 d: direct go2rtc config with filters.interfaces=[lo0] returns only 127.0.0.1 host candidates."""
    used = set(FORBIDDEN_PORTS)
    api_port = free_port(used)
    used.add(api_port)
    rtsp_port = free_port(used)
    used.add(rtsp_port)
    webrtc_port = free_port(used)
    src = (
        f"exec:{ffmpeg_bin} -re -f lavfi -i testsrc=size=160x120:rate=5 "
        f"-an -c:v {enc_flag} -pix_fmt yuv420p -g 5 "
        + ("-preset ultrafast -tune zerolatency " if enc_flag == "libx264" else "-realtime 1 ")
        + "-f rtsp {output}"
    )
    cfg = (
        f'api:\n  listen: "127.0.0.1:{api_port}"\n'
        f'rtsp:\n  listen: "127.0.0.1:{rtsp_port}"\n'
        f'webrtc:\n  listen: "127.0.0.1:{webrtc_port}"\n'
        f"  ice_servers: []\n"
        f'  candidates: ["127.0.0.1:{webrtc_port}"]\n'
        f"  filters:\n"
        f'    networks: ["udp4", "tcp4"]\n'
        f'    interfaces: ["lo0"]\n'
        f"log:\n  level: info\n"
        f"streams:\n"
        f"  u18_lo0: {json.dumps(src)}\n"
    )
    cfg_path = scratch / "direct_lo0.yaml"
    log_path = scratch / "direct_lo0.log"
    cfg_path.write_text(cfg, encoding="utf-8")
    log_f = open(log_path, "wb")
    proc = subprocess.Popen(
        [str(go2rtc_bin), "-config", str(cfg_path)],
        stdout=log_f, stderr=subprocess.STDOUT, start_new_session=True,
    )
    try:
        up = wait_http_api(api_port, "/api", timeout=10.0)
        check("AC-015 d (direct lo0 filter): go2rtc starts", up)
        if not up:
            return
        sdp_text = _direct_webrtc_offer_candidates(api_port, "u18_lo0")
        cands = parse_ice_candidates(sdp_text)
        check("AC-015 d (direct lo0 filter): returned at least one candidate", len(cands) > 0, repr(sdp_text[:200]))
        bad = [c for c in cands if c != ("127.0.0.1", "host")]
        check("AC-015 d (direct lo0 filter): all candidates are 127.0.0.1 host only",
              len(cands) > 0 and bad == [], f"cands={cands}")
    finally:
        stop_proc(proc, log_f)


def run_direct_lan_on_filter_test(go2rtc_bin: Path, scratch: Path, ffmpeg_bin: str, enc_flag: str):
    """AC-036: direct go2rtc config bound/filtered to primary RFC1918 LAN IP returns only LAN host candidates."""
    lan_ip = primary_lan_ipv4()
    if not lan_ip:
        print("NOTE: skipped LAN-on (no non-loopback IPv4 interface)")
        return
    used = set(FORBIDDEN_PORTS)
    api_port = free_port(used)
    used.add(api_port)
    rtsp_port = free_port(used)
    used.add(rtsp_port)
    webrtc_port = free_port(used)
    src = (
        f"exec:{ffmpeg_bin} -re -f lavfi -i testsrc=size=160x120:rate=5 "
        f"-an -c:v {enc_flag} -pix_fmt yuv420p -g 5 "
        + ("-preset ultrafast -tune zerolatency " if enc_flag == "libx264" else "-realtime 1 ")
        + "-f rtsp {output}"
    )
    cfg = (
        f'api:\n  listen: "127.0.0.1:{api_port}"\n'
        f'rtsp:\n  listen: "127.0.0.1:{rtsp_port}"\n'
        f'webrtc:\n  listen: "{lan_ip}:{webrtc_port}"\n'
        f"  ice_servers: []\n"
        f'  candidates: ["{lan_ip}:{webrtc_port}"]\n'
        f"  filters:\n"
        f'    networks: ["udp4", "tcp4"]\n'
        f'    ips: ["{lan_ip}"]\n'
        f"log:\n  level: info\n"
        f"streams:\n"
        f"  u18_lan: {json.dumps(src)}\n"
    )
    cfg_path = scratch / "direct_lan.yaml"
    log_path = scratch / "direct_lan.log"
    cfg_path.write_text(cfg, encoding="utf-8")
    log_f = open(log_path, "wb")
    proc = subprocess.Popen(
        [str(go2rtc_bin), "-config", str(cfg_path)],
        stdout=log_f, stderr=subprocess.STDOUT, start_new_session=True,
    )
    try:
        up = wait_http_api(api_port, "/api", timeout=10.0)
        check("AC-036 (LAN on): go2rtc starts bound to LAN IP", up)
        if not up:
            return
        sdp_text = _direct_webrtc_offer_candidates(api_port, "u18_lan")
        cands = parse_ice_candidates(sdp_text)
        check("AC-036 (LAN on): returned at least one candidate", len(cands) > 0, repr(sdp_text[:200]))
        bad = [c for c in cands if c != (lan_ip, "host")]
        check("AC-036 (LAN on): all candidates are matching LAN IP host only (no 127.0.0.1/srflx/relay)",
              len(cands) > 0 and bad == [], f"lan_ip={lan_ip} cands={cands}")
    finally:
        stop_proc(proc, log_f)


def run_exec_standin_fmp4(go2rtc_bin: Path, scratch: Path, ffmpeg_bin: str, enc_flag: str):
    """AC-015 e: exec: stand-in source produces valid ISO BMFF fMP4 through unix socket /api/ws."""
    import websockets
    sock_dir = scratch / "execsock"
    sock_dir.mkdir(mode=0o700, exist_ok=True)
    sock_path = str(sock_dir / "g.sock")
    used = set(FORBIDDEN_PORTS)
    rtsp_port = free_port(used)
    used.add(rtsp_port)
    webrtc_port = free_port(used)
    api_pw = "u18-exec-pw-" + secrets.token_hex(8)
    src = (
        f"exec:{ffmpeg_bin} -re -f lavfi -i testsrc=size=160x120:rate=10 "
        f"-an -c:v {enc_flag} -pix_fmt yuv420p -g 10 "
        + ("-preset ultrafast -tune zerolatency " if enc_flag == "libx264" else "-realtime 1 ")
        + "-f rtsp {output}"
    )
    cfg = (
        f'api:\n  listen: ""\n'
        f"  unix_listen: {json.dumps(sock_path)}\n"
        f'  username: "sentinel"\n'
        f"  password: {json.dumps(api_pw)}\n"
        f"  local_auth: true\n"
        f'  allow_paths: ["/api/streams", "/api/ws"]\n'
        f'rtsp:\n  listen: "127.0.0.1:{rtsp_port}"\n'
        f'webrtc:\n  listen: "127.0.0.1:{webrtc_port}"\n'
        f"  ice_servers: []\n"
        f"log:\n  level: info\n"
        f"streams:\n"
        f"  u18_exec_stream: {json.dumps(src)}\n"
    )
    cfg_path = scratch / "exec_standin.yaml"
    log_path = scratch / "exec_standin.log"
    cfg_path.write_text(cfg, encoding="utf-8")
    log_f = open(log_path, "wb")
    proc = subprocess.Popen(
        [str(go2rtc_bin), "-config", str(cfg_path)],
        stdout=log_f, stderr=subprocess.STDOUT, umask=0o077, start_new_session=True,
    )
    try:
        deadline = time.monotonic() + 10.0
        ready = False
        while time.monotonic() < deadline:
            try:
                st, _ = unix_get(sock_path, "/api/streams", basic_header("sentinel", api_pw), timeout=1.0)
                if st == 200:
                    ready = True
                    break
            except Exception:
                time.sleep(0.1)
        check(f"AC-015 e (exec stand-in, {enc_flag}): go2rtc up on unix socket", ready)
        if not ready:
            return

        async def _fetch():
            async with websockets.unix_connect(
                sock_path,
                "ws://localhost/api/ws?src=u18_exec_stream",
                additional_headers={"Authorization": basic_header("sentinel", api_pw)},
                origin="http://localhost",
                open_timeout=5.0,
                max_size=None,
            ) as ws:
                await ws.send(json.dumps({
                    "type": "mse",
                    "value": "avc1.640029,avc1.64002A,avc1.640033,hvc1.1.6.L153.B0",
                }))
                total = 0
                seen_boxes: set[bytes] = set()
                end = time.monotonic() + 12.0
                while time.monotonic() < end:
                    try:
                        m = await asyncio.wait_for(ws.recv(), timeout=max(0.1, end - time.monotonic()))
                    except asyncio.TimeoutError:
                        break
                    if isinstance(m, bytes):
                        total += len(m)
                        seen_boxes.update(parse_bmff_box_types(m))
                        has_init = b"ftyp" in seen_boxes or b"moov" in seen_boxes
                        has_frag = b"moof" in seen_boxes or b"mdat" in seen_boxes
                        if has_init and has_frag and total > 512:
                            return True, total, sorted(b.decode("latin1") for b in seen_boxes)
                return False, total, sorted(b.decode("latin1") for b in seen_boxes)

        ok, nbytes, boxes = asyncio.run(_fetch())
        check(f"AC-015 e (exec stand-in, {enc_flag}): produces valid fMP4 boxes over /api/ws",
              ok, f"bytes={nbytes} boxes={boxes}")
    finally:
        stop_proc(proc, log_f)
        shutil.rmtree(sock_dir, ignore_errors=True)


def run_socket_len_boundary(go2rtc_bin: Path, scratch: Path):
    """AC-033: 103-byte unix socket path starts; 104-byte path is refused BEFORE spawn."""
    # _make_socket_dir() creates `<tempdir>/se-<8 hex>/g.sock` -> 1 + 11 + 1 + 6 = 19 bytes added.
    for total_len, expect_start in ((103, True), (104, False)):
        base_len = total_len - 19
        prefix = str(scratch) + "/"
        pad_len = base_len - len(prefix)
        if pad_len < 1:
            check(f"AC-033 socket path len={total_len}: pad fits", False, f"prefix={len(prefix)} base={base_len}")
            continue
        tmp_base = Path(prefix + ("a" * pad_len))
        tmp_base.mkdir(parents=True, exist_ok=True)
        data_dir = scratch / f"len{total_len}_data"
        data_dir.mkdir(mode=0o700, exist_ok=True)
        env = {k: v for k, v in os.environ.items() if not k.startswith("SENTINEL_")}
        env.update(
            SENTINEL_DATA=str(data_dir),
            SENTINEL_APP_SECRET=SYNTH_SECRET,
            SENTINEL_GO2RTC=str(go2rtc_bin),
            SENTINEL_WEBRTC_BIND="127.0.0.1",
            SENTINEL_WEBRTC_PORT=str(free_port()),
            TMPDIR=str(tmp_base),
            PYTHONDONTWRITEBYTECODE="1",
        )
        code = f"""
import json, sys
sys.path.insert(0, {str(APP)!r})
import go2rtc
from settings import Settings
s = Settings()
g = go2rtc.Go2rtc(lambda: s)
try:
    g._spawn()
    sp = g.socket_path()
    out = {{
        "spawned": g.proc is not None,
        "up": g.up() if g.proc is not None else False,
        "sock_len": len(sp.encode("utf-8")) if sp else None,
    }}
    print(json.dumps(out))
finally:
    g.stop()
"""
        r = subprocess.run([sys.executable, "-c", code], env=env, capture_output=True, text=True, timeout=25)
        if r.returncode != 0:
            check(f"AC-033 socket path len={total_len}", False, r.stderr[-250:])
            continue
        info = json.loads(r.stdout.strip().splitlines()[-1])
        if expect_start:
            check("AC-033: 103-byte socket path starts and answers /api/streams",
                  info["spawned"] and info["up"] and info["sock_len"] == 103, repr(info))
        else:
            refused_msg = ("refusing to start" in r.stderr) or ("invalid socket directory" in r.stderr)
            check("AC-033: 104-byte socket path refused before spawn (no go2rtc process + refusal logged)",
                  (not info["spawned"]) and (not info["up"]) and refused_msg,
                  f"info={info} stderr={r.stderr.strip()!r}")


def run_squatted_rtsp_test(go2rtc_bin: Path, scratch: Path):
    """AC-034: squatted RTSP port causes backend to kill go2rtc and respawn on a different port."""
    data_dir = scratch / "squat_data"
    data_dir.mkdir(mode=0o700, exist_ok=True)
    squat_sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    squat_sock.bind(("127.0.0.1", 0))
    squat_sock.listen(4)
    squat_port = squat_sock.getsockname()[1]
    used = set(FORBIDDEN_PORTS) | {squat_port}
    free_alt = free_port(used)
    used.add(free_alt)
    webrtc_port = free_port(used)
    try:
        env = {k: v for k, v in os.environ.items() if not k.startswith("SENTINEL_")}
        env.update(
            SENTINEL_DATA=str(data_dir),
            SENTINEL_APP_SECRET=SYNTH_SECRET,
            SENTINEL_GO2RTC=str(go2rtc_bin),
            SENTINEL_WEBRTC_BIND="127.0.0.1",
            SENTINEL_WEBRTC_PORT=str(webrtc_port),
            TMPDIR=str(scratch),
            PYTHONDONTWRITEBYTECODE="1",
        )
        code = f"""
import json, sys
sys.path.insert(0, {str(APP)!r})
import go2rtc
from settings import Settings
ports = iter([{squat_port}, {free_alt}])
picked = []
def fake_pick():
    p = next(ports)
    picked.append(p)
    return p
go2rtc._pick_rtsp_port = fake_pick
s = Settings()
g = go2rtc.Go2rtc(lambda: s)
try:
    g._spawn()
    pid = g.proc.pid if g.proc else None
    listeners = sorted(go2rtc._listener_pids(picked[-1])) if picked else []
    print(json.dumps({{
        "picked": picked,
        "up": g.up(),
        "pid": pid,
        "final_port_listeners": listeners,
        "active_rtsp": go2rtc._active_rtsp_port,
    }}))
finally:
    g.stop()
"""
        r = subprocess.run([sys.executable, "-c", code], env=env, capture_output=True, text=True, timeout=30)
        if r.returncode != 0:
            check("AC-034: squatted RTSP port respawn", False, r.stderr[-250:])
            return
        info = json.loads(r.stdout.strip().splitlines()[-1])
        check("AC-034: squatted RTSP port detected and respawned on new port",
              info["picked"] == [squat_port, free_alt]
              and info["up"]
              and info["active_rtsp"] == free_alt
              and info["final_port_listeners"] == [info["pid"]],
              repr(info))
    finally:
        squat_sock.close()


def run_lan_classification_test():
    """AC-039 / U-18: 0.0.0.0 and unmatched SENTINEL_WEBRTC_BIND classified as LAN off."""
    env = {k: v for k, v in os.environ.items() if not k.startswith("SENTINEL_")}
    env.update(SENTINEL_APP_SECRET=SYNTH_SECRET, PYTHONDONTWRITEBYTECODE="1")
    code = f"""
import json, sys
sys.path.insert(0, {str(APP)!r})
import go2rtc
ifaces = {{"192.168.1.50"}}
print(json.dumps({{
    "wildcard": go2rtc.lan_state("0.0.0.0", ifaces),
    "loopback": go2rtc.lan_state("127.0.0.1", ifaces),
    "unmatched_rfc1918": go2rtc.lan_state("10.255.255.1", ifaces),
    "cgnat": go2rtc.lan_state("100.64.0.1", ifaces),
    "matched_rfc1918": go2rtc.lan_state("192.168.1.50", ifaces),
}}))
"""
    r = subprocess.run([sys.executable, "-c", code], env=env, capture_output=True, text=True, timeout=15)
    if r.returncode != 0:
        check("AC-039: LAN classification", False, r.stderr[-250:])
        return
    res = json.loads(r.stdout.strip().splitlines()[-1])
    check("AC-039: 0.0.0.0 classified as LAN off", res["wildcard"] is False, repr(res))
    check("AC-039: 127.0.0.1 classified as LAN off", res["loopback"] is False, repr(res))
    check("AC-039: unmatched RFC1918 classified as LAN off", res["unmatched_rfc1918"] is False, repr(res))
    check("AC-039: CGNAT 100.64.0.1 classified as LAN off", res["cgnat"] is False, repr(res))
    check("AC-039: matched RFC1918 classified as LAN on", res["matched_rfc1918"] is True, repr(res))


def run_backend_and_go2rtc_suite(go2rtc_bin: Path, scratch: Path, ffmpeg_bin: str, enc_flag: str):
    """Main AC-015 suite against a real backend (server.app) + real go2rtc + synthetic RTSP camera."""
    cam_proc, cam_log, cam_api, cam_rtsp = start_fake_rtsp_camera(go2rtc_bin, scratch, ffmpeg_bin, enc_flag)
    backend_proc = None
    backend_log = None
    sock_dir = None
    old_sock_dir = None
    try:
        data_dir = scratch / "app_data"
        data_dir.mkdir(mode=0o700, exist_ok=True)
        used = set(FORBIDDEN_PORTS) | {cam_api, cam_rtsp}
        app_port = free_port(used)
        used.add(app_port)
        webrtc_port = free_port(used)
        settings_payload = {
            "connection": {
                "host": "127.0.0.1",
                "rtsp_port": cam_rtsp,
                "username": SYNTH_DVR_USER,
                "password": SYNTH_DVR_PASS,
                "encrypted": False,
            },
            "channels": [
                {
                    "id": "c1",
                    "name": "Front",
                    "channel": 1,
                    "enabled": True,
                    "main_path": "/cam1_main",
                    "sub_path": "/cam1_sub",
                }
            ],
        }
        (data_dir / "settings.json").write_text(json.dumps(settings_payload), encoding="utf-8")
        os.chmod(data_dir / "settings.json", 0o600)

        env = {k: v for k, v in os.environ.items() if not k.startswith("SENTINEL_")}
        env.update(
            SENTINEL_DATA=str(data_dir),
            SENTINEL_APP_SECRET=SYNTH_SECRET,
            SENTINEL_GO2RTC=str(go2rtc_bin),
            SENTINEL_WEBRTC_BIND="127.0.0.1",
            SENTINEL_WEBRTC_PORT=str(webrtc_port),
            PYTHONDONTWRITEBYTECODE="1",
        )
        if len(str(scratch).encode("utf-8")) + 20 <= 103:
            env["TMPDIR"] = str(scratch)

        derive_code = f"""
import json, sys
sys.path.insert(0, {str(APP)!r})
import appsecret
creds = appsecret.go2rtc_credentials()
print(json.dumps({{
    "api_user": creds.api_user,
    "api_password": creds.api_password,
    "c1_sub": appsecret.internal_stream_name("c1_sub"),
    "c1_main": appsecret.internal_stream_name("c1_main"),
    "c1_main_h264": appsecret.internal_stream_name("c1_main_h264"),
}}))
"""
        derived = json.loads(subprocess.check_output([sys.executable, "-c", derive_code], env=env, timeout=15))
        good_auth = basic_header(derived["api_user"], derived["api_password"])
        bad_auth = basic_header(derived["api_user"], "wrong-password-u18")

        backend_log_path = scratch / "backend.log"
        backend_log = open(backend_log_path, "wb")
        backend_cmd = [
            sys.executable, "-m", "uvicorn",
            "--app-dir", str(APP),
            "server:app",
            "--host", "127.0.0.1",
            "--port", str(app_port),
            "--log-level", "warning",
        ]
        backend_proc = subprocess.Popen(
            backend_cmd, env=env, stdout=backend_log, stderr=subprocess.STDOUT, start_new_session=True,
        )

        cam_up = wait_http_api(cam_api, "/api", timeout=10.0)
        check("setup: fake RTSP camera starts", cam_up)
        app_up = wait_http_api(app_port, "/api/status", timeout=20.0)
        check("setup: backend starts with SENTINEL_APP_SECRET set", app_up,
              backend_log_path.read_text(errors="replace")[-250:] if not app_up else "")
        if not (cam_up and app_up):
            return

        status_ok = False
        deadline = time.monotonic() + 15.0
        while time.monotonic() < deadline:
            try:
                conn = http.client.HTTPConnection("127.0.0.1", app_port, timeout=2.0)
                conn.request("GET", "/api/status", headers={"X-Sentinel-App": SYNTH_SECRET})
                r = conn.getresponse()
                body = json.loads(r.read() or b"{}")
                conn.close()
                if body.get("go2rtc") is True:
                    status_ok = True
                    break
            except (OSError, http.client.HTTPException, json.JSONDecodeError):
                pass
            time.sleep(0.25)
        check("setup: backend reports go2rtc:true", status_ok)
        if not status_ok:
            return

        ps_out = subprocess.check_output(["ps", "-ww", "-axo", "pid,ppid,args"], timeout=5).decode("utf-8", errors="replace")
        desc = collect_descendants(parse_ps(ps_out), backend_proc.pid)
        g_rows = [(p, a) for p, _, a in desc if "go2rtc" in a and "-config" in a]
        check("AC-015 a: exactly one go2rtc child spawned", len(g_rows) == 1, repr(g_rows))
        if len(g_rows) != 1:
            return
        g_pid = g_rows[0][0]

        import yaml
        cfg = yaml.safe_load((data_dir / "go2rtc.yaml").read_text(encoding="utf-8"))
        sock_path = cfg["api"]["unix_listen"]
        rtsp_port = int(cfg["rtsp"]["listen"].rpartition(":")[2])
        sock_dir = Path(sock_path).parent

        # ---- AC-015 a / AC-110: measure BOTH go2rtc and uvicorn and assert exact match vs listeners.json
        inet = lsof_inet_listeners(g_pid)
        uv_inet = lsof_inet_listeners(backend_proc.pid)
        usocks = lsof_unix_paths(g_pid, "g.sock")

        role_map = {rtsp_port: "rtsp", webrtc_port: "webrtc"}
        uv_role_map = {app_port: "app"}
        measured = sorted(
            [["go2rtc", pr, addr, role_map.get(port, f"port{port}")] for pr, addr, port in inet]
            + [["go2rtc", "unix", "g.sock", "api"] for _ in usocks]
            + [["uvicorn", pr, addr, uv_role_map.get(port, f"port{port}")] for pr, addr, port in uv_inet]
        )
        print("MEASURED lan_off_secret " + json.dumps(measured))
        vectors = json.loads(VECTORS_LISTENERS.read_text(encoding="utf-8"))
        expected_measured = sorted(vectors["lan_off_secret"])
        check("AC-110: measured listener set equals tools/vectors/listeners.json lan_off_secret",
              measured == expected_measured, f"got={measured} want={expected_measured}")
        check("AC-015 a: no wildcard or non-loopback listener on go2rtc",
              all(addr == "127.0.0.1" for _, addr, _ in inet), repr(inet))

        st_dir = os.lstat(sock_dir)
        check("AC-015 a: unix socket dir is 0700, owned by uid, not a symlink",
              (not stat.S_ISLNK(st_dir.st_mode)) and stat.S_ISDIR(st_dir.st_mode)
              and st_dir.st_uid == os.getuid() and stat.S_IMODE(st_dir.st_mode) == 0o700,
              f"mode={oct(stat.S_IMODE(st_dir.st_mode))}")
        st_sock = os.lstat(sock_path)
        sock_mode = stat.S_IMODE(st_sock.st_mode)
        check("AC-015 a: unix socket is a socket with no group/other permissions (0700/0600)",
              stat.S_ISSOCK(st_sock.st_mode) and (sock_mode & 0o077) == 0,
              f"mode={oct(sock_mode)}")
        check("AC-110: lsof -U shows exactly one g.sock for go2rtc pid",
              len(usocks) == 1 and usocks[0].endswith("/g.sock"), repr(usocks))

        # ---- AC-015 b: 401/401/200 on unix socket /api/streams and 401/401/101 on /api/ws
        st_no, _ = unix_get(sock_path, "/api/streams", None)
        st_bad, _ = unix_get(sock_path, "/api/streams", bad_auth)
        st_ok, body_ok = unix_get(sock_path, "/api/streams", good_auth)
        check("AC-015 b: unix /api/streams auth is 401/401/200",
              (st_no, st_bad, st_ok) == (401, 401, 200), f"got={(st_no, st_bad, st_ok)}")
        check("AC-015 b: unix /api/streams 200 returns valid JSON",
              isinstance(json.loads(body_ok or b"null"), dict))

        ws_path = f"/api/ws?src={derived['c1_sub']}"
        ws_no = asyncio.run(unix_ws_status(sock_path, ws_path, None))
        ws_bad = asyncio.run(unix_ws_status(sock_path, ws_path, bad_auth))
        ws_ok = asyncio.run(unix_ws_status(sock_path, ws_path, good_auth))
        check("AC-015 b: unix /api/ws auth is 401/401/101",
              (ws_no, ws_bad, ws_ok) == (401, 401, 101), f"got={(ws_no, ws_bad, ws_ok)}")

        # ---- AC-015 c: allow_paths
        disallowed = [
            f"/api/webrtc?src={derived['c1_sub']}",
            f"/api/stream.mp4?src={derived['c1_sub']}",
            "/api/config",
            "/api/exit",
            "/api",
            "/",
        ]
        results = {p: unix_get(sock_path, p, good_auth)[0] for p in disallowed}
        check("AC-015 c: every non-allow_paths endpoint returns 404 with valid creds",
              all(code == 404 for code in results.values()), repr(results))

        # ---- AC-015 d: LAN off WebRTC offer dropped through backend /ws (no extra UDP socket, 0 bytes out)
        before_socks = lsof_inet_sockets(g_pid)
        dropped = asyncio.run(ws_send_offer_expect_dropped(
            f"ws://127.0.0.1:{app_port}/ws?src=c1_sub",
            {"X-Sentinel-App": SYNTH_SECRET},
        ))
        after_socks = lsof_inet_sockets(g_pid)
        check("AC-015 d: LAN off webrtc/offer through backend /ws is dropped", dropped)
        check("AC-015 d: no extra listener or connected UDP socket after dropped webrtc/offer",
              before_socks == after_socks, f"before={before_socks} after={after_socks}")
        nt_ok, nt_total, nt_detail = nettop_udp_bytes_out(g_pid)
        if nt_ok:
            check("AC-015 d: nettop UDP bytes_out == 0 after dropped webrtc/offer",
                  nt_total == 0 and all(v == 0 for _, v in nt_detail), repr(nt_detail))
        else:
            print(f"NOTE: nettop unavailable/denied for AC-015 d ({nt_detail})")

        # ---- AC-015 f: chained c1_main_h264 delivers valid fMP4 boxes through backend /ws + AC-015 i argv scan
        cfg_h264 = cfg["streams"].get(derived["c1_main_h264"], "")
        check("AC-015 f: go2rtc.yaml chains c1_main_h264 through internal main name",
              cfg_h264.startswith(f"ffmpeg:{derived['c1_main']}#video=h264"), repr(cfg_h264))
        secrets_map = {
            "app_secret": SYNTH_SECRET,
            "api_password": derived["api_password"],
            "dvr_password": SYNTH_DVR_PASS,
        }
        quoted = urllib.parse.quote(SYNTH_DVR_PASS, safe="")
        if quoted != SYNTH_DVR_PASS:
            secrets_map["dvr_password_quoted"] = quoted

        async def _stream_and_scan():
            import websockets
            url = f"ws://127.0.0.1:{app_port}/ws?src=c1_main_h264"
            async with websockets.connect(
                url,
                additional_headers={"X-Sentinel-App": SYNTH_SECRET},
                open_timeout=10.0,
                max_size=None,
            ) as ws:
                await ws.send(json.dumps({
                    "type": "mse",
                    "value": "avc1.640029,avc1.64002A,avc1.640033,hvc1.1.6.L153.B0",
                }))
                total = 0
                seen_boxes: set[bytes] = set()
                scan_results = []
                end = time.monotonic() + 18.0
                while time.monotonic() < end:
                    try:
                        m = await asyncio.wait_for(ws.recv(), timeout=max(0.1, end - time.monotonic()))
                    except asyncio.TimeoutError:
                        break
                    if isinstance(m, bytes):
                        total += len(m)
                        seen_boxes.update(parse_bmff_box_types(m))
                        has_init = b"ftyp" in seen_boxes or b"moov" in seen_boxes
                        has_frag = b"moof" in seen_boxes or b"mdat" in seen_boxes
                        if len(scan_results) == 0 and total > 0:
                            scan_results.extend(scan_argv_secrets(backend_proc.pid, secrets_map))
                        if has_init and has_frag and total > 512:
                            scan_results.extend(scan_argv_secrets(backend_proc.pid, secrets_map))
                            return True, total, scan_results, sorted(b.decode("latin1") for b in seen_boxes)
                scan_results.extend(scan_argv_secrets(backend_proc.pid, secrets_map))
                return False, total, scan_results, sorted(b.decode("latin1") for b in seen_boxes)

        ok_f, nbytes_f, argv_hits, boxes_f = asyncio.run(_stream_and_scan())
        check("AC-015 f: chained c1_main_h264 delivers valid fMP4 boxes through backend /ws",
              ok_f, f"bytes={nbytes_f} boxes={boxes_f}")
        check("AC-015 i: no secret/api_password/dvr_password (raw or quoted) in descendant argv (2 samples)",
              argv_hits == [], repr(argv_hits))

        # ---- AC-015 g: RTSP names 404, ANNOUNCE refused
        rtsp_checks = {}
        for p in ("/c1_sub", "/c1_main", "/", "/api/streams"):
            rtsp_checks[p] = rtsp_status_code(rtsp_send(rtsp_port, "DESCRIBE", p))
        check("AC-015 g: RTSP DESCRIBE of guessed/root names returns 404",
              all(c == 404 for c in rtsp_checks.values()), repr(rtsp_checks))
        _, streams_before_raw = unix_get(sock_path, "/api/streams", good_auth)
        streams_before = set((json.loads(streams_before_raw or b"{}")).keys())
        # Without SDP: go2rtc 1.9.14 closes the connection (empty response) or returns 401/403/404/405.
        ann_line = rtsp_send(rtsp_port, "ANNOUNCE", "/u18_unknown_announce")
        ann_code = rtsp_status_code(ann_line)
        no_sdp_ok = (ann_line == "" and ann_code is None) or ann_code in (401, 403, 404, 405)
        # With minimal valid SDP: must NOT create a stream in /api/streams and DESCRIBE must stay 404.
        sdp_ann = (
            "v=0\r\no=- 1 1 IN IP4 127.0.0.1\r\ns=u18\r\nt=0 0\r\n"
            "m=video 0 RTP/AVP 96\r\na=rtpmap:96 H264/90000\r\n"
        )
        ann_sdp_req = (
            f"ANNOUNCE rtsp://127.0.0.1:{rtsp_port}/u18_unknown_announce RTSP/1.0\r\n"
            f"CSeq: 1\r\n"
            f"Content-Type: application/sdp\r\n"
            f"Content-Length: {len(sdp_ann)}\r\n"
            f"\r\n"
            f"{sdp_ann}"
        ).encode("ascii")
        with socket.create_connection(("127.0.0.1", rtsp_port), timeout=3.0) as ann_sock:
            ann_sock.settimeout(3.0)
            ann_sock.sendall(ann_sdp_req)
            ann_sock.recv(4096)
            _, streams_during_raw = unix_get(sock_path, "/api/streams", good_auth)
            streams_during = set((json.loads(streams_during_raw or b"{}")).keys())
        desc_after_code = rtsp_status_code(rtsp_send(rtsp_port, "DESCRIBE", "/u18_unknown_announce"))
        check("AC-015 g: RTSP ANNOUNCE to unknown name refused (no-SDP closed/4xx, with-SDP creates no stream, DESCRIBE 404)",
              no_sdp_ok
              and "u18_unknown_announce" not in streams_during
              and streams_during == streams_before
              and desc_after_code == 404,
              f"no_sdp={ann_line!r} before={sorted(streams_before)} during={sorted(streams_during)} desc_after={desc_after_code}")

        # ---- AC-015 g: random RTSP port differs across restarts (kill go2rtc, let watchdog respawn)
        old_rtsp = rtsp_port
        old_sock_dir = sock_dir
        sock_dir = None
        os.kill(g_pid, signal.SIGTERM)
        new_rtsp = None
        new_g_pid = None
        deadline = time.monotonic() + 15.0
        while time.monotonic() < deadline:
            time.sleep(0.4)
            try:
                ps_out2 = subprocess.check_output(["ps", "-ww", "-axo", "pid,ppid,args"], timeout=5).decode("utf-8", errors="replace")
                desc2 = collect_descendants(parse_ps(ps_out2), backend_proc.pid)
                g2 = [(p, a) for p, _, a in desc2 if "go2rtc" in a and "-config" in a]
                if g2 and g2[0][0] != g_pid:
                    cfg2 = yaml.safe_load((data_dir / "go2rtc.yaml").read_text(encoding="utf-8"))
                    cand_rtsp = int(cfg2["rtsp"]["listen"].rpartition(":")[2])
                    cand_sock = cfg2["api"]["unix_listen"]
                    st2, _ = unix_get(cand_sock, "/api/streams", good_auth, timeout=1.0)
                    if st2 == 200:
                        new_rtsp = cand_rtsp
                        new_g_pid = g2[0][0]
                        sock_dir = Path(cand_sock).parent
                        break
            except Exception:
                continue
        check("AC-015 g / AC-034: RTSP port differs after go2rtc restart",
              new_rtsp is not None and new_rtsp != old_rtsp, f"old={old_rtsp} new={new_rtsp} pid={new_g_pid}")
        check("AC-033: old unix socket dir removed after go2rtc restart",
              not old_sock_dir.exists(), str(old_sock_dir))
    finally:
        try:
            stop_proc(backend_proc, backend_log)
        finally:
            try:
                stop_proc(cam_proc, cam_log)
            finally:
                for d in (sock_dir, old_sock_dir):
                    if d is not None:
                        shutil.rmtree(d, ignore_errors=True)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--encoder", choices=("libx264", "videotoolbox"), default="libx264")
    args = ap.parse_args()
    in_ci = bool(os.environ.get("CI"))

    if sys.platform != "darwin":
        print("SKIP: macOS only")
        print("0/0 passed")
        sys.exit(0)

    go2rtc_bin, go2rtc_err = resolve_go2rtc_bin()
    if go2rtc_bin is None:
        explicit = bool(os.environ.get("SENTINEL_GO2RTC_BIN") or os.environ.get("SENTINEL_GO2RTC"))
        if explicit or in_ci:
            print(f"FAIL: {go2rtc_err}")
            sys.exit(1)
        print(f"SKIP: {go2rtc_err}")
        print("0/0 passed")
        sys.exit(0)

    ffmpeg_bin = shutil.which("ffmpeg")
    if not ffmpeg_bin:
        if in_ci:
            print("FAIL: ffmpeg not found on PATH in CI")
            sys.exit(1)
        print("SKIP: ffmpeg not found on PATH")
        print("0/0 passed")
        sys.exit(0)

    enc_flag = "h264_videotoolbox" if args.encoder == "videotoolbox" else "libx264"
    if not ffmpeg_has_encoder(ffmpeg_bin, enc_flag):
        if in_ci:
            print(f"FAIL: ffmpeg lacks encoder {enc_flag} in CI")
            sys.exit(1)
        print(f"SKIP: ffmpeg lacks encoder {enc_flag}")
        print("0/0 passed")
        sys.exit(0)

    scratch = Path(tempfile.mkdtemp(prefix="se-u18-", dir="/private/tmp"))
    try:
        run_lan_classification_test()
        run_socket_len_boundary(go2rtc_bin, scratch)
        run_squatted_rtsp_test(go2rtc_bin, scratch)
        run_direct_lo0_filter_test(go2rtc_bin, scratch, ffmpeg_bin, enc_flag)
        run_direct_lan_on_filter_test(go2rtc_bin, scratch, ffmpeg_bin, enc_flag)
        run_exec_standin_fmp4(go2rtc_bin, scratch, ffmpeg_bin, enc_flag)
        run_backend_and_go2rtc_suite(go2rtc_bin, scratch, ffmpeg_bin, enc_flag)
    finally:
        shutil.rmtree(scratch, ignore_errors=True)

    finish()


if __name__ == "__main__":
    main()
