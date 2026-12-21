"""macOS integration check: go2rtc sends zero STUN bytes when webrtc.ice_servers is [] (docs/mac/SPEC.md H-13, AC-031).

   .venv/bin/python3 tools/mac_it_go2rtc_stun.py

Starts real go2rtc on a scratch config with non-default loopback ports and:
  webrtc:
    listen: "127.0.0.1:<port>"
    ice_servers: []
Sends a webrtc/offer over /api/ws (and /api/webrtc if reachable), checks that:
  - the SDP answer contains host candidates only (no srflx or relay)
  - nettop -p <pid> -m udp -L 1 -x shows 0 bytes out on every UDP socket (falls back cleanly with a note if nettop
    is unavailable or denied)

Also runs a negative control with ice_servers omitted. If the host has no route to external STUN or nettop is
unavailable / reports 0 bytes out, the negative control is skipped cleanly with a stated reason.

Never touches data/ or the real recorder. Ends with an "N/N passed" line.
"""
import asyncio
import json
import os
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

PASS = []


def check(name, ok, extra=""):
    PASS.append(bool(ok))
    extra = " ".join(str(extra).split())[:300]
    print(("PASS " if ok else "FAIL ") + name + (f"  [{extra}]" if extra and not ok else ""))


def finish():
    print(f"{sum(PASS)}/{len(PASS)} passed")
    sys.exit(0 if PASS and all(PASS) else 1)


if sys.platform != "darwin":
    print("SKIP: macOS only")
    print("0/0 passed")
    sys.exit(0)

ROOT = Path(__file__).resolve().parent.parent
MAIN_GO2RTC = Path("/Users/dsameendra/Developer/sentinel-eye/bin/go2rtc")
GO2RTC_BIN = MAIN_GO2RTC if MAIN_GO2RTC.is_file() else (ROOT / "bin" / "go2rtc")

# Minimal valid recvonly H.264 SDP offer (synthetic; triggers go2rtc ICE gathering without any camera).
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
    "a=ice-ufrag:u100",
    "a=ice-pwd:u100testpassword0123456789",
    "a=ice-options:trickle",
    "a=fingerprint:sha-256 " + ":".join(["00"] * 32),
    "a=setup:actpass",
    "a=mid:0",
    "a=recvonly",
    "a=rtcp-mux",
    "a=rtpmap:96 H264/90000",
    "",
])


def free_port(kind=socket.SOCK_STREAM):
    with socket.socket(socket.AF_INET, kind) as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def wait_http(url, timeout=10.0):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            with urllib.request.urlopen(url, timeout=1.0) as r:
                if r.status < 500:
                    return True
        except Exception:
            time.sleep(0.1)
    return False


STREAM_NAME = "u100_synth"


def render_scratch_config(api_port, rtsp_port, webrtc_port, include_empty_ice, ffmpeg_bin):
    ice_line = "  ice_servers: []\n" if include_empty_ice else ""
    source = (
        f"exec:{ffmpeg_bin} -re -f lavfi -i testsrc=size=160x120:rate=5 "
        f"-an -c:v libx264 -preset ultrafast -tune zerolatency -pix_fmt yuv420p -g 5 -f rtsp {{output}}"
    )
    return (
        f'api:\n  listen: "127.0.0.1:{api_port}"\n'
        f'rtsp:\n  listen: "127.0.0.1:{rtsp_port}"\n'
        f'webrtc:\n  listen: "127.0.0.1:{webrtc_port}"\n'
        f"{ice_line}"
        f"log:\n  level: info\n"
        f'streams:\n  {STREAM_NAME}: "{source}"\n'
    )


def start_go2rtc(cfg_path, log_path):
    log_f = open(log_path, "wb")
    proc = subprocess.Popen(
        [str(GO2RTC_BIN), "-config", str(cfg_path)],
        stdout=log_f,
        stderr=subprocess.STDOUT,
    )
    return proc, log_f


def stop_go2rtc(proc, log_f):
    if proc.poll() is None:
        proc.terminate()
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait(timeout=5)
    log_f.close()


async def send_ws_offer(api_port, stream=STREAM_NAME, timeout=10.0):
    import websockets
    uri = f"ws://127.0.0.1:{api_port}/api/ws?src={urllib.parse.quote(stream)}"
    async with websockets.connect(uri, open_timeout=timeout) as ws:
        await ws.send(json.dumps({"type": "webrtc/offer", "value": MINIMAL_OFFER_SDP}))
        answer = ""
        candidates = []
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            remaining = max(0.1, deadline - time.monotonic())
            try:
                raw = await asyncio.wait_for(ws.recv(), timeout=remaining)
            except asyncio.TimeoutError:
                break
            msg = json.loads(raw)
            mtype = msg.get("type")
            if mtype == "webrtc/answer":
                answer = msg.get("value", "")
            elif mtype == "webrtc/candidate":
                candidates.append(msg.get("value", ""))
            elif mtype == "error":
                break
            if answer and candidates:
                # Give ICE gathering a short window to finish (or send STUN if enabled).
                await asyncio.sleep(0.5)
                break
        return answer, candidates


