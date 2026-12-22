"""macOS end-to-end checks for U-85 (docs/mac/SPEC.md SEC-d; M-009; PLAN U-85 "rig ps scan"; no app secret).

A synthetic recorder (a second go2rtc serving ffmpeg test patterns) sits behind a counting TCP proxy. The config the
app renders for it is run by the real go2rtc, both c1_main and c1_main_h264 are watched, and then:
  - no process under go2rtc has the recorder password on its command line (`ps -ww -axo pid,ppid,args`);
  - go2rtc's ffmpeg reads go2rtc's own c1_main over loopback;
  - the synthetic recorder has one open main-stream session, not two;
  - the transcoded stream really delivers fMP4.

   .venv/bin/python3 tools/mac_it_go2rtc_chain_all.py

go2rtc comes from SENTINEL_GO2RTC, else bin/go2rtc in this checkout or the main checkout; ffmpeg from PATH. Free
loopback ports only, scratch dirs only; nothing touches data/ or a recorder.
"""
import json
import os
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.request
from pathlib import Path

PASS = []


def check(name, ok, extra=""):
    PASS.append(bool(ok))
    extra = " ".join(str(extra).split())[:300]
    print(("PASS " if ok else "FAIL ") + name + (f"  [{extra}]" if extra and not ok else ""))


HERE = Path(__file__).resolve()
ROOT = HERE.parent.parent
APP = ROOT / "app"
DVR_PASS = "rigpass-7f3a"
MAIN_PATH = "Streaming/Channels/101"


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


class CountingProxy:
    """Relays to the synthetic recorder and remembers which open connections asked for the main stream."""

    def __init__(self, target_port):
        self.target = target_port
        self.srv = socket.socket()
        self.srv.bind(("127.0.0.1", 0))
        self.srv.listen(16)
        self.port = self.srv.getsockname()[1]
        self.lock = threading.Lock()
        self.main_open = set()
        self.socks = []
        threading.Thread(target=self._accept, daemon=True).start()

    def _accept(self):
        while True:
            try:
                client, _ = self.srv.accept()
                upstream = socket.create_connection(("127.0.0.1", self.target), timeout=5)
            except OSError:
                return
            upstream.settimeout(None)
            self.socks += [client, upstream]
            threading.Thread(target=self._pipe, args=(client, upstream, client), daemon=True).start()
            threading.Thread(target=self._pipe, args=(upstream, client, None), daemon=True).start()

    def _pipe(self, src, dst, conn_id):
        head = b""
        try:
            while True:
                data = src.recv(65536)
                if not data:
                    break
                if conn_id is not None and len(head) < 8192:
                    head += data
                    if f"/{MAIN_PATH}".encode() in head:
                        with self.lock:
                            self.main_open.add(conn_id)
                dst.sendall(data)
        except OSError:
            pass
        finally:
            if conn_id is not None:
                with self.lock:
                    self.main_open.discard(conn_id)
            for s in (src, dst):
                try:
                    s.shutdown(socket.SHUT_RDWR)
                except OSError:
                    pass

    def main_sessions(self):
        with self.lock:
            return len(self.main_open)

    def close(self):
        for s in [self.srv, *self.socks]:
            try:
                s.close()
            except OSError:
                pass


class Watcher:
    """Reads /api/stream.mp4 in a thread, as a viewer would, until stopped."""

    def __init__(self, api_port, name):
        self.url = f"http://127.0.0.1:{api_port}/api/stream.mp4?src={name}"
        self.data = bytearray()
        self.error = ""
        self.stop = False
        self.thread = threading.Thread(target=self._run, daemon=True)
        self.thread.start()

    def _run(self):
        try:
            with urllib.request.urlopen(self.url, timeout=20) as r:
                while not self.stop:
                    chunk = r.read1(65536)
                    if not chunk:
                        break
                    if len(self.data) < 2_000_000:
                        self.data += chunk
        except Exception as e:   # noqa: BLE001
            self.error = f"{type(e).__name__}: {e}"

    def has_media(self):
        return b"moof" in self.data


