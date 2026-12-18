"""Ordering of the app-secret gate and the Origin check on WebSockets (U-13; docs/mac/SPEC.md SEC-a, AC-009).

_ws_admit runs first, so an anonymous socket with a foreign Origin is told 4401 (accepted then closed), not 1008.
After admission the Origin check still applies: foreign Origin -> 1008 (closed before accept), same-origin ->
carries on to the handler's own checks (never 1008). Run with the secret set and unset (child interpreters,
scratch SENTINEL_DATA, raw ASGI like tools/test_app_gate_ws.py). Unset has no anonymous case with no accounts, so
it pins today's admitted outcomes. The secret is random per run and never printed.

   .venv/bin/python3 tools/test_app_gate_ws_origin.py
"""
import asyncio
import datetime
import json
import os
import secrets
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
HOST = "127.0.0.1:8007"
SAME, FOREIGN = "http://" + HOST, "http://evil.example"


def child():
    hdr = os.environ.pop("GATE_TEST_HDR")
    sys.path.insert(0, os.path.join(ROOT, "app"))
    import appsecret
    import server
    server.db.init()
    server.desired_streams = lambda s: {"cam1"}      # so a same-origin /ws gets past its stream check

    class Boom:
        def __init__(self, *a, **k):
            raise OSError("no upstream in tests")
        async def __aenter__(self):
            raise OSError("no upstream in tests")
    server.websockets.connect = Boom

    now = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    paths = {"ws": ("/ws", "src=cam1"),
             "pb": ("/api/playback/ws", "channel=nochan&speed=1&start=" + now)}

    async def drive(path, query, headers):
        scope = {"type": "websocket", "asgi": {"version": "3.0"}, "http_version": "1.1", "scheme": "ws",
                 "path": path, "raw_path": path.encode(), "root_path": "", "query_string": query.encode(),
                 "headers": [(k.lower().encode(), v.encode()) for k, v in headers],
                 "client": ("127.0.0.1", 50000), "server": ("127.0.0.1", 8007), "subprotocols": []}
        sent, n = [], [0]

        async def receive():
            if n[0] == 0:
                n[0] = 1
                return {"type": "websocket.connect"}
            await asyncio.sleep(0.2)
            return {"type": "websocket.disconnect", "code": 1005}

        async def send(m):
            sent.append(m)
        try:
            await asyncio.wait_for(server.app(scope, receive, send), 5)
        except Exception as e:
            return "error:%s" % type(e).__name__
        close = next((m for m in sent if m["type"] == "websocket.close"), None)
        accepted = any(m["type"] == "websocket.accept" for m in sent)
        if close is None:
            return "other"
        return ("accepted+close:%s" if accepted else "refused:%s") % close.get("code", 1000)

    obs = {}
    loop = asyncio.new_event_loop()
    for pn, (path, q) in paths.items():
        for hname, h in (("absent", []), ("correct", [("X-Sentinel-App", hdr)]),
                         ("wrong", [("X-Sentinel-App", hdr[:-1] + ("A" if hdr[-1] != "A" else "B"))])):
            for oname, o in (("foreign", FOREIGN), ("same", SAME), ("none", None)):
                hs = [("Host", HOST)] + h + ([("Origin", o)] if o else [])
                obs["%s/%s/%s" % (pn, hname, oname)] = loop.run_until_complete(drive(path, q, hs))
    print("GATE_OBS " + json.dumps({"enabled": appsecret.enabled(), "obs": obs}))


def run_child(secret_on, secret):
    data = tempfile.mkdtemp(prefix="se-app-gate-wso-")
    env = {k: v for k, v in os.environ.items() if k not in ("SENTINEL_APP_SECRET", "SENTINEL_APP_MODE")}
    env["SENTINEL_DATA"] = data
    env["GATE_TEST_HDR"] = secret if secret_on else "D" * 43
    if secret_on:
        env["SENTINEL_APP_SECRET"] = secret
    p = subprocess.run([sys.executable, os.path.abspath(__file__), "--child"], cwd=ROOT, env=env,
                       capture_output=True, text=True, timeout=300)
    line = next((l for l in p.stdout.splitlines() if l.startswith("GATE_OBS ")), None)
    leak = secret in p.stdout.replace("GATE_OBS", "") or secret in p.stderr
    return p, (json.loads(line[9:]) if line else None), leak


PASS = []


def check(name, ok, extra=""):
    PASS.append(bool(ok))
    print(("PASS " if ok else "FAIL ") + name + (f"  [{extra}]" if extra else ""))


def main():
    if "--child" in sys.argv:
        return child()
    secret = secrets.token_urlsafe(32)
    for on in (True, False):
        tag = "set" if on else "unset"
        p, r, leak = run_child(on, secret)
        check(f"{tag}: child ran, enabled == {on}", r is not None and r["enabled"] is on and p.returncode == 0,
              (p.stderr or "")[-300:].replace(secret, "<secret>"))
        check(f"{tag}: secret not in child output", not leak)
        if not r:
            continue
        o = r["obs"]
        for pn in ("ws", "pb"):
            admitted_foreign = "refused:1008"
            for hname in ("absent", "correct", "wrong"):
                is_admin = (hname == "correct") or not on     # unset: no accounts, header irrelevant
                for oname in ("foreign", "same", "none"):
                    got = o[f"{pn}/{hname}/{oname}"]
                    if not is_admin:
                        want = "accepted+close:4401"      # the gate runs before the Origin check
                        check(f"{tag} {pn} {hname} header + {oname} origin: {want}", got == want, got)
                    elif oname == "foreign":
                        check(f"{tag} {pn} {hname} header + foreign origin: {admitted_foreign}",
                              got == admitted_foreign, got)
                    else:
                        check(f"{tag} {pn} {hname} header + {oname} origin: past the Origin check (not 1008)",
                              got != "refused:1008" and not got.startswith(("error", "other")), got)
    print(f"\n{sum(PASS)}/{len(PASS)} passed")
    sys.exit(0 if all(PASS) else 1)


if __name__ == "__main__":
    main()
