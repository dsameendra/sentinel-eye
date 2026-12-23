"""Runs go2rtc as a child process and keeps its stream list in sync with our settings."""
import base64, errno, http.client, ipaddress, json, os, re, secrets, shutil, socket, stat, subprocess, sys, tempfile, threading, time, urllib.parse, urllib.request
from pathlib import Path

import appsecret
import binpath
import hwaccel
from settings import DATA, ROOT, SETTINGS_FILE, Settings, channel_zero_channel

API_PORT = int(os.environ.get("SENTINEL_API_PORT", 1984))
RTSP_PORT = int(os.environ.get("SENTINEL_RTSP_PORT", 8554))
WEBRTC_PORT = int(os.environ.get("SENTINEL_WEBRTC_PORT", 8555))
API = f"http://127.0.0.1:{API_PORT}"
BIN = Path(binpath.GO2RTC) if binpath.GO2RTC else ROOT / "bin" / "go2rtc"   # the macOS app bundles its own

FORBIDDEN_PORTS = {
    8007, 1984, 8554, 8555, 8081, 1990, 1994, 8654, 8656, 8664, 8665, 18007, 18555,
}
_ALLOW_PATHS = ["/api/streams", "/api/ws"]
_UNIX_SOCK_LIMIT = 103
_MAX_SPAWN_ATTEMPTS = 5
_RFC1918 = (
    ipaddress.IPv4Network("10.0.0.0/8"),
    ipaddress.IPv4Network("172.16.0.0/12"),
    ipaddress.IPv4Network("192.168.0.0/16"),
)
_INET_RE = re.compile(r"\binet\s+(\d+\.\d+\.\d+\.\d+)\b")

_active_socket_path = None
_active_rtsp_port = None
_last_rtsp_port = None
_fallback_socket_dir = None
_fallback_socket_path = None


def _cleanup_fallback_socket_dir():
    global _fallback_socket_dir, _fallback_socket_path
    if _fallback_socket_dir is not None:
        d = _fallback_socket_dir
        _fallback_socket_dir = None
        _fallback_socket_path = None
        try:
            shutil.rmtree(d, ignore_errors=True)
        except OSError:
            pass


def _get_fallback_socket_path() -> str:
    global _fallback_socket_dir, _fallback_socket_path
    if _fallback_socket_path is None:
        _fallback_socket_dir, _fallback_socket_path = _make_socket_dir()
    return _fallback_socket_path


def _system_tool(path: str) -> str:
    """`path` where it exists: the macOS app starts us with only its own bin/ on PATH (docs/mac/SPEC.md section 1.6).
    Elsewhere the bare name, looked up on PATH."""
    return path if os.path.exists(path) else os.path.basename(path)


def local_ipv4_interfaces() -> set[str]:
    """Return IPv4 addresses configured on local interfaces without external deps."""
    addrs: set[str] = set()
    cmds = ([_system_tool("/sbin/ifconfig")], ["ip", "-4", "addr", "show"])
    for cmd in cmds:
        try:
            out = subprocess.check_output(cmd, stderr=subprocess.DEVNULL, timeout=3)
        except (OSError, subprocess.SubprocessError):
            continue
        text = out.decode("utf-8", errors="ignore") if isinstance(out, bytes) else str(out)
        for m in _INET_RE.finditer(text):
            try:
                addrs.add(str(ipaddress.IPv4Address(m.group(1))))
            except ValueError:
                pass
        if addrs:
            break
    return addrs


def lan_state(bind: str | None, interfaces=None) -> bool:
    """True only when bind is a valid RFC 1918 IPv4 literal present on a local interface.

    Never raises on invalid input; rejects wildcard (0.0.0.0), loopback, link-local,
    CGNAT (100.64.0.0/10), IPv6, CIDR, ports, and hostnames.
    """
    if type(bind) is not str or not bind:
        return False
    if not all(c in "0123456789." for c in bind):
        return False
    try:
        ip = ipaddress.IPv4Address(bind)
    except ValueError:
        return False
    if not any(ip in net for net in _RFC1918):
        return False
    ifaces = local_ipv4_interfaces() if interfaces is None else interfaces
    return str(ip) in ifaces


