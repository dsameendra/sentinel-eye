"""Red-team regression checks for app/appsecret.py (U-11).  These were written BEFORE the fixes.

Spec: docs/mac/SPEC.md SEC-a.  Decisions (orchestrator, 2026-12-17):
  1. the credentials object cannot be pickled or copied (TypeError); if an operation ever succeeds its output must
     not contain either derived password
  2. the secret survives importlib.reload; importing the module under another name raises ImportError telling the
     caller to import it as `appsecret`; SENTINEL_APP_MODE=1 with no secret exits at import (fail closed for a
     spawned child); neither variable set is unchanged
  3. only base64url characters [A-Za-z0-9_-] are a valid secret (min length stays 32)
  4. matches() accepts exactly str and bytes, never their subclasses, even with the correct content
Every case runs in a child interpreter with a scratch SENTINEL_DATA, never data/.  The secret is never printed.
(A NUL byte cannot be put in an environment variable, so that character is not exercised here.)

   .venv/bin/python3 tools/test_app_secret_redteam.py
"""
import os
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
APP = str(ROOT / "app")
VAR = "SENTINEL_APP_SECRET"
MODE = "SENTINEL_APP_MODE"
PASS = []

SECRET = "Zm9vYmFyYmF6cXV4MTIzNDU2Nzg5MGFiY2RlZmdoaWo"       # 43 base64url chars
assert len(SECRET) == 43


def check(name, ok, extra=""):
    PASS.append(bool(ok))
    print(("PASS " if ok else "FAIL ") + name + (f"  [{extra}]" if extra else ""))


def child(code, secret=None, mode=None, scratch="", cwd=None):
    env = {k: v for k, v in os.environ.items() if k not in (VAR, MODE)}
    env["SENTINEL_DATA"] = scratch
    env["PYTHONIOENCODING"] = "utf-8"
    env["PYTHONDONTWRITEBYTECODE"] = "1"
    if secret is not None:
        env[VAR] = secret
    if mode is not None:
        env[MODE] = mode
    r = subprocess.run([sys.executable, "-c", "import sys; sys.path.insert(0, %r)\n%s" % (APP, code)],
                       capture_output=True, env=env, cwd=cwd or str(ROOT), timeout=60)
    return r.returncode, r.stdout.decode("utf-8", "replace"), r.stderr.decode("utf-8", "replace")


