"""Raw WebSocket stub for the U-40 Swift tests: what the real fixture cannot script (a busy stream that still answers
pings, a server ping, fragments, a squatter) plus the app's v2 hello proof, so a client that verifies the engine
first (U-92) can talk to it. Loopback only, synthetic bytes only, no files except --capture-file.

    python3 tools/mac_playback_verified_stub.py --mode MODE [--secret=S] [--capture-file F] [--size N] [--mute-after S]

  ok          101 + `playing` + 3 frames + close 1000, the 101 and the messages in ONE write
  big         one keyframe of --size access-unit bytes, then close 1000
  fragmented  one frame split into 3 WebSocket fragments with a server ping between them, then close 1000
  ping        sends a ping; a pong with the same payload within 5 s -> `queued` then close 1000, else close 1011
  echo        `playing`, then stays open answering pings; a `speed` message is answered with a refused `feed`
  busy        `playing`, then frames without end (100 KB each, times 1/15 s apart); pings are answered, the pong queued
              behind the frames already sent. F.blocked appears when one send stalls over 0.5 s
  busy-mute   as busy, but --mute-after seconds after the upgrade it sends nothing more and ignores pings
  mute        `playing`, then nothing; pings ignored
  squatter    answers the hello with a wrong proof, accepts any upgrade and records every byte it receives
  refuse      answers the upgrade with HTTP 403 (the real handler's close before accept)
  noupgrade   answers the hello, reads the upgrade and never answers it
  abort       `playing`, then drops the TCP connection without a close frame

  --secret    answer GET /api/app/hello with the v2 proof for this secret (same connection as the upgrade)
  capture     JSON lines {"conn", "kind": "request"|"text"|"raw"|"closed"|"unmasked", "data"}
  stdout      `READY <port>`
"""
import argparse
import base64
import hashlib
import hmac
import ipaddress
import json
import select
import socket
import struct
import threading
import time
from urllib.parse import parse_qs, urlsplit

GUID = b"258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
LABEL_V2 = b"sentinel-eye/app-hello/v2"
T0 = 1792000000.5
PLAYING = {"type": "playing", "codec": "h264", "time_source": "calibration", "approx": False,
           "display_from": T0, "first_utc": T0, "bound_s": 0.75, "scale": "1"}
LOCK = threading.Lock()


def record(args, conn_no, kind, data=""):
    if args.capture_file:
        with LOCK, open(args.capture_file, "a") as f:
            f.write(json.dumps({"conn": conn_no, "kind": kind, "data": data}) + "\n")


def norm(host):
    a = ipaddress.ip_address(host.split("%", 1)[0])
    return str(getattr(a, "ipv4_mapped", None) or a)


def proof(secret, nonce, purpose, server, client):
    msg = b"\x00".join([LABEL_V2, base64.urlsafe_b64decode(nonce + "=" * (-len(nonce) % 4)), purpose.encode(),
                        norm(server[0]).encode(), str(server[1]).encode(), norm(client[0]).encode(), str(client[1]).encode()])
    return base64.urlsafe_b64encode(hmac.new(secret.encode(), msg, hashlib.sha256).digest()).rstrip(b"=").decode()


def ws_frame(opcode, payload, fin=True):
    n = len(payload)
    head = bytes([(0x80 if fin else 0) | opcode])
    if n < 126:
        head += bytes([n])
    elif n < 65536:
        head += bytes([126]) + struct.pack(">H", n)
    else:
        head += bytes([127]) + struct.pack(">Q", n)
    return head + payload


def text(obj):
    return ws_frame(1, json.dumps(obj).encode())


def binary(i, au):
    return ws_frame(2, bytes([1 if i == 0 else 0]) + struct.pack(">d", T0 + i / 15) + au)


def access_unit(n):
    return b"\x00\x00\x00\x01" + bytes((i * 7 + 3) & 0x7F | 0x80 for i in range(n - 4))


class Reader:
    def __init__(self, conn, rest=b""):
        self.conn, self.buf = conn, rest

    def take(self, n):
        while len(self.buf) < n:
            d = self.conn.recv(65536)
            if not d:
                raise EOFError
            self.buf += d
        out, self.buf = self.buf[:n], self.buf[n:]
        return out

    def head(self):
        while b"\r\n\r\n" not in self.buf:
            d = self.conn.recv(4096)
            if not d:
                raise EOFError
            self.buf += d
        h, _, self.buf = self.buf.partition(b"\r\n\r\n")
        return h.decode("latin-1")

    def message(self):
        b0, b1 = self.take(2)
        n = b1 & 0x7F
        if n == 126:
            n = struct.unpack(">H", self.take(2))[0]
        elif n == 127:
            n = struct.unpack(">Q", self.take(8))[0]
        masked = bool(b1 & 0x80)
        mask = self.take(4) if masked else b"\0\0\0\0"
        return b0 & 0x0F, bytes(c ^ mask[k % 4] for k, c in enumerate(self.take(n))), masked