def find_go2rtc():
    cands = [os.environ.get("SENTINEL_GO2RTC", ""), str(ROOT / "bin" / "go2rtc")]
    try:   # a linked worktree has no bin/: the main checkout does
        common = subprocess.run(["git", "-C", str(ROOT), "rev-parse", "--git-common-dir"], capture_output=True,
                                text=True).stdout.strip()
        cands.append(str(Path(common).resolve().parent / "bin" / "go2rtc"))
    except Exception:   # noqa: BLE001
        pass
    return next((c for c in cands if c and os.access(c, os.X_OK)), None)


def descendants(root_pid):
    out = subprocess.check_output(["ps", "-ww", "-axo", "pid,ppid,args"], timeout=10).decode("utf-8", "replace")
    rows = [p for p in (l.strip().split(None, 2) for l in out.splitlines()) if len(p) == 3 and p[0].isdigit()]
    found, frontier = {}, {str(root_pid)}
    while frontier:
        frontier = {pid for pid, ppid, _ in rows if ppid in frontier and pid not in found}
        found.update({pid: args for pid, _, args in rows if pid in frontier})
    root = {pid: args for pid, _, args in rows if pid == str(root_pid)}
    return {**root, **found}


def wait_for(cond, seconds):
    end = time.time() + seconds
    while time.time() < end:
        if cond():
            return True
        time.sleep(0.2)
    return bool(cond())


def child():
    spec = json.loads(os.environ["U85_SPEC"])
    sys.path.insert(0, str(APP))
    import hwaccel
    hwaccel._current = ("cpu", None)
    import go2rtc
    from settings import Channel, Connection, Settings
    s = Settings(connection=Connection(host="127.0.0.1", rtsp_port=spec["recorder_port"], http_port=80, username="u",
                                       password=DVR_PASS, encrypted=False),
                 channels=[Channel(id="c1", channel=1)])
    Path(spec["config"]).write_text(go2rtc.render_config(s))


def render(scratch, cfg, recorder_port, api, rtsp, webrtc):
    env = {k: v for k, v in os.environ.items() if not k.startswith("SENTINEL_")}
    env.update(SENTINEL_DATA=str(scratch / "data"), PYTHONDONTWRITEBYTECODE="1", SENTINEL_API_PORT=str(api),
               SENTINEL_RTSP_PORT=str(rtsp), SENTINEL_WEBRTC_PORT=str(webrtc), SENTINEL_WEBRTC_BIND="127.0.0.1",
               U85_SPEC=json.dumps({"config": str(cfg), "recorder_port": recorder_port}))
    r = subprocess.run([sys.executable, str(HERE), "--child"], capture_output=True, text=True, env=env, timeout=120,
                       cwd=str(ROOT))
    return r.returncode == 0 and cfg.exists(), r.stdout + r.stderr


def start(go2rtc_bin, cfg, work, log_path):
    work.mkdir(exist_ok=True)
    env = {k: v for k, v in os.environ.items() if not k.startswith("SENTINEL_")}
    log = open(log_path, "wb")
    p = subprocess.Popen([go2rtc_bin, "-config", str(cfg)], stdout=log, stderr=subprocess.STDOUT, env=env,
                         cwd=str(work), start_new_session=True)
    log.close()
    return p


def stop(p):
    """go2rtc and every ffmpeg it started share one process group."""
    for sig in (signal.SIGTERM, signal.SIGKILL):
        try:
            os.killpg(p.pid, sig)
        except OSError:
            break
        try:
            p.wait(3)
        except subprocess.TimeoutExpired:
            pass
        time.sleep(0.3)


def api_up(port):
    try:
        urllib.request.urlopen(f"http://127.0.0.1:{port}/api/streams", timeout=1).read()
        return True
    except OSError:
        return False


