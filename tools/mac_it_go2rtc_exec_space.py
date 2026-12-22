"""macOS-only end-to-end checks for H-4 exec path quoting (docs/mac/SPEC.md H-4, AC-004; plan U-08, PLAN rule 3).

Split out of tools/test_go2rtc_exec.py (logged change in docs/mac/FROZEN.md): these cases run the real macOS go2rtc
binary, so they run only in the macOS job and locally. The pure string/render/ValueError/desired_streams cases stay
in tools/test_go2rtc_exec.py.

   .venv/bin/python3 tools/mac_it_go2rtc_exec_space.py

go2rtc comes from SENTINEL_GO2RTC, else bin/go2rtc in this checkout or the main checkout. It runs on scratch ports
19011-19013 with a fake "python" script that records its argv. Each render runs in a child interpreter (this file with
--child) so the secret is read at a fresh import. Scratch dirs only; nothing touches data/ or a recorder.
"""
import base64
import http.client
import json
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import urllib.request
from pathlib import Path

import yaml

PASS = []


def check(name, ok, extra=""):
    PASS.append(bool(ok))
    extra = " ".join(str(extra).split())[:240]
    print(("PASS " if ok else "FAIL ") + name + (f"  [{extra}]" if extra and not ok else ""))


HERE = Path(__file__).resolve()
ROOT = HERE.parent.parent
APP = ROOT / "app"
SECRET = "u08-test-secret-" + "A1b2C3d4" * 4   # matches [A-Za-z0-9_-]{32,}; a test value, not a real one
PORTS = {"SENTINEL_API_PORT": "19011", "SENTINEL_RTSP_PORT": "19012", "SENTINEL_WEBRTC_PORT": "19013"}


def child(mode):
    spec = json.loads(os.environ["U08_SPEC"])
    sys.path.insert(0, str(APP))
    import go2rtc
    from settings import Channel, Connection, Settings

    def settings(encrypted=True):
        return Settings(connection=Connection(host="10.0.0.5", username="admin", password="pw:/?#", encrypted=encrypted, key="k"),
                        channels=[Channel(id="c1", channel=1)])

    def patch(py, rly, st):
        sys.executable = py
        go2rtc.RELAY = Path(rly)
        go2rtc.SETTINGS_FILE = Path(st)

    out = {}
    if mode == "render":
        py, rly, st = spec["paths"]["p"]
        patch(py, rly, st)
        Path(spec["config"]).write_text(go2rtc.render_config(settings()))
    print("RESULT:" + json.dumps(out))


def run_child(mode, spec, secret, scratch):
    env = {k: v for k, v in os.environ.items() if not k.startswith("SENTINEL_")}
    env.update(SENTINEL_DATA=str(scratch / "data"), PYTHONDONTWRITEBYTECODE="1", U08_SPEC=json.dumps(spec), **PORTS)
    if secret:
        env["SENTINEL_APP_SECRET"] = SECRET
    r = subprocess.run([sys.executable, str(HERE), "--child", mode], capture_output=True, text=True, env=env,
                       timeout=120, cwd=str(ROOT))
    line = [l for l in r.stdout.splitlines() if l.startswith("RESULT:")]
    res = json.loads(line[0][7:]) if r.returncode == 0 and line else None
    return res, r.stdout + r.stderr


def find_go2rtc():
    cands = [os.environ.get("SENTINEL_GO2RTC", ""), str(ROOT / "bin" / "go2rtc")]
    try:   # a linked worktree has no bin/: the main checkout does
        common = subprocess.run(["git", "-C", str(ROOT), "rev-parse", "--git-common-dir"], capture_output=True,
                                text=True).stdout.strip()
        cands.append(str(Path(common).resolve().parent / "bin" / "go2rtc"))
    except Exception:   # noqa: BLE001
        pass
    for c in cands:
        if c and os.access(c, os.X_OK):
            return c
    return None


FAKE = '#!/bin/sh\nprintf \'%s\\n\' "$@" > "$FAKE_MARKER.$$"\nexit 1\n'


class _UnixHTTPConnection(http.client.HTTPConnection):
    """HTTP/1.1 connection over a local AF_UNIX socket."""

    def __init__(self, sock_path, timeout=1):
        super().__init__("localhost", timeout=timeout)
        self._sock_path = sock_path

    def connect(self):
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.settimeout(self.timeout)
        sock.connect(self._sock_path)
        self.sock = sock


def _parse_api(cfg_path):
    """Return (unix_listen, auth_header, rtsp_port) from rendered go2rtc.yaml."""
    data = yaml.safe_load(Path(cfg_path).read_text()) or {}
    api = data.get("api") or {}
    unix_listen = api.get("unix_listen") or ""
    user = api.get("username") or ""
    pw = api.get("password") or ""
    auth = None
    if user or pw:
        token = base64.b64encode(f"{user}:{pw}".encode("utf-8")).decode("ascii")
        auth = f"Basic {token}"
    rtsp_listen = (data.get("rtsp") or {}).get("listen") or ""
    rtsp_port = rtsp_listen.rsplit(":", 1)[-1] if ":" in rtsp_listen else ""
    return unix_listen, auth, rtsp_port