def _pick_rtsp_port() -> int:
    """Pick a free loopback TCP port for go2rtc's RTSP listener, avoiding FORBIDDEN_PORTS and rotating."""
    global _last_rtsp_port
    for _ in range(64):
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
            sock.bind(("127.0.0.1", 0))
            port = sock.getsockname()[1]
        if port not in FORBIDDEN_PORTS and port != _last_rtsp_port:
            _last_rtsp_port = port
            return port
    raise RuntimeError("could not pick a free RTSP port")


def _make_socket_dir(existing: str | Path | None = None) -> tuple[Path, str]:
    """Create (or validate an existing) 0700 owner-only socket dir and check the Unix socket path limit.

    Never echoes paths in exception messages.
    """
    uid = os.getuid()
    if existing is not None:
        d = Path(existing)
        try:
            st = os.lstat(d)
        except OSError:
            raise ValueError("go2rtc socket directory is inaccessible") from None
        if stat.S_ISLNK(st.st_mode) or not stat.S_ISDIR(st.st_mode):
            raise ValueError("go2rtc socket directory is not a regular directory")
        if st.st_uid != uid:
            raise ValueError("go2rtc socket directory is not owned by the current user")
        if stat.S_IMODE(st.st_mode) != 0o700:
            raise ValueError("go2rtc socket directory permissions are too wide")
        sock_path = os.path.join(str(d), "g.sock")
        if len(sock_path.encode("utf-8")) > _UNIX_SOCK_LIMIT:
            raise ValueError("go2rtc socket path exceeds unix limit")
        return d, sock_path

    base = tempfile.gettempdir()
    d = Path(base) / f"se-{secrets.token_hex(4)}"
    sock_path = os.path.join(str(d), "g.sock")
    if len(sock_path.encode("utf-8")) > _UNIX_SOCK_LIMIT:
        raise ValueError("go2rtc socket path exceeds unix limit")
    os.mkdir(d, 0o700)
    try:
        st = os.lstat(d)
        if stat.S_ISLNK(st.st_mode) or not stat.S_ISDIR(st.st_mode):
            raise ValueError("go2rtc socket directory is not a regular directory")
        if st.st_uid != uid:
            raise ValueError("go2rtc socket directory is not owned by the current user")
        if stat.S_IMODE(st.st_mode) != 0o700:
            raise ValueError("go2rtc socket directory permissions are too wide")
    except BaseException:
        try:
            os.rmdir(d)
        except OSError:
            pass
        raise
    return d, sock_path


def _listener_pids(port: int) -> set[int]:
    """Return PIDs reported by lsof as LISTENing on TCP 127.0.0.1:<port>."""
    try:
        out = subprocess.check_output(
            [_system_tool("/usr/sbin/lsof"), "-nP", f"-iTCP:{port}", "-sTCP:LISTEN", "-F", "p"],
            stderr=subprocess.DEVNULL,
            timeout=3,
        )
    except (OSError, subprocess.SubprocessError):
        return set()
    text = out.decode("utf-8", errors="ignore") if isinstance(out, bytes) else str(out)
    pids: set[int] = set()
    for line in text.splitlines():
        if line.startswith("p") and line[1:].isdigit():
            pids.add(int(line[1:]))
    return pids


def _webrtc_host() -> str:
    """SENTINEL_WEBRTC_BIND: an IPv4 literal for go2rtc's WebRTC listener. Unset keeps go2rtc's wildcard (`:port`).
    The macOS app binds 127.0.0.1 unless LAN access is on. The value is not echoed."""
    val = os.environ.get("SENTINEL_WEBRTC_BIND")
    if not val:
        return ""
    try:
        if not all(c in "0123456789." for c in val):
            raise ValueError
        return str(ipaddress.IPv4Address(val))
    except ValueError:
        sys.exit("SENTINEL_WEBRTC_BIND must be an IPv4 address literal")


WEBRTC_HOST = _webrtc_host()
CONFIG = DATA / "go2rtc.yaml"   # generated on every start
RELAY = ROOT / "app" / "hikrelay.py"