def serve_ws(conn, n, args, reader, accept_head):
    send_lock = threading.Lock()
    state = {"since": None, "mute": False, "open": True, "refused_sent": False}
    conn.settimeout(None)

    def send(data):
        with send_lock:
            if state["mute"]:
                return
            state["since"] = time.time()
            conn.sendall(data)
            state["since"] = None

    def pump_client(on_message):
        try:
            while True:
                op, body, masked = reader.message()
                if not masked:
                    record(args, n, "unmasked", op)
                if op == 9 and not state["mute"] and args.mode != "mute":
                    send(ws_frame(10, body))
                elif op == 1:
                    record(args, n, "text", body.decode("utf-8", "replace"))
                    on_message(body)
                elif op == 8:
                    break
        except (OSError, EOFError):
            pass
        state["open"] = False
        record(args, n, "closed")

    playing = text(PLAYING)
    if args.mode == "ok":
        au = access_unit(64)
        conn.sendall(accept_head + playing + binary(0, au) + binary(1, au) + binary(2, au)
                     + ws_frame(8, struct.pack(">H", 1000)))
        return pump_client(lambda _: None)
    conn.sendall(accept_head + playing)
    if args.mode == "abort":
        conn.shutdown(socket.SHUT_RDWR)
        return
    if args.mode == "big":
        send(binary(0, access_unit(args.size)))
        send(ws_frame(8, struct.pack(">H", 1000)))
        return pump_client(lambda _: None)
    if args.mode == "fragmented":
        payload = bytes([1]) + struct.pack(">d", T0) + access_unit(3000)
        send(ws_frame(2, payload[:1000], fin=False))
        send(ws_frame(9, b"mid"))
        send(ws_frame(0, payload[1000:2000], fin=False))
        send(ws_frame(0, payload[2000:]))
        send(ws_frame(8, struct.pack(">H", 1000)))
        return pump_client(lambda _: None)
    if args.mode == "ping":
        send(ws_frame(9, b"srv-ping-7"))
        conn.settimeout(5)
        ok = False
        try:
            while not ok:
                op, body, masked = reader.message()
                ok = op == 10 and body == b"srv-ping-7" and masked
        except (OSError, EOFError):
            pass
        conn.settimeout(None)
        if ok:
            send(text({"type": "queued", "busy": 1, "limit": 2}))
        send(ws_frame(8, struct.pack(">H", 1000 if ok else 1011)))
        return pump_client(lambda _: None)
    if args.mode in ("echo", "mute", "squatter"):
        def on_message(body):
            try:
                m = json.loads(body)
            except ValueError:
                return
            if m.get("type") == "speed" and not state["refused_sent"]:
                state["refused_sent"] = True
                send(text({"type": "feed", "scale": "1", "hold": False, "refused": m.get("scale")}))
        return pump_client(on_message)

    # busy / busy-mute
    threading.Thread(target=pump_client, args=(lambda _: None,), daemon=True).start()
    conn.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 65536)
    au = access_unit(100_000)
    started = time.time()

    def watchdog():
        while state["open"]:
            since = state["since"]
            if since is not None and time.time() - since > 0.5 and args.capture_file:
                open(args.capture_file + ".blocked", "a").write("BLOCKED\n")
                return
            time.sleep(0.05)

    threading.Thread(target=watchdog, daemon=True).start()
    i = 0
    while state["open"]:
        if args.mode == "busy-mute" and time.time() - started > args.mute_after:
            state["mute"] = True
            time.sleep(0.2)
            continue
        send(binary(i, au))
        i += 1
        if i > 300:
            time.sleep(0.02)   # enough to keep the pipe full without burning a core once the consumer is back


def handle(conn, n, args):
    try:
        conn.settimeout(15)
        if args.mode == "squatter":
            seen = bytearray()

            class Tap:
                def recv(_, k):
                    d = conn.recv(k)
                    if d:
                        record(args, n, "raw", d.decode("latin-1"))
                        seen.extend(d)
                    return d

            reader = Reader(Tap())
        else:
            reader = Reader(conn)
        while True:
            head = reader.head()
            record(args, n, "request", head)
            lines = head.split("\r\n")
            target = lines[0].split(" ")[1]
            headers = {l.split(":", 1)[0].strip().lower(): l.split(":", 1)[1].strip() for l in lines[1:] if ":" in l}
            if target.startswith("/api/app/hello"):
                q = parse_qs(urlsplit(target).query)
                value = proof(args.secret or "x" * 43, q["n"][0], q["p"][0], conn.getsockname(), conn.getpeername())
                if args.mode == "squatter":
                    value = "A" * 43
                body = json.dumps({"proof": value, "purpose": q["p"][0]}).encode()
                conn.sendall(b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: "
                             + str(len(body)).encode() + b"\r\nConnection: keep-alive\r\n\r\n" + body)
                continue
            if args.mode == "noupgrade":
                conn.settimeout(None)
                while conn.recv(4096):
                    pass
                break
            if args.mode == "refuse":
                conn.sendall(b"HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
                break
            key = headers["sec-websocket-key"]
            acc = base64.b64encode(hashlib.sha1(key.encode() + GUID).digest()).decode()
            accept = ("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                      f"Sec-WebSocket-Accept: {acc}\r\n\r\n").encode()
            serve_ws(conn, n, args, reader, accept)
            break
    except (OSError, EOFError, KeyError, IndexError, ValueError):
        record(args, n, "closed")
    finally:
        try:
            select.select([], [], [], 0.2)
            conn.close()
        except OSError:
            pass


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--mode", required=True, choices=("ok", "big", "fragmented", "ping", "echo", "busy", "busy-mute",
                                                     "mute", "squatter",
                                                     "refuse", "abort", "noupgrade"))
    ap.add_argument("--secret")
    ap.add_argument("--capture-file")
    ap.add_argument("--size", type=int, default=2 * 1024 * 1024)
    ap.add_argument("--mute-after", type=float, default=45.0)
    args = ap.parse_args()
    srv = socket.socket()
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", 0))
    srv.listen(16)
    print(f"READY {srv.getsockname()[1]}", flush=True)
    n = 0
    while True:
        conn, _ = srv.accept()
        n += 1
        threading.Thread(target=handle, args=(conn, n, args), daemon=True).start()


if __name__ == "__main__":
    main()