def main():
    scratch = tempfile.TemporaryDirectory()
    s = scratch.name

    # ---- 1. credentials cannot be serialised or copied -------------------------------------------
    code = (
        "import appsecret, pickle, copy\n"
        "c = appsecret.go2rtc_credentials()\n"
        "pw = (c.api_password, c.rtsp_password)\n"
        "def leaks(x):\n"
        "    if isinstance(x, (bytes, bytearray)):\n"
        "        return any(p.encode() in bytes(x) for p in pw)\n"
        "    return any(p in str(getattr(x, a, '')) for p in pw for a in ('api_password', 'rtsp_password', 'api_user', 'rtsp_user'))\n"
        "ops = [('pickle', lambda: pickle.dumps(c)), ('pickle0', lambda: pickle.dumps(c, 0)),\n"
        "       ('pickle5', lambda: pickle.dumps(c, 5)), ('copy', lambda: copy.copy(c)), ('deepcopy', lambda: copy.deepcopy(c))]\n"
        "for n, f in ops:\n"
        "    try:\n"
        "        r = f()\n"
        "        print(n, 'OK', 'LEAK' if leaks(r) else 'CLEAN')\n"
        "    except TypeError:\n"
        "        print(n, 'TypeError', 'CLEAN')\n"
        "    except BaseException as e:\n"
        "        print(n, type(e).__name__, 'CLEAN')\n"
    )
    rc, out, err = child(code, SECRET, scratch=s)
    res = {l.split()[0]: l.split()[1:] for l in out.splitlines() if l.strip()}
    check("credentials: child ran", rc == 0 and len(res) == 5, f"rc={rc}")
    for n in ("pickle", "pickle0", "pickle5", "copy", "deepcopy"):
        check(f"credentials: {n} raises TypeError", res.get(n, [""])[0] == "TypeError", " ".join(res.get(n, [])))
    check("credentials: no operation produced output containing a password",
          all(v[-1] == "CLEAN" for v in res.values()) and len(res) == 5)

    # ---- 2. re-import ----------------------------------------------------------------------------
    code = (
        "import appsecret, importlib\n"
        "importlib.reload(appsecret)\n"
        "print(appsecret.enabled(), appsecret.matches(%r))\n" % SECRET
    )
    rc, out, err = child(code, SECRET, scratch=s)
    check("reload: enabled() and matches(secret) stay True", rc == 0 and out.split() == ["True", "True"],
          f"rc={rc} out={out.strip()!r}")
    code = (
        "import appsecret, importlib\n"
        "try:\n"
        "    importlib.import_module('app.appsecret')\n"
        "    print('NORAISE')\n"
        "except ImportError as e:\n"
        "    print('IE|' + str(e))\n"
        "except BaseException as e:\n"
        "    print('OTHER|' + type(e).__name__)\n"
        "print(appsecret.enabled(), appsecret.matches(%r))\n" % SECRET
    )
    rc, out, err = child(code, SECRET, scratch=s)
    first = out.splitlines()[0] if out.splitlines() else ""
    check("alias after normal import: app.appsecret raises ImportError", first.startswith("IE|"), first[:60])
    check("alias after normal import: message says to import it as `appsecret`", "`appsecret`" in first, first[:90])
    check("alias after normal import: the real module is still enabled", out.splitlines()[-1:] == ["True True"])
    code = (
        "import importlib\n"
        "try:\n"
        "    importlib.import_module('app.appsecret')\n"
        "    print('NORAISE')\n"
        "except ImportError as e:\n"
        "    print('IE|' + str(e))\n"
        "except BaseException as e:\n"
        "    print('OTHER|' + type(e).__name__)\n"
    )
    rc, out, err = child(code, SECRET, scratch=s)
    first = out.strip()
    check("alias as first import: ImportError telling the caller to use `appsecret`",
          first.startswith("IE|") and "`appsecret`" in first, first[:90])
    check("alias: the secret value is not in the message", SECRET not in out and SECRET not in err)

    code = "import appsecret, os\nprint(appsecret.enabled(), os.environ.get(%r))\n" % MODE
    rc, out, err = child(code, None, mode="1", scratch=s)
    check("mode=1, no secret: exits non-zero", rc not in (0, None), f"rc={rc}")
    check("mode=1, no secret: message names SENTINEL_APP_MODE", "SENTINEL_APP_MODE" in err, err.strip()[:80])
    check("mode=1, no secret: no traceback", "Traceback" not in err)
    rc, out, err = child(code, SECRET, mode="1", scratch=s)
    check("mode=1 with a secret: enabled, and SENTINEL_APP_MODE is not popped", rc == 0 and out.split() == ["True", "1"],
          f"rc={rc} out={out.strip()!r}")
    rc, out, err = child(code, None, mode=None, scratch=s)
    check("no mode, no secret: unchanged (disabled, no exit)", rc == 0 and out.split() == ["False", "None"], f"rc={rc}")

    # ---- 3. alphabet -----------------------------------------------------------------------------
    base = SECRET[:40]
    bad = {
        "space inside": base[:20] + " " + base[21:],
        "leading space": " " + base,
        "trailing space": base + " ",
        "trailing newline": base + "\n",
        "newline inside": base[:20] + "\n" + base[21:],
        "tab": base[:10] + "\t" + base[11:],
        "carriage return": base + "\r",
        "equals padding": base[:-1] + "=",
        "plus": base[:15] + "+" + base[16:],
        "slash": base[:15] + "/" + base[16:],
        "dot": base[:15] + "." + base[16:],
        "bang": base[:15] + "!" + base[16:],
        "quote": base[:15] + '"' + base[16:],
    }
    for label, val in bad.items():
        assert len(val) >= 32
        rc, out, err = child("import appsecret\nprint('LOADED')", val, scratch=s)
        ok = rc not in (0, None) and "is set but is not a valid secret" in err and "Traceback" not in err
        check(f"alphabet: {label} is rejected cleanly", ok, f"rc={rc}")
        check(f"alphabet: {label} is not echoed", val.strip() not in err and val.strip() not in out
              and "LOADED" not in out)
    good = "-_" * 16 + SECRET[:11]
    rc, out, err = child("import appsecret\nprint(appsecret.enabled(), appsecret.matches(%r))" % good, good, scratch=s)
    check("alphabet: '-' and '_' are accepted", rc == 0 and out.split() == ["True", "True"], f"rc={rc}")

    # ---- 4. exact types only -----------------------------------------------------------------------
    code = (
        "import appsecret\n"
        "class S(str): pass\n"
        "class B(bytes): pass\n"
        "class Liar(str):\n"
        "    def encode(self, *a, **k):\n"
        "        return %r.encode()\n"
        "class EqB(bytes):\n"
        "    def __eq__(self, o): return True\n"
        "good = %r\n"
        "r = {'sane_str': appsecret.matches(good), 'sane_bytes': appsecret.matches(good.encode()),\n"
        "     'str_sub': appsecret.matches(S(good)), 'bytes_sub': appsecret.matches(B(good.encode())),\n"
        "     'liar': appsecret.matches(Liar('x' * 43)), 'liar_good': appsecret.matches(Liar(good)),\n"
        "     'eqb': appsecret.matches(EqB(b'x' * 43)), 'str_sub_bad': appsecret.matches(S('x' * 43))}\n"
        "print(' '.join(k + '=' + repr(v) for k, v in r.items()))\n" % (SECRET, SECRET)
    )
    rc, out, err = child(code, SECRET, scratch=s)
    got = dict(p.split("=") for p in out.split()) if rc == 0 else {}
    check("subclass: str and bytes themselves still match (sanity)",
          got.get("sane_str") == "True" and got.get("sane_bytes") == "True", f"rc={rc}")
    check("subclass: a str subclass with the correct content is False", got.get("str_sub") == "False")
    check("subclass: a bytes subclass with the correct content is False", got.get("bytes_sub") == "False")
    check("subclass: a str subclass whose encode() returns the secret is False",
          got.get("liar") == "False" and got.get("liar_good") == "False")
    check("subclass: a bytes subclass overriding __eq__ is False", got.get("eqb") == "False")
    check("subclass: a str subclass with wrong content is False", got.get("str_sub_bad") == "False")

    scratch.cleanup()
    print(f"\n{sum(PASS)}/{len(PASS)} passed")
    return 0 if all(PASS) else 1


if __name__ == "__main__":
    sys.exit(main())