def stream_names(channel_id: str) -> dict:
    return {"sub": f"{channel_id}_sub", "main": f"{channel_id}_main", "main_h264": f"{channel_id}_main_h264"}


def _exec_arg(path) -> str:
    """H-4: go2rtc splits an `exec:` source on whitespace (shell-style, no shell), so a path such as the macOS app's
    data dir (`Application Support`) breaks the string. Wrap a path containing whitespace in double quotes, verbatim
    (the splitter has no escapes worth relying on); a space-free path is returned as it is. A `"` or newline cannot be
    quoted, so refuse; the message names no path."""
    p = str(path)
    # go2rtc cuts sources at `#` and panics on the unbalanced quote; `{output}` is a go2rtc template
    try:
        p.encode("utf-8")
    except UnicodeEncodeError:
        raise ValueError("an exec path cannot be passed to go2rtc") from None
    if any(ch in p for ch in '"\n\r#{}'):
        raise ValueError("an exec path contains a character go2rtc cannot take and cannot be quoted for it")
    return f'"{p}"' if any(ch.isspace() for ch in p) else p


def source_for(s: Settings, ch, kind: str, transcode: bool = False) -> str:
    c = s.connection
    if c.encrypted:
        # our relay decrypts on demand; go2rtc starts it when a viewer connects and stops it when they leave
        return (f"exec:{_exec_arg(sys.executable)} {_exec_arg(RELAY)} stream --settings {_exec_arg(SETTINGS_FILE)} "
                f"--channel-id {ch.id} --kind {kind} --out {{output}}" + (" --transcode" if transcode else ""))
    if transcode:
        # SEC-d: go2rtc runs ffmpeg with this string on its command line, so read go2rtc's own main stream rather than
        # the recorder: no password in `ps`, and one recorder session fewer. render_config names it the same way.
        main = stream_names(ch.id)["main"]
        if appsecret.enabled():
            main = appsecret.internal_stream_name(main)
        return f"ffmpeg:{main}#video=h264{hwaccel.go2rtc_hardware(hwaccel.current()[0])}"
    path = (ch.main_path if kind == "main" else ch.sub_path) or \
        f"/Streaming/Channels/{ch.channel}{'01' if kind == 'main' else '02'}"
    cred = f"{urllib.parse.quote(c.username, safe='')}:{urllib.parse.quote(c.password, safe='')}@" if c.username else ""
    return f"rtsp://{cred}{c.host}:{c.rtsp_port}{path}"


def desired_streams(s: Settings) -> dict:
    out = {}
    if not s.connection.host:
        return out
    channels = list(s.channels)
    zero = channel_zero_channel(s)
    if zero:
        channels = [zero] + channels   # first to connect, matching its "always first tile" spot in the UI
    for ch in channels:
        if not ch.enabled:
            continue
        n = stream_names(ch.id)
        try:
            srcs = {n["sub"]: source_for(s, ch, "sub"), n["main"]: source_for(s, ch, "main"),
                    n["main_h264"]: source_for(s, ch, "main", transcode=True)}
        except ValueError:
            continue   # an unquotable exec path: leave this channel's streams out; nothing logged (no path)
        out.update(srcs)
    return out


BASE_CONFIG = f"""api:
  listen: "127.0.0.1:{API_PORT}"
rtsp:
  listen: "127.0.0.1:{RTSP_PORT}"
webrtc:
  listen: "{WEBRTC_HOST}:{WEBRTC_PORT}"
  ice_servers: []
log:
  level: info
"""


