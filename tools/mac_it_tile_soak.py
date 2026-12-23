#!/usr/bin/env python3
"""macOS soak test for U-32: N live tiles (real Swift client, decoder and tile pipeline) against synthetic cameras.

    .venv/bin/python3 tools/mac_it_tile_soak.py                                  # 1 tile, 10 s (CI and gate)
    .venv/bin/python3 tools/mac_it_tile_soak.py --tiles 1 --seconds 60           # U-32 done-when (LOCAL ONLY)
    .venv/bin/python3 tools/mac_it_tile_soak.py --tiles 16 --seconds 60 --kill-go2rtc   # AC-303/AC-304 (LOCAL ONLY)

Starts a backend with a scratch data dir, random loopback ports, a throwaway app secret and testsrc cameras at
25 fps, then drives SentinelEyeTests/TileSoakTests through xcodebuild and judges the JSON it writes. In CI (or with
--software) decode is in software and only "no decode errors, every tile plays, back within 30 s" is asserted, as a
hosted VM's timings are not evidence. Otherwise: hardware decode, 0 dropped, and with --kill-go2rtc the first tile
back within 2 s and all within 4 s. Never touches data/, .env or any recorder.

SENTINEL_IT_DERIVED overrides xcodebuild's DerivedData path (default: <repo>/.dd).
"""
import argparse
import json
import os
import secrets
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
from pathlib import Path

HERE = Path(__file__).resolve()
ROOT = HERE.parent.parent
sys.path.insert(0, str(HERE.parent))
import mac_it_live_mse as rig  # noqa: E402  (U-31's harness: binaries, ports, process-group teardown)

FPS = 25
OUTAGE_GAP = 0.5     # a pause between two pictures longer than this is an outage
STILL_PLAYING = 6.0  # back means a picture this close to the end of the run (AC-304: live = a frame within 6 s)
PASS = []


def check(name, ok, extra=""):
    PASS.append(bool(ok))
    extra = " ".join(str(extra).split())[:300]
    print(("PASS " if ok else "FAIL ") + name + (f"  [{extra}]" if extra and not ok else ""), flush=True)


def finish():
    print(f"{sum(PASS)}/{len(PASS)} passed")
    sys.exit(0 if PASS and all(PASS) else 1)


# ---- child backend (own session/process group) ----

def run_child_backend(port: int, ffmpeg_bin: str):
    import asyncio
    import uvicorn

    sys.path.insert(0, str(ROOT / "app"))
    import go2rtc as g2
    import server

    original = g2.source_for

    # go2rtc derives an exec source's publish URL from its command line, so the title keeps each channel's command
    # unique: identical cameras collide on one URL when go2rtc restarts and they all publish again.
    def camera(channel_id: str) -> str:
        return (f"exec:{ffmpeg_bin} -hide_banner -loglevel error -re -f lavfi -i testsrc=size=320x240:rate={FPS} "
                f"-c:v libx264 -preset ultrafast -tune zerolatency -g {FPS} -pix_fmt yuv420p "
                f"-metadata title={channel_id} -rtsp_transport tcp -f rtsp {{output}}")

    def synthetic(settings_obj, ch, kind="sub", **kwargs):
        return camera(ch.id) if kind == "sub" else original(settings_obj, ch, kind, **kwargs)

    g2.source_for = synthetic

    sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    sock.bind(("127.0.0.1", port))
    sock.listen(64)

    async def serve():
        config = uvicorn.Config(server.app, log_level="warning", proxy_headers=False, access_log=False)
        print(f"READY {port}", flush=True)
        await uvicorn.Server(config).serve(sockets=[sock])

    asyncio.run(serve())


def start_backend(scratch: Path, go2rtc_bin: Path, ffmpeg_bin: str, secret: str, tiles: int):
    data_dir = scratch / "data"
    data_dir.mkdir(mode=0o700)
    used: set[int] = set()

    def port_for_us() -> int:
        port = rig.free_port(rig.FORBIDDEN_PORTS | used)
        used.add(port)
        return port

    settings_file = data_dir / "settings.json"
    settings_file.write_text(json.dumps({
        "connection": {"host": "192.0.2.10", "username": "synthuser", "password": "synthpass-never-used",
                       "rtsp_port": 554, "http_port": 80, "encrypted": False},
        "channels": [{"id": f"t{n}", "channel": n, "name": f"Synthetic {n}", "enabled": True}
                     for n in range(1, tiles + 1)],
    }))
    os.chmod(settings_file, 0o600)
    port = port_for_us()
    env = {
        "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
        "HOME": str(scratch),
        "TMPDIR": str(scratch),
        "SENTINEL_DATA": str(data_dir),
        "SENTINEL_GO2RTC": str(go2rtc_bin),
        "SENTINEL_FFMPEG": ffmpeg_bin,
        "SENTINEL_WEBRTC_BIND": "127.0.0.1",
        "SENTINEL_WEBRTC_PORT": str(port_for_us()),
        "SENTINEL_APP_SECRET": secret,
        "PYTHONDONTWRITEBYTECODE": "1",
    }
    with open(scratch / "backend.err", "w") as err:
        proc = subprocess.Popen(
            [sys.executable, str(HERE), "--child-backend", "--port", str(port), "--ffmpeg", ffmpeg_bin],
            stdout=subprocess.PIPE, stderr=err, text=True, env=env, start_new_session=True,
        )
    return proc, port


