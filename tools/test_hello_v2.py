"""Hello v2 channel binding: vectors, normaliser, rejects, proxy headers (U-98; docs/mac/SPEC.md SEC-a2, AC-021, AC-025,
D-18 rev 2). Written from the spec only.

  proof = base64url(HMAC-SHA256(key = ASCII bytes of the secret,
          msg = "sentinel-eye/app-hello/v2" 0 nonceBytes(decoded 32) 0 purpose 0 serverHost 0 serverPort 0 clientHost 0
                clientPort))[0:43]
  hosts: IP literals only, lowercase, no brackets, zone id stripped, IPv4 without leading zeros, IPv6 RFC 5952, an
  IPv4-mapped IPv6 address converted to IPv4; ports decimal ASCII. server/client = scope["server"] / scope["client"].

The backend app is called in-process as a bare ASGI application with a hand-built scope, so every endpoint shape (IPv6,
mapped, zone id, hostname, missing) can be presented exactly. appsecret reads its environment once at import, so the
app runs in a child interpreter (this file with --child) with a scratch SENTINEL_DATA and the published vector secret.
The parent holds the oracle (stdlib only; it never imports the backend). tools/vectors/hello.json must hold v2 vectors.

   .venv/bin/python3 tools/test_hello_v2.py
"""
import base64
import hashlib
import hmac
import ipaddress
import json
import os
import re
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
VECTORS = os.path.join(HERE, "vectors", "hello.json")
HELLO = "/api/app/hello"
LABEL = b"sentinel-eye/app-hello/v2"
V1_LABEL = b"sentinel-eye/app-hello/v1"
SECRET = "AQgPFh0kKzI5QEdOVVxjanF4f4aNlJuiqbC3vsXM09o"     # published test value, the secret of the vector file

# U-12's refusal list (tools/test_app_gate_proxyext.py): the six old strings plus the extended ones
OLD_PROXY = ["Forwarded", "X-Forwarded-For", "X-Real-IP", "CF-Connecting-IP", "True-Client-IP", "X-Client-IP"]
EXTRA_PROXY = ["X-Original-Forwarded-For", "X-Cluster-Client-IP", "Fastly-Client-IP", "X-Forwarded-Host",
               "X-Forwarded-Proto", "X-Forwarded-Server", "Forwarded-For", "Via", "X-Forwarded-Port",
               "X-Forwarded-Prefix", "X-Forwarded-Anything-Else", "x-forwarded-for-lower", "X-FORWARDED-UPPER",
               "via", "VIA", "forwarded", "x-real-ip", "CF-CONNECTING-IP"]
NEAR_MISS = ["X-Forwarded", "X-Via", "Viax", "X-Forward-Host", "Xforwarded-Host"]


def b64u(raw):
    return base64.urlsafe_b64encode(raw).decode("ascii").rstrip("=")


def norm_host(h):
    ip = ipaddress.ip_address(h.split("%")[0])
    if ip.version == 6 and ip.ipv4_mapped is not None:
        ip = ip.ipv4_mapped
    return str(ip)


def oracle(secret, nonce, purpose, server, client, label=LABEL):
    nb = base64.urlsafe_b64decode(nonce + "=")
    assert len(nb) == 32
    msg = (label + b"\0" + nb + b"\0" + purpose.encode() + b"\0" + norm_host(server[0]).encode() + b"\0"
           + str(int(server[1])).encode() + b"\0" + norm_host(client[0]).encode() + b"\0" + str(int(client[1])).encode())
    return b64u(hmac.new(secret.encode("ascii"), msg, hashlib.sha256).digest())[:43]


# ---------------------------------------------------------------------------------------------- child side