def render_config(s: Settings) -> str:
    """go2rtc only accepts exec: sources from its config file (not its API), so we generate the file."""
    # Only when the Mac app bundles its own ffmpeg: go2rtc's ffmpeg: sources would otherwise look for one on PATH.
    # Gated on SENTINEL_FFMPEG being set (not on "differs from the default") so the unset config stays byte-identical.
    ffmpeg_bin = f"ffmpeg:\n  bin: {json.dumps(binpath.FFMPEG)}\n" if os.environ.get("SENTINEL_FFMPEG") else ""
    if not appsecret.enabled():
        lines = [BASE_CONFIG + ffmpeg_bin, "streams:"]
        streams = desired_streams(s)
        if not streams:
            lines[-1] = "streams: {}"
        for name, src in streams.items():
            lines.append(f"  {name}: {json.dumps(src)}")   # a JSON string is a valid YAML scalar
        keep = [n for n in streams if n.endswith("_sub")]
        if keep:   # sub-streams stay connected so the grid starts instantly (and motion/AI can use them later)
            lines.append("preload:")
            lines += [f"  {n}: video" for n in keep]
        return "\n".join(lines) + "\n"

    creds = appsecret.go2rtc_credentials()
    sock_path = _active_socket_path if _active_socket_path is not None else _get_fallback_socket_path()
    rtsp_port = _active_rtsp_port if _active_rtsp_port is not None else _pick_rtsp_port()
    if lan_state(WEBRTC_HOST):
        webrtc_bind = WEBRTC_HOST
        webrtc_filter = f"    ips: [{json.dumps(WEBRTC_HOST)}]"
    else:
        webrtc_bind = "127.0.0.1"
        webrtc_filter = '    interfaces: ["lo0"]'
    addr = f"{webrtc_bind}:{WEBRTC_PORT}"
    base = f"""api:
  listen: ""
  unix_listen: {json.dumps(sock_path)}
  username: {json.dumps(creds.api_user)}
  password: {json.dumps(creds.api_password)}
  local_auth: true
  allow_paths: {json.dumps(_ALLOW_PATHS)}
rtsp:
  listen: "127.0.0.1:{rtsp_port}"
webrtc:
  listen: {json.dumps(addr)}
  ice_servers: []
  candidates: [{json.dumps(addr)}]
  filters:
    networks: ["udp4", "tcp4"]
{webrtc_filter}
log:
  level: info
"""
    lines = [base + ffmpeg_bin, "streams:"]
    streams = desired_streams(s)
    if not streams:
        lines[-1] = "streams: {}"
    for name, src in streams.items():
        lines.append(f"  {appsecret.internal_stream_name(name)}: {json.dumps(src)}")
    keep = [appsecret.internal_stream_name(n) for n in streams if n.endswith("_sub")]
    if keep:
        lines.append("preload:")
        lines += [f"  {n}: video" for n in keep]
    return "\n".join(lines) + "\n"


LOG_MAX_BYTES = 10 * 1024 * 1024


def rotate_log(path, max_bytes=LOG_MAX_BYTES):
    """Keeps one old generation (<path>.1) once the log passes max_bytes. Appending forever would fill the disk."""
    path = Path(path)
    try:
        if path.stat().st_size > max_bytes:
            os.replace(path, path.with_name(path.name + ".1"))
    except OSError:
        pass   # no log yet, or it can't be rotated: carry on and append to it


_MAX_API_RESPONSE_BYTES = 16 * 1024 * 1024


class _UnixHTTPConnection(http.client.HTTPConnection):
    """HTTP/1.1 connection over a local AF_UNIX socket."""

    def __init__(self, sock_path, timeout=3):
        super().__init__("localhost", timeout=timeout)
        self._sock_path = sock_path

    def connect(self):
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        try:
            sock.settimeout(self.timeout)
            sock.connect(self._sock_path)
        except BaseException:
            sock.close()
            raise
        self.sock = sock