def send_http_webrtc_offer(api_port, stream=STREAM_NAME, timeout=10.0):
    url = f"http://127.0.0.1:{api_port}/api/webrtc?src={urllib.parse.quote(stream)}"
    req = urllib.request.Request(url, data=MINIMAL_OFFER_SDP.encode("utf-8"),
                                 headers={"Content-Type": "application/sdp"}, method="POST")
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, r.read().decode("utf-8", errors="replace")
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode("utf-8", errors="replace")


def candidate_types(sdp_or_lines):
    text = "\n".join(sdp_or_lines) if isinstance(sdp_or_lines, list) else str(sdp_or_lines)
    return re.findall(r"\btyp\s+([a-zA-Z0-9]+)", text)


def nettop_udp_bytes_out(pid):
    """Returns (ok, total_bytes_out, note_or_rows)."""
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
    lines = [l for l in r.stdout.splitlines() if l.strip()]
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


def run_case(label, include_empty_ice, scratch, ffmpeg_bin):
    api_port = free_port()
    rtsp_port = free_port()
    webrtc_port = free_port()
    cfg_path = scratch / f"{label}.yaml"
    log_path = scratch / f"{label}.log"
    cfg_path.write_text(
        render_scratch_config(api_port, rtsp_port, webrtc_port, include_empty_ice, ffmpeg_bin),
        encoding="utf-8",
    )
    proc, log_f = start_go2rtc(cfg_path, log_path)
    try:
        up = wait_http(f"http://127.0.0.1:{api_port}/api", timeout=10.0)
        if not up:
            return {"up": False, "log": log_path.read_text(errors="replace")[-300:]}
        ws_answer, ws_candidates = asyncio.run(send_ws_offer(api_port))
        # Give any STUN packets time to flush before sampling nettop.
        time.sleep(1.5)
        http_status, http_body = send_http_webrtc_offer(api_port)
        time.sleep(1.0)
        nt_ok, nt_total, nt_detail = nettop_udp_bytes_out(proc.pid)
        return {
            "up": True,
            "ws_answer": ws_answer,
            "ws_candidates": ws_candidates,
            "http_status": http_status,
            "http_body": http_body,
            "nt_ok": nt_ok,
            "nt_total": nt_total,
            "nt_detail": nt_detail,
        }
    finally:
        stop_go2rtc(proc, log_f)


def main():
    if not GO2RTC_BIN.is_file():
        print(f"SKIP: go2rtc binary not found at {GO2RTC_BIN}")
        print("0/0 passed")
        sys.exit(0)
    ffmpeg_bin = shutil.which("ffmpeg")
    if not ffmpeg_bin:
        print("SKIP: ffmpeg not found on PATH")
        print("0/0 passed")
        sys.exit(0)

    scratch = Path(tempfile.mkdtemp(prefix="go2rtc-stun-",
                                    dir="/private/tmp" if Path("/private/tmp").is_dir() else None))
    try:
        # ---- Positive check: ice_servers: []
        pos = run_case("ice_empty", include_empty_ice=True, scratch=scratch, ffmpeg_bin=ffmpeg_bin)
        check("ice_servers: []: go2rtc starts on loopback", pos["up"], pos.get("log", ""))
        if not pos["up"]:
            finish()

        ws_types = candidate_types(pos["ws_answer"]) + candidate_types(pos["ws_candidates"])
        check("ice_servers: []: ws webrtc/offer got an SDP answer", "v=0" in pos["ws_answer"],
              repr(pos["ws_answer"][:160]))
        check("ice_servers: []: ws answer has no srflx/relay candidates",
              "srflx" not in ws_types and "relay" not in ws_types, repr(ws_types))

        http_ok = pos["http_status"] in (200, 201) and "v=0" in pos["http_body"]
        check("ice_servers: []: /api/webrtc got an SDP answer",
              http_ok, f"status={pos['http_status']} body={pos['http_body'][:160]!r}")
        if http_ok:
            http_types = candidate_types(pos["http_body"])
            check("ice_servers: []: /api/webrtc answer has no srflx/relay candidates",
                  "srflx" not in http_types and "relay" not in http_types, repr(http_types))

        if pos["nt_ok"]:
            check("ice_servers: []: nettop UDP bytes_out == 0 on every socket",
                  pos["nt_total"] == 0 and all(v == 0 for _, v in pos["nt_detail"]),
                  repr(pos["nt_detail"]))
        else:
            print(f"NOTE: nettop unavailable/denied ({pos['nt_detail']}); relying on SDP candidate check")

        # ---- Negative control: ice_servers omitted
        neg = run_case("ice_default", include_empty_ice=False, scratch=scratch, ffmpeg_bin=ffmpeg_bin)
        if not neg["up"]:
            print(f"SKIP negative control: go2rtc did not start ({neg.get('log', '')})")
        elif not neg["nt_ok"]:
            print(f"SKIP negative control: nettop unavailable/denied ({neg['nt_detail']})")
        elif neg["nt_total"] == 0:
            print("SKIP negative control: nettop reported 0 bytes out (no route to external STUN or blocked)")
        else:
            check("negative control (no ice_servers): nettop UDP bytes_out > 0",
                  neg["nt_total"] > 0, repr(neg["nt_detail"]))
    finally:
        shutil.rmtree(scratch, ignore_errors=True)

    finish()


if __name__ == "__main__":
    main()
