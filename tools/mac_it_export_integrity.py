"""Export integrity, end to end (PLAN U-50, AC-513, AC-514): what the macOS app's client saves is byte-identical to
what GET /api/export/{id}/download serves.

    .venv/bin/python3 tools/mac_it_export_integrity.py

The REAL backend (tools/mac_playback_fixture.py's wiring, with the app secret set) runs on 127.0.0.1 over a scratch
data directory. Real export jobs are made from synthetic video through a stand-in recorder reader: a signed package
per codec this ffmpeg has, a plain clip, and a signed package over 64 MiB (an export can run to two hours). The
Swift test ExportJobsIntegrationTests then downloads each one with the app's own client. No recorder, no footage,
never data/.

With the built app bundle present, tools/test_export.py is also run with the bundled Python and ffmpeg.
"""
import argparse
import datetime
import hashlib
import io
import json
import os
import re
import secrets
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse
import urllib.request
import zipfile
from pathlib import Path

if sys.platform != "darwin":
    print("SKIP: macOS only")
    sys.exit(0)

ROOT = Path(__file__).resolve().parent.parent
SCRATCH = Path(tempfile.mkdtemp(prefix="se-export-it-"))
os.environ["SENTINEL_DATA"] = str(SCRATCH / "data")   # before anything imports the backend
sys.path.insert(0, str(ROOT / "app"))
sys.path.insert(0, str(ROOT / "tools"))

UTC = datetime.timezone.utc
FPS = 15
LIMIT_64_MIB = 64 * 1024 * 1024
PASS = []


def check(name, ok, extra=""):
    ok = bool(ok)
    PASS.append(ok)
    detail = " ".join(str(extra).split())[:400]
    print(("PASS " if ok else "FAIL ") + name + (f"  [{detail}]" if detail and not ok else ""), flush=True)


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


# ------------------------------------------------------------------ synthetic video and a stand-in reader
def synthetic_aus(psess, codec):
    """Access units of a 4 s synthetic Annex-B clip, or None when this ffmpeg can't encode `codec`."""
    enc = {"h264": ["-c:v", "libx264", "-bf", "0", "-g", "30", "-pix_fmt", "yuv420p"],
           "hevc": ["-c:v", "libx265", "-x265-params", "log-level=none:bframes=0:keyint=30", "-pix_fmt", "yuv420p"]}
    out = SCRATCH / f"src.{codec}"
    r = subprocess.run(["ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", f"testsrc2=size=320x240:rate={FPS}",
                        "-t", "4", *enc[codec], "-f", codec, str(out)], capture_output=True, text=True)
    if r.returncode != 0 or not out.exists():
        return None
    au, units = psess.AccessUnits(codec), []
    for nal in re.split(b"\x00\x00\x00\x01|\x00\x00\x01", out.read_bytes()):
        if nal:
            got = au.feed(nal)
            if got:
                units.append(got)
    return units


def make_reader(psess):
    class Reader:
        units, codec = None, "h264"
        preroll = 7.0

        def __init__(self, conn, channel, path, a_const, start_utc, tz, speed="1", adaptive_speeds=None):
            import queue
            self.q = queue.Queue(maxsize=50)
            self.speed = (adaptive_speeds or (speed,))[0]
            self.waiting_for_slot = False
            self.start_t = datetime.datetime.fromisoformat(start_utc).timestamp()
            self.stopped = threading.Event()
            self.units, self.codec = Reader.units, Reader.codec
            self.seg = {"codec": self.codec, "time_source": "calibration", "approx": False, "target": self.start_t,
                        "display_from": self.start_t, "first_utc": self.start_t - Reader.preroll, "bound_s": 1.6,
                        "_a": 0.0, "_offset": 0.0,
                        "_cal": {"a_const": 1.0, "measured_utc": "2026-10-14T00:00:00+00:00", "method": "osd_tick",
                                 "error_estimate": 0.12}}

        def start(self):
            threading.Thread(target=self._run, daemon=True).start()

        def _run(self):
            t, i = self.seg["first_utc"], 0
            while not self.stopped.is_set():
                key, data = self.units[i % len(self.units)]
                self.q.put(psess.Frame(t, key, data, self.seg, t < self.start_t - 0.02))
                t += 1 / FPS
                i += 1

        def stop(self):
            self.stopped.set()
            while not self.q.empty():
                try:
                    self.q.get_nowait()
                except Exception:
                    break

    return Reader


