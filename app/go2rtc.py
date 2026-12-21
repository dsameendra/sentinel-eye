"""Runs go2rtc as a child process and keeps its stream list in sync with our settings."""
import errno, ipaddress, json, os, stat, subprocess, sys, threading, time, urllib.parse, urllib.request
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
    """H-4: go2rtc splits an `exec:` source on whitespace (shell-style, no shell), so the macOS app's data dir
    (`Application Support`) breaks the string. Only with the app secret set: wrap a path containing whitespace in
    double quotes, verbatim (the splitter has no escapes worth relying on). A `"` or newline cannot be quoted, so
    refuse; the message names no path. Unset, the string is byte for byte what it always was."""
    p = str(path)
    if not appsecret.enabled():
        return p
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
    path = (ch.main_path if kind == "main" else ch.sub_path) or \
        f"/Streaming/Channels/{ch.channel}{'01' if kind == 'main' else '02'}"
    cred = f"{urllib.parse.quote(c.username, safe='')}:{urllib.parse.quote(c.password, safe='')}@" if c.username else ""
    url = f"rtsp://{cred}{c.host}:{c.rtsp_port}{path}"
    return f"ffmpeg:{url}#video=h264{hwaccel.go2rtc_hardware(hwaccel.current()[0])}" if transcode else url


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


LOG_MAX_BYTES = 10 * 1024 * 1024


def rotate_log(path, max_bytes=LOG_MAX_BYTES):
    """Keeps one old generation (<path>.1) once the log passes max_bytes. Appending forever would fill the disk."""
    path = Path(path)
    try:
        if path.stat().st_size > max_bytes:
            os.replace(path, path.with_name(path.name + ".1"))
    except OSError:
        pass   # no log yet, or it can't be rotated: carry on and append to it


class Go2rtc:
    def __init__(self, get_settings):
        self.get_settings = get_settings
        self.proc = None
        self._stop = False
        self._lock = threading.Lock()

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
            except OSError:
                pass
            f = os.fdopen(fd, "w")
        except BaseException:
            os.close(fd)
            raise
        with f:
            f.write(text)

    def _spawn(self):
        DATA.mkdir(exist_ok=True)
        if appsecret.enabled():
            self._write_config_private(render_config(self.get_settings()))
        else:
            CONFIG.write_text(render_config(self.get_settings()))
            CONFIG.chmod(0o600)   # contains the recorder password when encryption is off
        rotate_log(DATA / "go2rtc.log")
        with open(DATA / "go2rtc.log", "ab") as log:   # the child keeps its own copy of the fd
            self.proc = subprocess.Popen([str(BIN), "-config", str(CONFIG)], stdout=log, stderr=subprocess.STDOUT)
        for _ in range(50):
            if self.up():
                return
            time.sleep(0.1)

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

    # -- API (read-only)
    def _get(self, path, timeout=3):
        with urllib.request.urlopen(API + path, timeout=timeout) as r:
            return json.loads(r.read() or b"null")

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
        return {n: {"producers": len(v.get("producers") or []), "consumers": len(v.get("consumers") or [])}
                for n, v in streams.items()}