def run(scratch, procs, closers):
    go2rtc_bin, ffmpeg = find_go2rtc(), shutil.which("ffmpeg")
    check("go2rtc and ffmpeg are available", bool(go2rtc_bin and ffmpeg), (go2rtc_bin, ffmpeg))
    if not (go2rtc_bin and ffmpeg):
        return

    cam_api, cam_rtsp = free_port(), free_port()
    cam_cfg = scratch / "camera.yaml"
    source = "ffmpeg:virtual?video=testsrc&size=320x240&fps=10#video=h264"
    cam_cfg.write_text(f'api:\n  listen: "127.0.0.1:{cam_api}"\nrtsp:\n  listen: "127.0.0.1:{cam_rtsp}"\n'
                       'webrtc:\n  listen: ""\n  ice_servers: []\nsrtp:\n  listen: ""\n'
                       f'streams:\n  Streaming/Channels/101: "{source}"\n  Streaming/Channels/102: "{source}"\n')
    procs.append(start(go2rtc_bin, cam_cfg, scratch / "cam", scratch / "camera.log"))
    check("synthetic recorder is up", wait_for(lambda: api_up(cam_api), 10))

    proxy = CountingProxy(cam_rtsp)
    closers.append(proxy.close)
    api, rtsp, webrtc = free_port(), free_port(), free_port()
    cfg = scratch / "go2rtc.yaml"
    ok, out = render(scratch, cfg, proxy.port, api, rtsp, webrtc)
    check("app config rendered", ok, out[-300:])
    if not ok:
        return
    app = start(go2rtc_bin, cfg, scratch / "app", scratch / "go2rtc.log")
    procs.append(app)
    check("app go2rtc is up", wait_for(lambda: api_up(api), 10), (scratch / "go2rtc.log").read_text()[-300:])

    watchers = [Watcher(api, "c1_main"), Watcher(api, "c1_main_h264")]
    closers.extend(lambda w=w: setattr(w, "stop", True) for w in watchers)
    main_w, h264_w = watchers
    check("c1_main delivers fMP4", wait_for(main_w.has_media, 30), main_w.error or len(main_w.data))
    check("c1_main_h264 delivers fMP4", wait_for(h264_w.has_media, 30),
          h264_w.error or (scratch / "go2rtc.log").read_text()[-300:])
    time.sleep(1)

    tree = descendants(app.pid)
    ffmpegs = [a for pid, a in tree.items() if pid != str(app.pid) and "ffmpeg" in a]
    check("a transcoding ffmpeg is running under go2rtc while watched", bool(ffmpegs), list(tree.values()))
    leaking = [a.replace(DVR_PASS, "<password>") for a in tree.values() if DVR_PASS in a]
    check("no process under go2rtc has the recorder password on its command line", not leaking, leaking)
    check("ffmpeg reads go2rtc's own c1_main over loopback",
          any(f"127.0.0.1:{rtsp}/c1_main" in a for a in ffmpegs), [a.replace(DVR_PASS, "<password>") for a in ffmpegs])
    check("the recorder has one open main-stream session while both streams are watched",
          proxy.main_sessions() == 1, f"sessions={proxy.main_sessions()}")


def main():
    if sys.platform != "darwin":
        print("SKIP: macOS only")
        sys.exit(0)
    scratch = Path(tempfile.mkdtemp(prefix="go2rtc-chain-all-it-", dir="/private/tmp"))
    (scratch / "data").mkdir()
    procs, closers = [], []
    try:
        run(scratch, procs, closers)
    finally:
        for c in closers:
            c()
        for p in reversed(procs):
            stop(p)
        shutil.rmtree(scratch, ignore_errors=True)
    print(f"{sum(PASS)}/{len(PASS)} passed")
    sys.exit(0 if PASS and all(PASS) else 1)


if __name__ == "__main__":
    if len(sys.argv) > 1 and sys.argv[1] == "--child":
        child()
    else:
        main()
