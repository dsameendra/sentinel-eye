"""macOS-only end-to-end checks for H-4 exec path quoting (docs/mac/SPEC.md H-4, AC-004; plan U-08, PLAN rule 3).

Split out of tools/test_go2rtc_exec.py (logged change in docs/mac/FROZEN.md): these cases run the real macOS go2rtc
binary, so they run only in the macOS job and locally. The pure string/render/ValueError/desired_streams cases stay
in tools/test_go2rtc_exec.py.

   .venv/bin/python3 tools/mac_it_go2rtc_exec_space.py

go2rtc comes from SENTINEL_GO2RTC, else bin/go2rtc in this checkout or the main checkout. It runs on scratch ports
19011-19013 with a fake "python" script that records its argv. Each render runs in a child interpreter (this file with
--child) so the secret is read at a fresh import. Scratch dirs only; nothing touches data/ or a recorder.
"""
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.request
from pathlib import Path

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


FAKE = '#!/bin/sh\nprintf \'%s\\n\' "$@" > "$FAKE_MARKER"\nexit 1\n'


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
    res, out = run_child("render", {"paths": {"p": [str(fake), str(relay), str(st)]}, "config": str(cfg)}, secret, scratch)
    if res is None:
        check(f"{label}: render the config", False, out[-300:])
        return
    env = {"PATH": "/usr/bin:/bin", "FAKE_MARKER": str(marker), "HOME": str(base)}
    log = open(base / "go2rtc.log", "wb")
    p = subprocess.Popen([go2rtc_bin, "-config", str(cfg)], stdout=log, stderr=subprocess.STDOUT, env=env, cwd=str(work))
    try:
        api = f"http://127.0.0.1:{PORTS['SENTINEL_API_PORT']}"
        up = False
        for _ in range(60):
            try:
                urllib.request.urlopen(api + "/api/streams", timeout=1).read()
                up = True
                break
            except Exception:   # noqa: BLE001
                time.sleep(0.1)
        check(f"{label}: go2rtc started on the scratch ports", up, (base / "go2rtc.log").read_text()[-300:])
        if not up:
            return
        try:   # the request starts the exec: source; it ends in an error because the fake script exits at once
            urllib.request.urlopen(api + "/api/stream.mp4?src=c1_main", timeout=5).read(10)
        except Exception:   # noqa: BLE001
            pass
        for _ in range(60):
            if marker.exists():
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
    ran = marker.exists()
    if expect_run:
        check(f"{label}: the script under the odd path ran", ran, (base / "go2rtc.log").read_text()[-300:])
        if ran:
            args = marker.read_text().split("\n")[:-1]
            want = [str(relay), "stream", "--settings", str(st), "--channel-id", "c1", "--kind", "main", "--out"]
            check(f"{label}: argv arrives whole (relay, stream, --settings, settings path, ...)",
                  args[:9] == want and len(args) == 10 and args[9].startswith(f"rtsp://127.0.0.1:{PORTS['SENTINEL_RTSP_PORT']}/"),
                  args)
    else:
        check(f"{label}: unquoted spaced path does not run (today's behaviour, unchanged)", not ran)
    inj = [str(x) for x in scratch.rglob("INJ*")]
    check(f"{label}: no injected command ran", not inj, inj)


def e2e_refused(go2rtc_bin, scratch, label, dirname):
    """Secret set, settings path under a dir with `#` (red-team F1): the channel is refused and absent, and go2rtc,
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
    res, out = run_child("render", {"paths": {"p": [str(fake), str(relay), str(st)]}, "config": str(cfg)}, True, scratch)
    if res is None:
        check(f"{label}: render the config", False, out[-300:])
        return
    log = open(base / "go2rtc.log", "wb")
    p = subprocess.Popen([go2rtc_bin, "-config", str(cfg)], stdout=log, stderr=subprocess.STDOUT,
                         env={"PATH": "/usr/bin:/bin", "HOME": str(base)}, cwd=str(work))
    try:
        api = f"http://127.0.0.1:{PORTS['SENTINEL_API_PORT']}"
        body = None
        for _ in range(60):
            try:
                body = urllib.request.urlopen(api + "/api/streams", timeout=1).read().decode()
                break
            except Exception:   # noqa: BLE001
                time.sleep(0.1)
        check(f"{label}: go2rtc answers /api/streams", body is not None, (base / "go2rtc.log").read_text()[-300:])
        time.sleep(0.5)
        check(f"{label}: go2rtc is still alive after start", p.poll() is None, (base / "go2rtc.log").read_text()[-300:])
        check(f"{label}: the refused channel is absent from the streams", body is not None and "c1_" not in body, body)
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
        e2e(g2, scratch, "e2e unset, `sp ace` dir", False, "sp ace", False)
        e2e_refused(g2, scratch, "e2e set, `d x#y` dir refused", "d x#y")


if __name__ == "__main__":
    if len(sys.argv) > 2 and sys.argv[1] == "--child":
        child(sys.argv[2])
    else:
        main()