def child():
    sys.path.insert(0, os.path.join(ROOT, "app"))
    import asyncio
    import appsecret  # noqa: F401  (flat; pops SENTINEL_APP_SECRET; before server)
    import server

    class FakeGo2rtc:
        def status(self):
            return {}

        def up(self):
            return True

    server.state["go2rtc"] = FakeGo2rtc()
    server.db.init()
    cases = json.loads(os.environ["HELLO2_CASES"])
    os.environ.pop("HELLO2_CASES", None)

    async def one(c):
        q = c["query"]
        scope = {"type": "http", "asgi": {"version": "3.0"}, "http_version": "1.1", "method": "GET", "scheme": "http",
                 "path": HELLO, "raw_path": HELLO.encode(), "query_string": q.lstrip("?").encode(), "root_path": "",
                 "headers": [(b"host", b"127.0.0.1:8007")] + [(k.lower().encode(), v.encode()) for k, v in c.get("headers", [])]}
        if "server" in c:
            scope["server"] = None if c["server"] is None else tuple(c["server"])
        if "client" in c:
            scope["client"] = None if c["client"] is None else tuple(c["client"])
        msgs = []

        async def receive():
            return {"type": "http.request", "body": b"", "more_body": False}

        async def send(m):
            msgs.append(m)

        await server.app(scope, receive, send)
        st = [m["status"] for m in msgs if m["type"] == "http.response.start"]
        hd = [[k.decode(), v.decode()] for m in msgs if m["type"] == "http.response.start" for k, v in m["headers"]]
        body = b"".join(m.get("body", b"") for m in msgs if m["type"] == "http.response.body").decode("utf-8", "replace")
        return {"s": st[0] if st else None, "h": hd, "b": body}

    async def run():
        return [await one(c) for c in cases]

    print("HELLO2_OBS " + json.dumps(asyncio.run(run())))


# ---------------------------------------------------------------------------------------------- parent side

PASS = []


def check(name, ok, extra=""):
    PASS.append(bool(ok))
    print(("PASS " if ok else "FAIL ") + name + (("  [%s]" % (extra,)) if (extra and not ok) else ""))


def run_child(cases, secret=SECRET):
    data = tempfile.mkdtemp(prefix="se-hello-v2-")
    env = {k: v for k, v in os.environ.items()
           if k not in ("SENTINEL_APP_SECRET", "SENTINEL_APP_MODE", "SENTINEL_ADMIN_PASSWORD")}
    env.update({"SENTINEL_DATA": data, "SENTINEL_APP_SECRET": secret, "SENTINEL_APP_MODE": "1",
                "HELLO2_CASES": json.dumps(cases)})
    p = subprocess.run([sys.executable, os.path.abspath(__file__), "--child"], env=env, cwd=ROOT,
                       capture_output=True, text=True, timeout=300)
    line = [l for l in p.stdout.splitlines() if l.startswith("HELLO2_OBS ")]
    if p.returncode != 0 or not line:
        print("child failed (rc=%s)\n%s" % (p.returncode, (p.stdout + p.stderr)[-2500:].replace(secret, "<SECRET>")))
        return None
    return json.loads(line[0][len("HELLO2_OBS "):])


def body(o):
    try:
        j = json.loads(o["b"])
    except Exception:
        return {}
    return j if isinstance(j, dict) else {}


def refused(o):
    return o["s"] == 400 and "proof" not in o["b"]