def go2rtc_pids(backend_pid: int, go2rtc_bin: Path) -> list[int]:
    return [pid for pid, command in rig.process_tree(backend_pid)
            if command.startswith(str(go2rtc_bin)) and "-config" in command]


# ---- xcodebuild ----

def xcodebuild(action: str, derived: Path, *extra: str) -> list[str]:
    return ["xcodebuild", action, "-project", str(ROOT / "mac" / "SentinelEye.xcodeproj"), "-scheme", "SentinelEye",
            "-destination", "platform=macOS,arch=arm64", "-derivedDataPath", str(derived),
            "CODE_SIGN_IDENTITY=-", "CODE_SIGNING_REQUIRED=NO", *extra]


def build(derived: Path) -> bool:
    code, output = rig.run_group(["xcodegen", "generate", "--spec", str(ROOT / "mac" / "project.yml")],
                                 dict(os.environ), timeout=120.0)
    if code == 0:
        code, output = rig.run_group(xcodebuild("build-for-testing", derived), dict(os.environ), timeout=900.0)
    if code != 0:
        errors = [line for line in output.splitlines() if "error:" in line]
        print("\n".join(errors[:25]) or output[-4000:])
    check("app and tests build (xcodebuild build-for-testing)", code == 0, f"exit={code}")
    return code == 0


def kill_test_hosts(derived: Path) -> None:
    """A hung test host is not in xcodebuild's process group; only those built into our DerivedData are ours."""
    for pid, (_, command) in rig.process_table().items():
        if command.startswith(str(derived / "Build")) and "SentinelEye.app/Contents/MacOS" in command:
            try:
                os.kill(pid, signal.SIGKILL)
            except ProcessLookupError:
                pass


def wait_for_file(path: Path, proc: subprocess.Popen, timeout: float) -> bool:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if path.exists():
            return True
        if proc.poll() is not None:
            return False
        time.sleep(0.1)
    return False


def recovery_after(times: list[float], killed_at: float, ended_at: float):
    """Seconds from the kill to the first picture after the outage; 0.0 if the tile was back before a gap over
    OUTAGE_GAP could be seen; None if it never came back (a few buffered pictures after the kill are not a return)."""
    if not times or ended_at - times[-1] > STILL_PLAYING:
        return None
    for previous, current in zip(times, times[1:]):
        if current - previous > OUTAGE_GAP and current > killed_at:
            return current - killed_at
    return 0.0