def make_job(export, reader, jid, units, codec, package):
    conn = {"host": "10.0.0.9", "rtsp_port": 554, "http_port": 80, "username": "u", "password": "p",
            "encrypted": False, "key": ""}
    start = datetime.datetime(2026, 11, 10, 8, 41, 47, tzinfo=UTC)
    channels = [{"id": "c1", "channel": 1, "name": "Front Gate", "_tz_offset_min": 330}]
    reader.units, reader.codec = units, codec
    export.start_export(jid, channels, start.isoformat(), (start + datetime.timedelta(seconds=4)).isoformat(),
                        package, "opal", conn)
    deadline = time.time() + 180
    while time.time() < deadline:
        job = export.get_job(jid)
        if job["state"] in ("done", "error", "cancelled"):
            return job
        time.sleep(0.05)
    return export.get_job(jid)


# ------------------------------------------------------------------ package verification
# The exact key sets of manifest version 2 and its signature file as shipped. A key added, renamed or dropped is a
# format change, which needs the user (AGENTS.md).
GOLDEN_TOP = {"app", "clips", "created_utc", "export_id", "manifest_version", "note", "operator", "recorder",
              "requested_range_utc", "signing_key_fingerprint"}
GOLDEN_CLIP = {"calibration", "camera_name", "channel", "codec", "duration_s", "dvr_time_range_local",
               "dvr_time_range_utc", "file", "frame_count", "height", "preroll_s", "sha256", "time_accuracy",
               "time_bound_s", "time_source", "utc_offset_minutes", "width"}
GOLDEN_SIGNATURE = {"algorithm", "public_key_hex", "signature_hex", "signed_file"}
GOLDEN_MEMBERS = {"clip_Front_Gate.mp4", "manifest.json", "signature.json", "verify.html"}


def verify_package(export, path, codec, label):
    from Crypto.Signature import eddsa
    z = zipfile.ZipFile(path)
    names = set(z.namelist())
    check(f"{label}: package holds exactly clip, manifest, signature and verify.html", names == GOLDEN_MEMBERS, names)
    raw = z.read("manifest.json")
    man, sig = json.loads(raw), json.loads(z.read("signature.json"))
    key = eddsa.import_public_key(bytes.fromhex(sig["public_key_hex"]))
    try:
        eddsa.new(key, "rfc8032").verify(raw, bytes.fromhex(sig["signature_hex"]))
        signed = True
    except ValueError:
        signed = False
    check(f"{label}: Ed25519 signature verifies over the downloaded manifest", signed)
    check(f"{label}: manifest names the signing key", man["signing_key_fingerprint"] == export.key_fingerprint(sig["public_key_hex"]))
    check(f"{label}: manifest format unchanged (version 2, exact keys)",
          man["manifest_version"] == 2 and set(man) == GOLDEN_TOP and set(man["clips"][0]) == GOLDEN_CLIP
          and set(sig) == GOLDEN_SIGNATURE, (sorted(man), sorted(man["clips"][0]), sorted(sig)))
    clip = z.read(man["clips"][0]["file"])
    check(f"{label}: clip SHA-256 matches the manifest", hashlib.sha256(clip).hexdigest() == man["clips"][0]["sha256"])
    check(f"{label}: verify.html is the shipped verifier",
          z.read("verify.html") == (ROOT / "app" / "export_assets" / "verify.html").read_bytes())
    extracted = SCRATCH / f"{label}.mp4"
    extracted.write_bytes(clip)
    check(f"{label}: the clip is a stream copy ({codec})", probe_codec(extracted) == codec, probe_codec(extracted))


def probe_codec(path):
    r = subprocess.run(["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries", "stream=codec_name",
                        "-of", "default=nw=1:nk=1", str(path)], capture_output=True, text=True)
    return r.stdout.strip()


# ------------------------------------------------------------------ the bundled interpreter
def bundled_export_suite():
    res = ROOT / "mac" / "build" / "out" / "Sentinel Eye.app" / "Contents" / "Resources"
    python = res / "python" / "bin" / "python3"
    if not python.is_file() or not (res / "bin" / "ffmpeg").is_file():
        print("SKIP tools/test_export.py with the bundled interpreter (no built app bundle)")
        return
    env = {"PATH": f"{res / 'bin'}:/usr/bin:/bin", "HOME": str(SCRATCH)}
    r = subprocess.run([str(python), "-B", "tools/test_export.py"], cwd=ROOT, env=env, capture_output=True, text=True,
                       timeout=600)
    fails = [line for line in r.stdout.splitlines() if line.startswith("FAIL ")]
    check("tools/test_export.py passes with the bundled Python and ffmpeg",
          r.returncode == 0 and not fails and "PASS " in r.stdout, fails or r.stderr[-300:])