def main():
    doc = json.load(open(VECTORS))
    check("vectors file is version 2 with the v2 label", doc.get("version") == 2 and doc.get("label") == "sentinel-eye/app-hello/v2",
          (doc.get("version"), doc.get("label")))
    check("vectors file names the v1 label as withdrawn", "sentinel-eye/app-hello/v1" in doc.get("withdrawn_labels", []))
    vecs, rejects = doc["vectors"], doc["rejects"]
    names = {v["name"] for v in vecs}
    for need in ("ipv4-loopback-http", "ipv4-lan", "ipv6-loopback", "ipv6-zone-stripped", "ipv4-mapped-equals-ipv4",
                 "ports-1-and-65535"):
        check("vector present: " + need, need in names)
    check("every vector's proof equals the independent oracle (file integrity, AC-025)",
          all(v["proof"] == oracle(v["secret"], v["nonce"], v["purpose"], (v["server"]["host"], v["server"]["port"]),
                                   (v["client"]["host"], v["client"]["port"])) for v in vecs))
    check("every vector's 'fields' are the normalised endpoint fields",
          all(v["fields"] == [norm_host(v["server"]["host"]), str(v["server"]["port"]), norm_host(v["client"]["host"]),
                              str(v["client"]["port"])] for v in vecs))
    byname = {v["name"]: v for v in vecs}
    check("IPv4-mapped IPv6 vectors equal the plain IPv4 vector",
          byname["ipv4-mapped-equals-ipv4"]["proof"] == byname["ipv4-loopback-http"]["proof"]
          == byname["ipv4-mapped-hex-form"]["proof"])
    check("a nonce containing 0x00 bytes is among the vectors (decoded bytes, not the text, are hashed)",
          any(base64.urlsafe_b64decode(v["nonce"] + "=")[:1] == b"\0" for v in vecs))
    check("vector proofs are all distinct except the three IPv4-mapped duplicates",
          len({v["proof"] for v in vecs}) == len(vecs) - 3)
    check("both purposes are covered", {v["purpose"] for v in vecs} == {"http", "ws"})

    cases, tags = [], []

    def add(tag, query, server="ok", client="ok", headers=()):
        c = {"query": query, "headers": [list(h) for h in headers]}
        if server != "ok":
            c["server"] = server
        else:
            c["server"] = ["127.0.0.1", 8007]
        if client != "ok":
            c["client"] = client
        else:
            c["client"] = ["127.0.0.1", 50000]
        cases.append(c)
        tags.append(tag)

    for v in vecs:
        add(("vec", v["name"]), "?n=%s&p=%s" % (v["nonce"], v["purpose"]),
            server=[v["server"]["host"], v["server"]["port"]], client=[v["client"]["host"], v["client"]["port"]])
    server_rejects = [r for r in rejects if not r.get("client_side_only")]
    for r in server_rejects:
        sv = None if r["server"] is None else [r["server"]["host"], r["server"]["port"]]
        cl = None if r["client"] is None else [r["client"]["host"], r["client"]["port"]]
        add(("rej", r["name"]), "?n=%s&p=http" % byname["ipv4-loopback-http"]["nonce"], server=sv, client=cl)
    nonce = byname["ipv4-loopback-http"]["nonce"]
    q = "?n=%s&p=http" % nonce
    # scope keys absent altogether (not just None)
    cases.append({"query": q, "headers": []})
    tags.append(("absent", "server+client keys missing"))
    # proxy headers: each refused, on top of a perfectly good endpoint pair
    for h in OLD_PROXY + EXTRA_PROXY:
        add(("proxy", h), q, headers=[(h, "10.9.9.9")])
    add(("proxy", "with matching app header"), q, headers=[("X-Sentinel-App", "x" * 43), ("X-Forwarded-For", "10.9.9.9")])
    add(("proxy", "two proxy headers"), q, headers=[("X-Forwarded-For", "10.9.9.9"), ("Via", "1.1 evil")])
    add(("proxy", "empty value"), q, headers=[("X-Forwarded-For", "")])
    add(("proxy", "ws purpose"), "?n=%s&p=ws" % nonce, headers=[("X-Real-IP", "1.2.3.4")])
    for h in NEAR_MISS:
        add(("near", h), q, headers=[(h, "1")])
    add(("plain", "no proxy header"), q)
    # endpoint sensitivity: each single field changed
    base_s, base_c = ["127.0.0.1", 8007], ["127.0.0.1", 50000]
    add(("sens", "base"), q)
    add(("sens", "server host"), q, server=["127.0.0.2", 8007])
    add(("sens", "server port"), q, server=["127.0.0.1", 8008])
    add(("sens", "client host"), q, client=["127.0.0.2", 50000])
    add(("sens", "client port"), q, client=["127.0.0.1", 50001])
    add(("sens", "swapped"), q, server=base_c, client=base_s)
    add(("sens", "http"), "?n=%s&p=http" % nonce)
    add(("sens", "ws"), "?n=%s&p=ws" % nonce)
    # hostile-but-valid forms of the same endpoint
    add(("norm", "client zone"), q, client=["::1%lo0", 50000])
    add(("norm", "client mapped"), q, client=["::ffff:127.0.0.1", 50000])
    add(("norm", "server mapped"), q, server=["::ffff:127.0.0.1", 8007])
    add(("norm", "uppercase mapped"), q, client=["::FFFF:127.0.0.1", 50000])
    # v1-shaped and v2-lookalike queries stay valid hello requests (the label is not selectable by the caller)
    add(("label", "v1 param ignored"), q + "&v=1")

    res = run_child(cases)
    check("child ran", res is not None)
    if res is None:
        print("\n%d/%d passed" % (sum(PASS), len(PASS)))
        sys.exit(1)
    R = dict(zip(tags, res))

    for v in vecs:
        o = R[("vec", v["name"])]
        j = body(o)
        check("vector %s: 200 and the proof equals the vector (backend uses the connection's own endpoints)" % v["name"],
              o["s"] == 200 and j.get("proof") == v["proof"] and j.get("purpose") == v["purpose"], (o["s"], j))
        check("vector %s: exactly {proof, purpose}, 43 characters, no-store" % v["name"],
              sorted(j) == ["proof", "purpose"] and len(j.get("proof", "")) == 43
              and [x.lower() for k, x in o["h"] if k.lower() == "cache-control"] == ["no-store"])
        v1 = oracle(v["secret"], v["nonce"], v["purpose"], (v["server"]["host"], v["server"]["port"]),
                    (v["client"]["host"], v["client"]["port"]), label=V1_LABEL)
        check("vector %s: the same message under the withdrawn v1 label is not the answer" % v["name"],
              j.get("proof") != v1)
    for r in server_rejects:
        o = R[("rej", r["name"])]
        check("reject %s: 400 and no proof" % r["name"], refused(o), (o["s"], o["b"][:80]))
    check("scope without server and client keys: 400, no proof", refused(R[("absent", "server+client keys missing")]))
    for h in OLD_PROXY + EXTRA_PROXY:
        o = R[("proxy", h)]
        check("proxy header %s: 400, no proof" % h, refused(o), (o["s"], o["b"][:80]))
    for k in ("with matching app header", "two proxy headers", "empty value", "ws purpose"):
        o = R[("proxy", k)]
        check("proxy header case '%s': 400, no proof" % k, refused(o), (o["s"], o["b"][:80]))
    for h in NEAR_MISS:
        o = R[("near", h)]
        check("near-miss header %s is not a proxy header: still 200 with the proof" % h,
              o["s"] == 200 and body(o).get("proof") == oracle(SECRET, nonce, "http", ("127.0.0.1", 8007), ("127.0.0.1", 50000)),
              o["s"])
    check("no proxy header: 200 with the oracle proof",
          body(R[("plain", "no proxy header")]).get("proof") == oracle(SECRET, nonce, "http", base_s, base_c))
    prf = {k: body(R[("sens", k)]).get("proof") for k in ("base", "server host", "server port", "client host",
                                                         "client port", "swapped", "http", "ws")}
    # "http" repeats the base query (p=http) with the same endpoints: identical inputs must give the identical proof
    # (determinism), so only "ws" varies the purpose.
    check("every endpoint field, the swap and the purpose each change the proof",
          all(prf[k] and prf[k] != prf["base"] for k in prf if k not in ("base", "http")), prf)
    check("same inputs twice give the same proof (determinism, purpose http)",
          bool(prf["base"]) and prf["http"] == prf["base"], prf)
    check("purpose ws proof equals the oracle for ws",
          prf["ws"] == oracle(SECRET, nonce, "ws", base_s, base_c))
    check("each changed-field proof equals the oracle for that endpoint pair",
          prf["server host"] == oracle(SECRET, nonce, "http", ("127.0.0.2", 8007), base_c)
          and prf["server port"] == oracle(SECRET, nonce, "http", ("127.0.0.1", 8008), base_c)
          and prf["client host"] == oracle(SECRET, nonce, "http", base_s, ("127.0.0.2", 50000))
          and prf["client port"] == oracle(SECRET, nonce, "http", base_s, ("127.0.0.1", 50001))
          and prf["swapped"] == oracle(SECRET, nonce, "http", base_c, base_s))
    for k, cl, sv in (("client zone", ("::1", 50000), base_s), ("client mapped", base_c, base_s),
                      ("server mapped", base_c, base_s), ("uppercase mapped", base_c, base_s)):
        o = R[("norm", k)]
        check("normalised endpoint (%s): the proof equals the oracle over the normal form" % k,
              o["s"] == 200 and body(o).get("proof") == oracle(SECRET, nonce, "http", sv if k != "client zone" else base_s, cl),
              (o["s"], o["b"][:60]))
    check("an unrelated query parameter does not select another label",
          body(R[("label", "v1 param ignored")]).get("proof") == prf["base"])
    check("the secret appears in no response", SECRET not in json.dumps(res))

    print("\n%d/%d passed" % (sum(PASS), len(PASS)))
    sys.exit(0 if all(PASS) else 1)


if __name__ == "__main__":
    if "--child" in sys.argv:
        child()
    else:
        main()