def judge(report: dict, args, software: bool, seconds: int, killed_at: float | None, ended_at: float) -> None:
    tiles = report["tiles"]
    summary = [{k: v for k, v in tile.items() if k != "pictureTimes"} for tile in tiles]
    check(f"all {args.tiles} tile(s) became live", report["becameLive"] and len(tiles) == args.tiles, summary)
    check("0 decode errors", all(not tile["errors"] for tile in tiles), [tile["errors"][:5] for tile in tiles])
    stuck = [f"t{n}: {t['status']} starts={t['starts']} {t['streamState']} {' '.join(t['streamError'].split())[:400]}"
             for n, t in enumerate(tiles, 1) if t["status"] != "live"]
    check("every tile is live at the end", not stuck, "see below")
    for line in stuck:
        print(f"     {line}")
    playing = seconds - (10 if killed_at else 0)
    minimum = playing if software else int(0.95 * FPS * playing)
    check(f"every tile decoded at least {minimum} pictures in {seconds} s",
          all(tile["pictures"] >= minimum for tile in tiles), [tile["pictures"] for tile in tiles])
    if not software:
        counts = [{k: tile[k] for k in ("received", "submitted", "pictures", "dropped")} for tile in tiles]
        check("0 dropped: every sample received was decoded",
              all(tile["dropped"] == 0 and abs(tile["received"] - tile["submitted"]) <= 1
                  and tile["submitted"] - tile["pictures"] <= 2 for tile in tiles), counts)
        check("H.264 decoded in hardware", all(tile["hardware"] and all(tile["hardware"]) for tile in tiles),
              [tile["hardware"] for tile in tiles])
    if killed_at:
        back = [recovery_after(tile["pictureTimes"], killed_at, ended_at) for tile in tiles]
        shown = ["never" if value is None else f"<{OUTAGE_GAP}" if value == 0.0 else round(value, 2) for value in back]
        print(f"     seconds from the go2rtc kill to the next picture: {shown}")
        never = [f"t{n}" for n, value in enumerate(back, 1) if value is None]
        returned = not never
        check("every tile came back after the go2rtc kill", returned, f"never back: {never}")
        if software:
            check("every tile back within 30 s", returned and max(back) <= 30.0, shown)
        else:
            check("first tile back within 2 s (AC-304)", returned and min(back) <= 2.0, shown)
            check("all tiles back within 4 s (AC-304)", returned and max(back) <= 4.0, shown)


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--tiles", type=int, default=1)
    parser.add_argument("--seconds", type=int, default=10)
    parser.add_argument("--kill-go2rtc", action="store_true")
    parser.add_argument("--software", action="store_true", default=rig.is_ci())
    parser.add_argument("--child-backend", action="store_true", help=argparse.SUPPRESS)
    parser.add_argument("--port", type=int, default=0, help=argparse.SUPPRESS)
    parser.add_argument("--ffmpeg", default="", help=argparse.SUPPRESS)
    args = parser.parse_args()

    if args.child_backend:
        run_child_backend(args.port, args.ffmpeg)
        return
    if sys.platform != "darwin":
        print("SKIP: macOS only")
        sys.exit(0)
    if not 1 <= args.tiles <= 16 or args.seconds < 5:
        parser.error("--tiles 1..16 and --seconds >= 5")

    go2rtc_bin, go2rtc_error = rig.resolve_go2rtc_bin()
    ffmpeg_bin, ffmpeg_error = rig.resolve_ffmpeg_bin()
    missing = go2rtc_error or ffmpeg_error or next(
        (f"{tool} not found on PATH" for tool in ("xcodegen", "xcodebuild") if not shutil.which(tool)), None)
    if missing:
        print(("FAIL: " if rig.is_ci() else "SKIP: ") + missing)
        sys.exit(1 if rig.is_ci() else 0)

    derived = Path(os.environ.get("SENTINEL_IT_DERIVED") or ROOT / ".dd")
    if not build(derived):
        finish()

    # A kill needs time on both sides of it, whatever --seconds says.
    seconds = max(args.seconds, 45) if args.kill_go2rtc else args.seconds
    scratch = Path(tempfile.mkdtemp(prefix="sentinel-u32-soak-"))
    secret = "u32-tile-soak-secret-" + rig.b64url_unpadded(secrets.token_bytes(24))
    trees = []
    backend = runner = None
    try:
        backend, port = start_backend(scratch, go2rtc_bin, ffmpeg_bin, secret, args.tiles)
        up = rig.wait_for_ready(backend, timeout=15.0) and rig.wait_for_go2rtc(port, timeout=15.0)
        check("synthetic rig is up", up, (scratch / "backend.err").read_text()[-600:])
        if not up:
            raise SystemExit(1)

        out = scratch / "soak.json"
        env = dict(os.environ, **{f"TEST_RUNNER_SENTINEL_SOAK_{key}": str(value) for key, value in {
            "OUT": out, "PORT": port, "SECRET": secret, "TILES": args.tiles, "SECONDS": seconds,
            "SOFTWARE": int(args.software),
        }.items()})
        log = scratch / "xcodebuild.log"
        with open(log, "w") as sink:
            runner = subprocess.Popen(
                xcodebuild("test-without-building", derived, "-only-testing:SentinelEyeTests/TileSoakTests"),
                stdout=sink, stderr=subprocess.STDOUT, env=env, start_new_session=True,
            )
        killed_at = None
        ready = wait_for_file(Path(f"{out}.ready"), runner, timeout=240.0)
        if ready and args.kill_go2rtc:
            time.sleep(seconds / 3)
            pids = go2rtc_pids(backend.pid, go2rtc_bin)
            check("found the rig's go2rtc to kill", bool(pids))
            trees.append(rig.process_tree(backend.pid))  # so the killed go2rtc's ffmpegs are swept below
            killed_at = time.time() if pids else None
            for pid in pids:
                os.kill(pid, signal.SIGKILL)
        try:
            runner.wait(timeout=seconds + 180)
        except subprocess.TimeoutExpired:
            pass
        ran = runner.poll() == 0 and out.is_file()
        check("TileSoakTests ran to the end", ran, f"exit={runner.poll()} result={out.is_file()}")
        if ran:
            # The test writes its report as soon as the measured run ends, so the file's time is the run's end.
            judge(json.loads(out.read_text()), args, args.software, seconds, killed_at, out.stat().st_mtime)
        else:
            print(log.read_text()[-3000:])
    finally:
        if runner and runner.poll() is None:
            os.killpg(runner.pid, signal.SIGKILL)
            runner.wait()
            kill_test_hosts(derived)
        if backend:
            rig.stop_backend(backend, trees)
            left = rig.survivors(trees)
            check("no process left behind", not left, left)
            for pid, _ in left:
                os.kill(pid, signal.SIGKILL)
        shutil.rmtree(scratch, ignore_errors=True)
    finish()


if __name__ == "__main__":
    main()