def _api_get(unix_listen, auth, path, timeout=1):
    headers = {"Authorization": auth} if auth else {}
    if unix_listen:
        conn = _UnixHTTPConnection(unix_listen, timeout=timeout)
        try:
            conn.request("GET", path, headers=headers)
            resp = conn.getresponse()
            body = resp.read()
            if resp.status >= 400:
                raise RuntimeError(f"HTTP {resp.status}: {body[:120]!r}")
            return body
        finally:
            conn.close()
    req = urllib.request.Request(f"http://127.0.0.1:{PORTS['SENTINEL_API_PORT']}{path}", headers=headers)
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return resp.read()


def _trigger_ws_stream(unix_listen, auth, stream_name, timeout=5):
    """Connect to /api/ws?src=<stream_name> over unix socket and request MSE so go2rtc starts the exec: source."""
    key = base64.b64encode(os.urandom(16)).decode("ascii")
    lines = [
        f"GET /api/ws?src={stream_name} HTTP/1.1",
        "Host: localhost",
        "Upgrade: websocket",
        "Connection: Upgrade",
        f"Sec-WebSocket-Key: {key}",
        "Sec-WebSocket-Version: 13",
    ]
    if auth:
        lines.append(f"Authorization: {auth}")
    req = ("\r\n".join(lines) + "\r\n\r\n").encode("ascii")
    sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    sock.settimeout(timeout)
    try:
        sock.connect(unix_listen)
        sock.sendall(req)
        buf = b""
        while b"\r\n\r\n" not in buf:
            chunk = sock.recv(4096)
            if not chunk:
                return
            buf += chunk
        # Send one masked text WS frame: {"type":"mse","value":"avc1.640029"}
        payload = b'{"type":"mse","value":"avc1.640029"}'
        mask = os.urandom(4)
        masked = bytes(b ^ mask[i % 4] for i, b in enumerate(payload))
        frame = bytes([0x81, 0x80 | len(payload)]) + mask + masked
        sock.sendall(frame)
        try:
            sock.recv(1024)
        except OSError:
            pass
    finally:
        sock.close()


def _internal_name(name):
    prev = os.environ.get("SENTINEL_APP_SECRET")
    try:
        os.environ["SENTINEL_APP_SECRET"] = SECRET
        sys.path.insert(0, str(APP))
        import appsecret
        return appsecret.internal_stream_name(name)
    finally:
        if prev is None:
            os.environ.pop("SENTINEL_APP_SECRET", None)
        else:
            os.environ["SENTINEL_APP_SECRET"] = prev


def e2e(go2rtc_bin, scratch, label, secret, dirname, expect_run):
    """Render the config with the real code (paths under `dirname`), start the real go2rtc, request the stream."""
    base = scratch / label
    d = base / dirname
    d.mkdir(parents=True)
    fake = d / "python"
    fake.write_text(FAKE)
    fake.chmod(0o755)
    relay, st = d / "hikrelay.py", d / "settings.json"
    relay.write_text("")
    st.write_text("{}")
    cfg = base / "go2rtc.yaml"
    work = base / "cwd"
    work.mkdir()
    marker = base / "marker.txt"
    want = [str(relay), "stream", "--settings", str(st), "--channel-id", "c1", "--kind", "main", "--out"]
    res, out = run_child("render", {"paths": {"p": [str(fake), str(relay), str(st)]}, "config": str(cfg)}, secret, scratch)
    if res is None:
        check(f"{label}: render the config", False, out[-300:])
        return
    unix_listen, auth, rtsp_port = _parse_api(cfg)
    stream_main = _internal_name("c1_main") if secret else "c1_main"
    expected_rtsp_port = rtsp_port or PORTS["SENTINEL_RTSP_PORT"]
    env = {"PATH": "/usr/bin:/bin", "FAKE_MARKER": str(marker), "HOME": str(base)}
    log = open(base / "go2rtc.log", "wb")
    p = subprocess.Popen([go2rtc_bin, "-config", str(cfg)], stdout=log, stderr=subprocess.STDOUT, env=env, cwd=str(work))
    try:
        up = False
        for _ in range(60):
            try:
                _api_get(unix_listen, auth, "/api/streams", timeout=1)
                up = True
                break
            except Exception:   # noqa: BLE001
                time.sleep(0.1)
        check(f"{label}: go2rtc started on the scratch ports", up, (base / "go2rtc.log").read_text()[-300:])
        if not up:
            return
        try:   # the request starts the exec: source; it ends in an error because the fake script exits at once
            if unix_listen:
                _trigger_ws_stream(unix_listen, auth, stream_main, timeout=5)
            else:
                urllib.request.urlopen(f"http://127.0.0.1:{PORTS['SENTINEL_API_PORT']}/api/stream.mp4?src={stream_main}",
                                       timeout=5).read(10)
        except Exception:   # noqa: BLE001
            pass
        for _ in range(60):
            if any(m.read_text().split("\n")[:-1][:9] == want for m in base.glob("marker.txt.*")):
                break
            time.sleep(0.1)
        time.sleep(0.3)
    finally:
        p.terminate()
        try:
            p.wait(5)
        except subprocess.TimeoutExpired:
            p.kill()
        log.close()
    invocations = [m.read_text().split("\n")[:-1] for m in sorted(base.glob("marker.txt.*"))]
    ran = bool(invocations)
    if expect_run:
        check(f"{label}: the script under the odd path ran", ran, (base / "go2rtc.log").read_text()[-300:])
        if ran:
            good = any(args[:9] == want and len(args) == 10
                       and args[9].startswith(f"rtsp://127.0.0.1:{expected_rtsp_port}/")
                       for args in invocations)
            check(f"{label}: argv arrives whole (relay, stream, --settings, settings path, ...)",
                  good, invocations)
    else:
        check(f"{label}: unquoted spaced path does not run (today's behaviour, unchanged)", not ran)
    inj = [str(x) for x in scratch.rglob("INJ*")]
    check(f"{label}: no injected command ran", not inj, inj)


