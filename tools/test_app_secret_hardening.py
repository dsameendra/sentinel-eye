"""Hardening checks for app/appsecret.py (U-11 mutation gaps).

Spec: docs/mac/SPEC.md SEC-a (backend start-up, comparison) and H-7a.  Complements tools/test_app_secret.py.
Every import-time behaviour runs in a child interpreter with a scratch SENTINEL_DATA, never data/.
The secret value is never printed.

  1. a non-ASCII secret of 32+ characters is a config error: clean non-zero exit, message, no traceback, no value
  2. matches() is False for every type other than str and bytes (bytearray, memoryview), even with the right content
  3. go2rtc_credentials() with no secret raises RuntimeError("no app secret is set") exactly

   .venv/bin/python3 tools/test_app_secret_hardening.py
"""
import os
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
APP = str(ROOT / "app")
VAR = "SENTINEL_APP_SECRET"
PASS = []


def check(name, ok, extra=""):
    PASS.append(bool(ok))
    print(("PASS " if ok else "FAIL ") + name + (f"  [{extra}]" if extra else ""))


def child(code, secret, scratch):
    env = {k: v for k, v in os.environ.items() if k != VAR}
    env["SENTINEL_DATA"] = scratch
    env["PYTHONIOENCODING"] = "utf-8"
    if secret is not None:
        env[VAR] = secret
    return subprocess.run([sys.executable, "-c", "import sys; sys.path.insert(0, %r)\n%s" % (APP, code)],
                          capture_output=True, env=env, cwd=str(ROOT), timeout=60)


def main():
    scratch = tempfile.TemporaryDirectory()
    s = scratch.name

    # 1. non-ASCII secret, 32+ characters
    bad = "é" * 20 + "Zm9vYmFy" * 4          # 52 characters, 20 non-ASCII
    assert len(bad) >= 32
    r = child("import appsecret\nprint('LOADED', appsecret.enabled())", bad, s)
    out, err = r.stdout.decode("utf-8", "replace"), r.stderr.decode("utf-8", "replace")
    check("non-ASCII 32+ secret: process exits non-zero", r.returncode != 0, f"rc={r.returncode}")
    check("non-ASCII 32+ secret: stderr says 'is set but is not a valid secret'",
          "is set but is not a valid secret" in err)
    check("non-ASCII 32+ secret: no TypeError in stderr", "TypeError" not in err)
    check("non-ASCII 32+ secret: no Traceback in stderr", "Traceback" not in err)
    check("non-ASCII 32+ secret: the value is not in stderr or stdout", bad not in err and bad not in out)
    check("non-ASCII 32+ secret: the module did not finish loading", "LOADED" not in out)

    # 2. byte-like types other than bytes are never a match
    secret = "Zm9vYmFyYmF6cXV4MTIzNDU2Nzg5MGFiY2RlZmdoaWo"
    assert len(secret) >= 32 and secret.isascii()
    wrong = ("Q" + secret[1:]).encode()
    code = (
        "import appsecret, os, sys\n"
        "good = %r.encode(); bad = %r\n"
        "res = {\n"
        " 'str': appsecret.matches(%r), 'bytes': appsecret.matches(good),\n"
        " 'ba_good': appsecret.matches(bytearray(good)), 'mv_good': appsecret.matches(memoryview(good)),\n"
        " 'ba_bad': appsecret.matches(bytearray(bad)), 'mv_bad': appsecret.matches(memoryview(bad)),\n"
        "}\n"
        "print(','.join(k + '=' + repr(v) for k, v in res.items()))\n"
    ) % (secret, wrong, secret)
    r = child(code, secret, s)
    line = r.stdout.decode().strip()
    got = dict(p.split("=") for p in line.split(",")) if r.returncode == 0 and line else {}
    check("byte-like: child ran", r.returncode == 0, f"rc={r.returncode}")
    check("byte-like: str and bytes with the right content match (sanity)",
          got.get("str") == "True" and got.get("bytes") == "True")
    check("byte-like: bytearray with the right content is False", got.get("ba_good") == "False")
    check("byte-like: memoryview with the right content is False", got.get("mv_good") == "False")
    check("byte-like: bytearray with wrong content is False", got.get("ba_bad") == "False")
    check("byte-like: memoryview with wrong content is False", got.get("mv_bad") == "False")

    # 3. unset: go2rtc_credentials raises RuntimeError with the exact message
    code = (
        "import appsecret\n"
        "try:\n"
        "    appsecret.go2rtc_credentials()\n"
        "    print('NORAISE')\n"
        "except RuntimeError as e:\n"
        "    print('RT|' + str(e) + '|' + type(e).__name__)\n"
        "except BaseException as e:\n"
        "    print('OTHER|' + type(e).__name__)\n"
    )
    r = child(code, None, s)
    out = r.stdout.decode().strip()
    check("unset: go2rtc_credentials raises RuntimeError", out.startswith("RT|") and out.endswith("|RuntimeError"), out[:40])
    check('unset: str(exc) == "no app secret is set"', out == "RT|no app secret is set|RuntimeError")

    scratch.cleanup()
    print(f"\n{sum(PASS)}/{len(PASS)} passed")
    return 0 if all(PASS) else 1


if __name__ == "__main__":
    sys.exit(main())
