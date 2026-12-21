"""Tiny raw WebSocket stub for the U-03 gap tests (PlaybackSocketGapTests.swift). Not the real handler: it speaks just
enough RFC 6455 to script behaviours the real fixture cannot (abort without a close frame, a frame over 1 MiB) and to
record the raw upgrade request. Loopback only, no files except --capture-file (never the repo `data/`).

    python3 tools/mac_playback_ws_stub.py --mode {big,abort-playing,abort-segment,capture} [--size N]
                                          [--capture-file F] [--port N]

  big             sends `playing`, then one binary keyframe [1][t f64 BE][Annex-B AU], AU = --size bytes
                  (default 2 MiB, over URLSession's 1 MiB default), then closes 1000
  abort-playing   sends `playing`, then drops the TCP connection (client sees 1006, no close frame)
  abort-segment   sends `segment` (no `playing`), then drops the connection
  capture         sends `playing`, then closes 1000
  Every upgrade request's raw header block is appended to --capture-file (if given) as one JSON line
  {"n": <connection number>, "request": "<raw request text>"}.
  stdout: `READY <port>`; the port is --port, else the first free one in 18600..18699.
"""
import argparse
import base64
import hashlib
import json
import socket
import struct
import sys
import threading

GUID = b"258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
PLAYING = {"type": "playing", "codec": "hevc", "time_source": "calibration", "approx": False,
           "display_from": 1792000000.25, "first_utc": 1791999970.5, "bound_s": 0.75, "scale": "1"}
SEGMENT = {k: v for k, v in PLAYING.items() if k not in ("type", "scale")}
SEGMENT["type"] = "segment"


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


def text(obj):
    return frame(1, json.dumps(obj).encode())


def handle(conn, n, args):
    try:
        conn.settimeout(10)
        buf = b""
        while b"\r\n\r\n" not in buf:
            d = conn.recv(4096)
            if not d:
                return
            buf += d
        req = buf.split(b"\r\n\r\n")[0].decode("latin-1")
        if args.capture_file:
            with open(args.capture_file, "a") as f:
                f.write(json.dumps({"n": n, "request": req}) + "\n")
        key = [l.split(":", 1)[1].strip() for l in req.split("\r\n")[1:] if l.lower().startswith("sec-websocket-key:")][0]
        acc = base64.b64encode(hashlib.sha1(key.encode() + GUID).digest()).decode()
        conn.sendall(("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                      f"Sec-WebSocket-Accept: {acc}\r\n\r\n").encode())
        if args.mode == "abort-segment":
            conn.sendall(text(SEGMENT))
            conn.shutdown(socket.SHUT_RDWR)   # no close frame: the client sees an abnormal closure
            return
        conn.sendall(text(PLAYING))
        if args.mode == "abort-playing":
            conn.shutdown(socket.SHUT_RDWR)
            return
        if args.mode == "big":
            au = b"\x00\x00\x00\x01" + bytes((i * 7 + 3) & 0xFF for i in range(args.size - 4))
            conn.sendall(frame(2, b"\x01" + struct.pack(">d", 1792000000.5) + au))
        conn.sendall(frame(8, struct.pack(">H", 1000)))
        conn.settimeout(2)
        try:
            conn.recv(4096)   # let the client's close reply arrive before we drop the TCP connection
        except OSError:
            pass
    except OSError:
        pass
    finally:
        conn.close()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--mode", required=True, choices=("big", "abort-playing", "abort-segment", "capture"))
    ap.add_argument("--size", type=int, default=2 * 1024 * 1024)
    ap.add_argument("--capture-file")
    ap.add_argument("--port", type=int, default=0)
    args = ap.parse_args()
    srv = socket.socket()
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    for port in ([args.port] if args.port else range(18600, 18700)):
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