def e2e_refused(go2rtc_bin, scratch, label, dirname, secret=True):
    """Settings path under a dir with `#` (red-team F1): the channel is refused and absent, and go2rtc,
    which would otherwise die on the '#' in its config, stays up on the preload-only config."""
    base = scratch / label
    d = base / dirname
    d.mkdir(parents=True)
    fake = d / "python"
    fake.write_text(FAKE)
    fake.chmod(0o755)
    relay, st = base / "hikrelay.py", d / "settings.json"
    relay.write_text("")
    st.write_text("{}")
    cfg = base / "go2rtc.yaml"
    work = base / "cwd"
    work.mkdir()
    res, out = run_child("render", {"paths": {"p": [str(fake), str(relay), str(st)]}, "config": str(cfg)}, secret, scratch)
    if res is None:
        check(f"{label}: render the config", False, out[-300:])
        return
    unix_listen, auth, _rtsp_port = _parse_api(cfg)
    log = open(base / "go2rtc.log", "wb")
    p = subprocess.Popen([go2rtc_bin, "-config", str(cfg)], stdout=log, stderr=subprocess.STDOUT,
                         env={"PATH": "/usr/bin:/bin", "HOME": str(base)}, cwd=str(work))
    try:
        body = None
        for _ in range(60):
            try:
                body = _api_get(unix_listen, auth, "/api/streams", timeout=1).decode()
                break
            except Exception:   # noqa: BLE001
                time.sleep(0.1)
        check(f"{label}: go2rtc answers /api/streams", body is not None, (base / "go2rtc.log").read_text()[-300:])
        time.sleep(0.5)
        check(f"{label}: go2rtc is still alive after start", p.poll() is None, (base / "go2rtc.log").read_text()[-300:])
        internal_ids = [_internal_name(f"c1_{k}") for k in ("sub", "main", "main_h264")] if secret else []
        check(f"{label}: the refused channel is absent from the streams",
              body is not None and "c1_" not in body and not any(i in body for i in internal_ids), body)
    finally:
        p.terminate()
        try:
            p.wait(5)
        except subprocess.TimeoutExpired:
            p.kill()
        log.close()


def main():
    if sys.platform != "darwin":
        print("SKIP: macOS only")
        sys.exit(0)
    scratch = Path(tempfile.mkdtemp(prefix="go2rtcexec-", dir="/private/tmp" if Path("/private/tmp").is_dir() else None))
    (scratch / "data").mkdir()
    try:
        run(scratch)
    finally:
        shutil.rmtree(scratch, ignore_errors=True)
    print(f"{sum(PASS)}/{len(PASS)} passed")
    sys.exit(0 if all(PASS) else 1)


def run(scratch):
    g2 = find_go2rtc()
    check("go2rtc binary available for the end-to-end cases", g2 is not None)
    if g2:
        e2e(g2, scratch, "e2e set, `sp ace` dir", True, "sp ace", True)
        e2e(g2, scratch, "e2e set, $ ; ` ' \\ ( ) in the dir name", True,
            "we ird $x; `touch INJ2` $(touch INJ) 'q' \\z", True)
        e2e(g2, scratch, "e2e unset, `sp ace` dir", False, "sp ace", True)
        e2e_refused(g2, scratch, "e2e set, `d x#y` dir refused", "d x#y")
        e2e(g2, scratch, "e2e unset, $ ; ` ' \\ ( ) in the dir name", False,
            "we ird $x; `touch INJ2` $(touch INJ) 'q' \\z", True)
        e2e_refused(g2, scratch, "e2e unset, `d x#y` dir refused", "d x#y", secret=False)


if __name__ == "__main__":
    if len(sys.argv) > 2 and sys.argv[1] == "--child":
        child(sys.argv[2])
    else:
        main()