def main():
    real_stdout = sys.stdout
    import mac_playback_fixture as fixture   # it points stdout at stderr at import; put it back
    secret = secrets.token_urlsafe(32)
    server, _ = fixture.build(argparse.Namespace(secret=secret, mode="no-accounts", cookies_out=None))
    sys.stdout = real_stdout
    import export
    import playback_session as psess
    import uvicorn

    Reader = make_reader(psess)
    psess.PlaybackReader = Reader
    export.recorder_info = lambda c: {"model": "DS-7208HQHI-K1", "serial": "SYNTHETIC0001", "firmware": "V4.25"}

    jobs = {}   # id -> (codec, package)
    h264 = synthetic_aus(psess, "h264")
    for jid, units, codec, package in (
        ("signed264", h264, "h264", "signed"),
        ("signed265", synthetic_aus(psess, "hevc"), "hevc", "signed"),
        ("plain264", h264, "h264", "plain"),
        # Filler NAL units (type 12) pad every picture: a real package well over 64 MiB that still verifies.
        ("big264", [(k, d + b"\x00\x00\x00\x01\x0c" + b"\xff" * 460_000 + b"\x80") for k, d in h264], "h264", "signed"),
    ):
        if units is None:
            print(f"SKIP {jid} (this ffmpeg has no {codec} encoder)")
            continue
        job = make_job(export, Reader, jid, units, codec, package)
        check(f"{jid}: export job done", job["state"] == "done", job)
        if job["state"] == "done":
            jobs[jid] = (codec, package)

    sock = socket.socket()
    sock.bind(("127.0.0.1", 0))
    sock.listen(64)
    port = sock.getsockname()[1]
    web = uvicorn.Server(uvicorn.Config(server.app, log_level="warning"))
    thread = threading.Thread(target=lambda: web.run(sockets=[sock]), daemon=True)
    thread.start()
    deadline = time.time() + 30
    while not web.started and thread.is_alive() and time.time() < deadline:
        time.sleep(0.02)
    try:
        check("scratch backend started with the app secret", web.started)

        # The reference: what the route serves to a plain HTTP client, and the file behind it.
        served = {}
        for jid in jobs:
            req = urllib.request.Request(f"http://127.0.0.1:{port}/api/export/{jid}/download",
                                         headers={"X-Sentinel-App": secret})
            with urllib.request.urlopen(req, timeout=60) as resp:
                body, disposition = resp.read(), resp.headers.get("Content-Disposition") or ""
            on_disk = export.EXPORT_DIR / export.get_job(jid)["download"]
            served[jid] = (hashlib.sha256(body).hexdigest(), len(body), disposition)
            check(f"{jid}: the download route serves the server's file unchanged", served[jid][0] == sha256_file(on_disk))
        check("big264 is over the 64 MiB a buffered response allows",
              served.get("big264", (None, 0, ""))[1] > LIMIT_64_MIB, served.get("big264"))

        out = SCRATCH / "app"
        out.mkdir()
        env = dict(os.environ)
        env.update(SENTINEL_IT_EXPORT_PORT=str(port), SENTINEL_IT_EXPORT_SECRET=secret,
                   SENTINEL_IT_EXPORT_OUT=str(out), SENTINEL_IT_EXPORT_JOBS=",".join(jobs))
        r = subprocess.run(["swift", "test", "--package-path", str(ROOT / "mac" / "SentinelCore"),
                            "--filter", "ExportJobsIntegrationTests"], env=env, capture_output=True, text=True,
                           timeout=900)
        result = out / "result.json"
        errors = [line for line in (r.stdout + r.stderr).splitlines() if " error:" in line or "recorded an issue" in line]
        check("the app's client ran and downloaded every job", r.returncode == 0 and result.exists(),
              errors[:3] or r.stderr[-300:])
        report = json.loads(result.read_text()) if result.exists() else {}

        for jid, (codec, package) in jobs.items():
            got = out / f"{jid}.download"
            digest, size, disposition = served[jid]
            check(f"{jid}: the app's file is byte-identical to the download (SHA-256)",
                  got.is_file() and sha256_file(got) == digest, f"{got.is_file()} {size}")
            check(f"{jid}: the app reports that digest and size",
                  report.get(jid, {}).get("sha256") == digest and report.get(jid, {}).get("bytes") == str(size),
                  report.get(jid))
            check(f"{jid}: the app keeps the server's file name",
                  report.get(jid, {}).get("name") and report[jid]["name"] in urllib.parse.unquote(disposition),
                  (report.get(jid, {}).get("name"), disposition))
            if package == "signed" and got.is_file():
                verify_package(export, got, codec, jid)
    finally:
        web.should_exit = True
        thread.join(timeout=10)

    bundled_export_suite()


if __name__ == "__main__":
    try:
        main()
    finally:
        shutil.rmtree(SCRATCH, ignore_errors=True)
    print(f"{sum(PASS)}/{len(PASS)} passed")
    sys.exit(0 if PASS and all(PASS) else 1)
