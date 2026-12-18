"""More pins for GET /api/app/hello (U-91 mutation gaps; docs/mac/SPEC.md D-18, AC-021).

Companion to tools/test_app_hello.py (frozen, v2 since U-98, reused here for its child-interpreter harness). Covers: non-canonical
nonces (unused trailing bits set) and '+' '/' substitutions answer 400 without a proof and with Cache-Control:
no-store; every 400 shape carries exactly that header; appsecret.hello_proof raises RuntimeError when no secret is
set; /api/app/hello2 and /api/app/hello/x are not public; a hello 200 carries the same Content-Security-Policy as
the 400. The secret is random per run and is never printed.

   .venv/bin/python3 tools/test_app_hello_more.py
"""
import json
import os
import secrets
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
sys.path.insert(0, HERE)
import test_app_hello as T   # noqa: E402  (frozen harness: run_child, b64u, expect_proof, hdr, parse_body)

ALPHA = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
PASS = []


def check(name, ok, extra=""):
    PASS.append(bool(ok))
    print(("PASS " if ok else "FAIL ") + name + (("  [%s]" % (extra,)) if (extra and not ok) else ""))


def no_store(o):
    return [x.lower() for x in T.hdr(o, "cache-control")] == ["no-store"]


def main():
    secret = T.b64u(secrets.token_bytes(32))
    nb = bytes(range(7, 39))
    n = T.b64u(nb)
    assert len(n) == 43 and ALPHA.index(n[-1]) % 4 == 0, n   # canonical last character
    cases, names = [], []

    def add(name, q):
        names.append(name)
        cases.append([q, []])

    add("hello2", "2?n=%s&p=http" % n)               # index 0 (also used with accounts present)
    add("hello/x", "/x?n=%s&p=http" % n)
    add("valid", "?n=%s&p=http" % n)
    last = ALPHA.index(n[-1])
    for d in (1, 2, 3):
        add("noncanon+%d" % d, "?n=%s&p=http" % (n[:-1] + ALPHA[last + d]))
        add("noncanon+%d ws" % d, "?n=%s&p=ws" % (n[:-1] + ALPHA[last + d]))
    add("noncanon last B", "?n=%s&p=http" % (n[:-1] + "B"))
    add("noncanon all-ones last", "?n=%s&p=http" % ("A" * 42 + "_"))
    add("plus subst", "?n=%s&p=http" % (n[:10] + "%2B" + n[11:]))
    add("slash subst", "?n=%s&p=http" % (n[:10] + "%2F" + n[11:]))
    add("raw plus", "?n=%s&p=http" % (n[:10] + "+" + n[11:]))
    add("raw slash", "?n=%s&p=http" % (n[:10] + "/" + n[11:]))
    add("plus last", "?n=%s&p=http" % (n[:-1] + "%2B"))
    add("slash last", "?n=%s&p=http" % (n[:-1] + "%2F"))
    add("42 chars", "?n=%s&p=http" % n[:42])
    add("44 chars", "?n=%sA&p=http" % n)
    add("empty n", "?n=&p=http")
    add("missing n", "?p=http")
    add("missing p", "?n=%s" % n)
    add("bad p", "?n=%s&p=rtsp" % n)
    add("repeated n", "?n=%s&n=%s&p=http" % (n, n))
    add("repeated p", "?n=%s&p=http&p=http" % n)
    add("nothing", "")

    s, data, log = T.run_child(secret, cases)
    check("set child ran", s is not None)
    if s:
        na = s["na"]
        r = {nm: na["%d/127.0.0.1" % i] for i, nm in enumerate(names)}
        for nm in ("hello2", "hello/x"):
            o = r[nm]
            check("%s is not public: no proof, 401 or 404 as an unknown /api path" % nm,
                  o["s"] in (401, 404) and "proof" not in o["b"], o["s"])
        acc = s["acc"]
        check("hello2 with accounts present and no cookie: 401, no proof",
              acc["127.0.0.1/none"]["s"] == 401 and "proof" not in acc["127.0.0.1/none"]["b"])
        v = r["valid"]
        check("valid request: 200 with the D-18 proof",
              v["s"] == 200 and (T.parse_body(v) or {}).get("proof") == T.expect_proof(secret, nb, "http"))
        check("valid 200 carries Cache-Control: no-store exactly", no_store(v), T.hdr(v, "cache-control"))
        for nm in names[3:]:
            o = r[nm]
            check("%s: exactly 400, no proof, Cache-Control: no-store exactly" % nm,
                  o["s"] == 400 and "proof" not in o["b"] and no_store(o), (o["s"], T.hdr(o, "cache-control")))
        csp_ok = T.hdr(v, "content-security-policy")
        bad = r["42 chars"]
        check("hello 200 carries a Content-Security-Policy header, equal to the 400's",
              len(csp_ok) == 1 and csp_ok[0] != "" and csp_ok == T.hdr(bad, "content-security-policy"), csp_ok)
        check("the secret is in no response", secret not in json.dumps(na))

    # ---- hello_proof with the secret unset (child interpreter: appsecret reads its environment once at import)
    env = {k: v for k, v in os.environ.items() if k not in ("SENTINEL_APP_SECRET", "SENTINEL_APP_MODE")}
    code = ("import sys; sys.path.insert(0, 'app'); import appsecret\n"
            "assert not appsecret.enabled()\n"
            "res = []\n"
            "S, C = ('127.0.0.1', 8007), ('127.0.0.1', 50000)\n"
            "for args in ((bytes(32), 'http', S, C), (bytes(32), 'ws', S, C), (b'x', 'http', S, C),\n"
            "             (bytes(32), 'http', S[0], S[1], C[0], C[1]), (bytes(32), 'http'), (bytes(32), 'ws')):\n"
            "    try:\n"
            "        res.append(repr(appsecret.hello_proof(*args)))\n"
            "    except RuntimeError as e:\n"
            "        res.append('RuntimeError')\n"
            "    except BaseException as e:\n"
            "        res.append(type(e).__name__)\n"
            "print('RES ' + ','.join(res))\n")
    p = subprocess.run([sys.executable, "-c", code], cwd=ROOT, env=env, capture_output=True, text=True, timeout=60)
    line = [l for l in p.stdout.splitlines() if l.startswith("RES ")]
    # v2 (U-98) adds the endpoints to hello_proof; the spec does not fix the parameter shape, so every plausible shape is
    # tried. With no secret, no shape may return a proof; the shape the implementation really has must raise RuntimeError.
    res = line[0][4:].split(",") if line else []
    check("appsecret.hello_proof with no secret never returns a proof (RuntimeError for the real call shape)",
          len(res) == 6 and "RuntimeError" in res and all(x in ("RuntimeError", "TypeError") for x in res),
          (p.stdout + p.stderr)[-300:])
    check("appsecret.hello_proof with no secret: the 4-tuple endpoint shape or the 6-argument shape raises RuntimeError",
          len(res) == 6 and (res[0] == res[1] == res[2] == "RuntimeError" or res[3] == "RuntimeError"), res)

    print("\n%d/%d passed" % (sum(PASS), len(PASS)))
    sys.exit(0 if all(PASS) else 1)


if __name__ == "__main__":
    main()
