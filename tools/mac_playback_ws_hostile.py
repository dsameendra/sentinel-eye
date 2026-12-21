"""Hostile WebSocket server for the U-03 red-team tests (AC-430..AC-434, PlaybackSocketRedTeamTests.swift). Loopback
only, scratch files only. Companion of tools/mac_playback_ws_stub.py (which is frozen).

    python3 tools/mac_playback_ws_hostile.py --mode MODE [--capture-file F] [--target-port N] [--port N]

  flood          upgrade, `playing`, then 8000 binary frames of 100 000 bytes as fast as the socket takes them. A send
                 that is in progress for more than 0.5 s writes the line BLOCKED to <capture-file>.blocked (server-side proof
                 that the client stopped reading). Small send buffer so blocking shows up early.
  redirect       answers every request with `302 Location: http://127.0.0.1:<target-port>/api/playback/ws?...`
  silent         accepts TCP and sends nothing, ever (handshake timeout)
  mute           completes the upgrade, sends `playing`, then never reads or writes again (ignores pings: no pong)
  pong           completes the upgrade, sends `playing`, then reads client frames and answers every ping with a pong
                 (a held feed that is alive); never ends by itself
  Every request's raw header block is appended to --capture-file as {"n":..,"request":..} (modes that read one).
  stdout: `READY <port>`; the port is --port, else the first free one in 18700..18799.
"""
import argparse
import base64
import hashlib
import json
import socket
import struct
import sys
import threading
import time

GUID = b"258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
PLAYING = {"type": "playing", "codec": "hevc", "time_source": "calibration", "approx": False,
           "display_from": 1792000000.25, "first_utc": 1791999970.5, "bound_s": 0.75, "scale": "1"}
KEEP = []   # connections kept referenced so they stay open


def frame(opcode, payload):
    n = len(payload)
    head = bytes([0x80 | opcode])
    if n < 126:
        head += bytes([n])
    elif n < 65536:
        head += bytes([126]) + struct.pack(">H", n)
    else:
        head += bytes([127]) + struct.pack(">Q", n)
    return head + payload


def read_request(conn, args, n):
    buf = b""
    while b"\r\n\r\n" not in buf:
        d = conn.recv(4096)
        if not d:
            return None
        buf += d
    req = buf.split(b"\r\n\r\n")[0].decode("latin-1")
    if args.capture_file:
        with open(args.capture_file, "a") as f:
            f.write(json.dumps({"n": n, "request": req}) + "\n")
    return req, buf.split(b"\r\n\r\n", 1)[1]


def upgrade(conn, req):
    key = [l.split(":", 1)[1].strip() for l in req.split("\r\n")[1:] if l.lower().startswith("sec-websocket-key:")][0]
    acc = base64.b64encode(hashlib.sha1(key.encode() + GUID).digest()).decode()
    conn.sendall(("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                  f"Sec-WebSocket-Accept: {acc}\r\n\r\n").encode())
    conn.sendall(frame(1, json.dumps(PLAYING).encode()))


def read_frames(conn, rest):
    """Yield (opcode, payload) of masked client frames."""
    buf = rest
    while True:
        while len(buf) < 2:
            d = conn.recv(4096)
            if not d:
                return
            buf += d
        op, ln = buf[0] & 0x0F, buf[1] & 0x7F
        i = 2
        if ln == 126:
            while len(buf) < 4:
                buf += conn.recv(4096)
            ln, i = struct.unpack(">H", buf[2:4])[0], 4
        masked = bool(buf[1] & 0x80)
        need = i + (4 if masked else 0) + ln
        while len(buf) < need:
            d = conn.recv(4096)
            if not d:
                return
            buf += d
        mask = buf[i:i + 4] if masked else b"\0\0\0\0"
        body = buf[i + (4 if masked else 0):need]
        body = bytes(b ^ mask[k % 4] for k, b in enumerate(body))
        buf = buf[need:]
        yield op, body


def handle(conn, n, args):
    try:
        conn.settimeout(None)
        if args.mode == "silent":
            KEEP.append(conn)
            return
        got = read_request(conn, args, n)
        if got is None:
            return
        req, rest = got
        if args.mode == "redirect":
            conn.sendall((f"HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:{args.target_port}/api/playback/ws?channel=ch1\r\n"
                          "Content-Length: 0\r\nConnection: close\r\n\r\n").encode())
            conn.close()
            return
        upgrade(conn, req)
        if args.mode == "mute":
            KEEP.append(conn)
            return
        if args.mode == "pong":
            for op, body in read_frames(conn, rest):
                if op == 9:
                    conn.sendall(frame(10, body))
                elif op == 8:
                    break
            return
        if args.mode == "flood":
            conn.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 65536)
            au = b"\x00\x00\x00\x01" + b"\x65" * (100_000 - 4)
            # A watchdog marks BLOCKED while a single sendall has been in progress for more than 0.5 s. Waiting for
            # sendall to return would never see a stall that lasts as long as the consumer sleeps.
            state = {"since": None, "done": False}

            def watchdog():
                while not state["done"]:
                    since = state["since"]
                    if since is not None and time.time() - since > 0.5 and args.capture_file:
                        open(args.capture_file + ".blocked", "a").write("BLOCKED\n")
                        return
                    time.sleep(0.05)

            threading.Thread(target=watchdog, daemon=True).start()
            try:
                for i in range(8000):
                    payload = bytes([1 if i == 0 else 0]) + struct.pack(">d", 1792000000.5 + i / 15) + au
                    state["since"] = time.time()
                    conn.sendall(frame(2, payload))
                    state["since"] = None
            finally:
                state["done"] = True
    except OSError:
        pass
    finally:
        if conn not in KEEP:
            try:
                conn.close()
            except OSError:
                pass


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--mode", required=True, choices=("flood", "redirect", "silent", "mute", "pong"))
    ap.add_argument("--capture-file")
    ap.add_argument("--target-port", type=int, default=1)
    ap.add_argument("--port", type=int, default=0)
    args = ap.parse_args()
    srv = socket.socket()
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    for port in ([args.port] if args.port else range(18700, 18800)):
        try:
            srv.bind(("127.0.0.1", port))
            break
        except OSError:
            continue
    else:
        sys.exit("no free port")
    srv.listen(8)
    print(f"READY {srv.getsockname()[1]}", flush=True)
    n = 0
    while True:
        conn, _ = srv.accept()
        n += 1
        threading.Thread(target=handle, args=(conn, n, args), daemon=True).start()


if __name__ == "__main__":
    main()