class Go2rtc:
    def __init__(self, get_settings):
        self.get_settings = get_settings
        self.proc = None
        self._stop = False
        self._lock = threading.Lock()
        self._socket_dir = None

    def _cleanup_socket_dir(self):
        if self._socket_dir is not None:
            d = self._socket_dir
            self._socket_dir = None
            try:
                shutil.rmtree(d, ignore_errors=True)
            except OSError:
                pass

    @staticmethod
    def _write_config_private(text):
        """Write go2rtc.yaml owner-only from the first byte (it can hold the recorder password): created with
        os.open(..., 0o600) so no umask or later chmod is needed, refusing symlinks and non-regular files."""
        try:
            st = os.lstat(CONFIG)
        except FileNotFoundError:
            st = None
        if st is not None:
            if stat.S_ISLNK(st.st_mode):
                raise OSError(errno.ELOOP, "refusing to follow symlink for go2rtc.yaml")
            if stat.S_ISDIR(st.st_mode):
                raise IsADirectoryError(errno.EISDIR, "go2rtc.yaml is a directory")
            if not stat.S_ISREG(st.st_mode):
                raise OSError(errno.EINVAL, "go2rtc.yaml is not a regular file")
        flags = (os.O_WRONLY | os.O_CREAT | os.O_TRUNC
                 | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0))
        try:
            fd = os.open(CONFIG, flags, 0o600)
        except PermissionError:
            # Handle a pre-existing read-only (e.g. 0400) regular file: re-verify with lstat before chmod.
            st2 = os.lstat(CONFIG)
            if stat.S_ISLNK(st2.st_mode):
                raise OSError(errno.ELOOP, "refusing to follow symlink for go2rtc.yaml")
            if not stat.S_ISREG(st2.st_mode):
                raise
            CONFIG.chmod(0o600)
            fd = os.open(CONFIG, flags, 0o600)
        try:
            fst = os.fstat(fd)
            if stat.S_ISDIR(fst.st_mode):
                raise IsADirectoryError(errno.EISDIR, "go2rtc.yaml is a directory")
            if not stat.S_ISREG(fst.st_mode):
                raise OSError(errno.EINVAL, "go2rtc.yaml is not a regular file")
            try:
                os.fchmod(fd, 0o600)
            except OSError as e:
                if fst.st_mode & 0o077:   # cannot be made owner-only: never write the password into it
                    msg = "go2rtc.yaml is open to other users and cannot be made owner-only; nothing written to it"
                    print(f"go2rtc: {msg}", file=sys.stderr, flush=True)
                    raise PermissionError(e.errno, msg) from None
            f = os.fdopen(fd, "w")
        except BaseException:
            os.close(fd)
            raise
        with f:
            f.write(text)

    def _verify_rtsp_listener(self, port: int, pid: int, is_up: bool = False) -> bool:
        """Verify the RTSP listener PID; fail closed (require pids == {pid}) once go2rtc is up."""
        pids = _listener_pids(port)
        if is_up:
            return pids == {pid}
        return not any(p != pid for p in pids)

    def _popen(self, log, umask=None):
        """Single Popen call site so go2rtc is always launched through BIN."""
        kw = {"stdout": log, "stderr": subprocess.STDOUT}
        if umask is not None:
            kw["umask"] = umask
        return subprocess.Popen([str(BIN), "-config", str(CONFIG)], **kw)

    def _warn_unquotable_paths(self):
        """Says once per spawn that H-4 refused an exec path: desired_streams drops those streams silently (status()
        calls it on every poll), which would leave encrypted live view empty with no clue. No path is printed."""
        if not self.get_settings().connection.encrypted:
            return
        try:
            for path in (sys.executable, RELAY, SETTINGS_FILE):
                _exec_arg(path)
        except ValueError:
            print("go2rtc: encrypted live view is off: an install or data path has a character go2rtc cannot take "
                  '(" # { } or a line break)', file=sys.stderr, flush=True)

    def _spawn(self):
        global _active_socket_path, _active_rtsp_port
        DATA.mkdir(exist_ok=True)
        self._warn_unquotable_paths()
        if not appsecret.enabled():
            self._write_config_private(render_config(self.get_settings()))
            rotate_log(DATA / "go2rtc.log")
            with open(DATA / "go2rtc.log", "ab") as log:   # the child keeps its own copy of the fd
                self.proc = self._popen(log)
            for _ in range(50):
                if self.up():
                    return
                time.sleep(0.1)
            return

        for attempt in range(_MAX_SPAWN_ATTEMPTS):
            self._cleanup_socket_dir()
            _cleanup_fallback_socket_dir()
            try:
                sock_dir, sock_path = _make_socket_dir()
            except ValueError:
                self.proc = None
                print("go2rtc: refusing to start (invalid socket directory)", file=sys.stderr, flush=True)
                return
            rtsp_port = _pick_rtsp_port()
            self._socket_dir = sock_dir
            _active_socket_path = sock_path
            _active_rtsp_port = rtsp_port
            self._write_config_private(render_config(self.get_settings()))
            rotate_log(DATA / "go2rtc.log")
            with open(DATA / "go2rtc.log", "ab") as log:   # the child keeps its own copy of the fd
                self.proc = self._popen(log, umask=0o077)
            is_up = False
            for _ in range(50):
                if self.up():
                    is_up = True
                    break
                time.sleep(0.1)
            if self._verify_rtsp_listener(rtsp_port, self.proc.pid, is_up=is_up):
                return
            print(f"go2rtc: RTSP port occupied by another process (attempt {attempt + 1}/{_MAX_SPAWN_ATTEMPTS})",
                  file=sys.stderr, flush=True)
            self._kill()
            self.proc = None
        self._cleanup_socket_dir()
        print("go2rtc: gave up after RTSP port was squatted", file=sys.stderr, flush=True)

    def _try_spawn(self):
        """_spawn for the sync and watchdog paths: a vanished or unrunnable binary (OSError) is logged without any
        detail beyond the error class, and the watchdog retries on its normal 3 s cadence."""
        try:
            self._spawn()
        except OSError as e:
            print(f"go2rtc: could not start the binary ({type(e).__name__}); will retry", file=sys.stderr, flush=True)

    def _kill(self):
        if self.proc and self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(5)
            except subprocess.TimeoutExpired:
                self.proc.kill()

    def start(self):
        with self._lock:
            self._spawn()
        threading.Thread(target=self._watchdog, daemon=True).start()

    def stop(self):
        self._stop = True
        self._kill()
        self._cleanup_socket_dir()
        _cleanup_fallback_socket_dir()

    def sync(self):
        """Apply new settings: regenerate the config and restart go2rtc (viewers reconnect by themselves)."""
        with self._lock:
            self._kill()
            self._try_spawn()

    def _watchdog(self):
        while not self._stop:
            time.sleep(3)
            with self._lock:
                if (self.proc is None or self.proc.poll() is not None) and not self._stop:
                    self._try_spawn()

    def socket_path(self) -> str | None:
        """Return the active unix socket path for go2rtc's API, or None if not ready."""
        if self._socket_dir is not None:
            return os.path.join(str(self._socket_dir), "g.sock")
        return _active_socket_path

    def _auth_header(self) -> str | None:
        """Return HTTP Basic Authorization header for go2rtc API when app secret is set; never logged."""
        if not appsecret.enabled():
            return None
        creds = appsecret.go2rtc_credentials()
        token = base64.b64encode(f"{creds.api_user}:{creds.api_password}".encode("utf-8")).decode("ascii")
        return f"Basic {token}"

    # -- API (read-only)
    def _get(self, path, timeout=3):
        if not appsecret.enabled():
            with urllib.request.urlopen(API + path, timeout=timeout) as r:
                return json.loads(r.read() or b"null")
        sock_path = self.socket_path()
        if not sock_path:
            raise OSError("go2rtc socket not ready")
        conn = _UnixHTTPConnection(sock_path, timeout=timeout)
        try:
            conn.request("GET", path, headers={"Authorization": self._auth_header()})
            resp = conn.getresponse()
            body = resp.read(_MAX_API_RESPONSE_BYTES + 1)
            if len(body) > _MAX_API_RESPONSE_BYTES:
                raise OSError("go2rtc API response too large")
            if resp.status >= 400:
                raise OSError(f"go2rtc API HTTP {resp.status}")
            return json.loads(body or b"null")
        finally:
            conn.close()

    def up(self) -> bool:
        try:
            self._get("/api/streams", timeout=1)
            return True
        except Exception:
            return False

    def status(self) -> dict:
        try:
            streams = self._get("/api/streams") or {}
        except Exception:
            return {}
        if not appsecret.enabled():
            return {n: {"producers": len(v.get("producers") or []), "consumers": len(v.get("consumers") or [])}
                    for n, v in streams.items()}
        rev = {appsecret.internal_stream_name(pub): pub for pub in desired_streams(self.get_settings())}
        out = {}
        for n, v in streams.items():
            pub = rev.get(n)
            if pub is None:
                continue
            out[pub] = {"producers": len(v.get("producers") or []), "consumers": len(v.get("consumers") or [])}
        return out
