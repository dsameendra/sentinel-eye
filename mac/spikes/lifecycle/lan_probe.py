"""Local Network permission probe: one mDNS query to 224.0.0.251:5353. Touches no LAN host.

Prints one JSON line: whether sendto succeeded, errno name, and any reply seen within 1.5 s.
"""
import errno, json, socket, struct, sys, time

q = struct.pack(">HHHHHH", 0, 0, 1, 0, 0, 0) + b"\x09_services\x07_dns-sd\x04_udp\x05local\x00" + struct.pack(">HH", 12, 1)
out = {"t": time.time(), "pid": __import__("os").getpid()}
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.setsockopt(socket.IPPROTO_IP, socket.IP_MULTICAST_TTL, 255)
try:
    out["sent"] = s.sendto(q, ("224.0.0.251", 5353))
    out["send_error"] = None
except OSError as e:
    out["sent"] = 0
    out["send_error"] = errno.errorcode.get(e.errno, str(e.errno))
s.settimeout(1.5)
try:
    data, addr = s.recvfrom(2048)
    out["reply_bytes"] = len(data)
except (socket.timeout, OSError) as e:
    out["reply_bytes"] = 0
    out["recv_error"] = type(e).__name__ if not isinstance(e, OSError) or e.errno is None else errno.errorcode.get(e.errno)
print(json.dumps(out), flush=True)
sys.exit(0 if out["send_error"] is None else 3)
