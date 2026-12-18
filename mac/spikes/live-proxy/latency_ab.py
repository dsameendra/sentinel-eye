"""Proxy cost estimate: read the same go2rtc stream at the same time through the backend's /ws proxy (route A)
and straight from go2rtc's /api/ws (stand-in for route B without the Unix socket), match fragments by their
sequence (sizes), and report arrival(proxy) - arrival(direct).  Run with the project venv, rig only.
usage: latency_ab.py <proxy ws url> <direct ws url> <src> [seconds]"""
import asyncio, json, statistics as st, sys, time, websockets

CODECS = "avc1.640029,avc1.64002A,avc1.640033,hvc1.1.6.L153.B0"

async def grab(url, src, secs, out, t_open):
    t0 = time.monotonic()
    async with websockets.connect(f"{url}?src={src}", max_size=None) as ws:
        await ws.send(json.dumps({"type": "mse", "value": CODECS}))
        end = t0 + secs
        while time.monotonic() < end:
            try:
                m = await asyncio.wait_for(ws.recv(), 2)
            except asyncio.TimeoutError:
                break
            if isinstance(m, bytes):
                out.append((len(m), time.monotonic()))
    t_open.append(t0)

async def main(proxy, direct, src, secs):
    a, b, ta, tb = [], [], [], []
    await asyncio.gather(grab(proxy, src, secs, a, ta), grab(direct, src, secs, b, tb))
    # drop the init segment (first message of each), then find the shift that matches the size sequences
    a, b = a[1:], b[1:]
    best = (-1, 0)
    for sh in range(-40, 41):
        n = sum(1 for i in range(60) if 0 <= i + sh < len(b) and i < len(a) and a[i][0] == b[i + sh][0])
        best = max(best, (n, sh))
    n, sh = best
    d = [(a[i][1] - b[i + sh][1]) * 1000 for i in range(len(a)) if 0 <= i + sh < len(b) and a[i][0] == b[i + sh][0]]
    d.sort()
    pc = lambda p: d[min(len(d) - 1, int(len(d) * p))]
    print(f"src={src} matched={len(d)}/{len(a)} shift={sh}  proxy-direct ms: p50={pc(.5):.2f} p95={pc(.95):.2f} p99={pc(.99):.2f} max={d[-1]:.2f} min={d[0]:.2f}")
    print(f"first media fragment after connect: proxy={(a[0][1]-ta[0])*1000:.0f}ms direct={(b[0][1]-tb[0])*1000:.0f}ms")

asyncio.run(main(sys.argv[1], sys.argv[2], sys.argv[3], float(sys.argv[4]) if len(sys.argv) > 4 else 20))
