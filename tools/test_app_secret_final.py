"""Final mutation pins for app/appsecret.py (U-11): the refusal message and the no-__dict__ guarantee.

Child interpreter, scratch SENTINEL_DATA, the secret is never printed.

   .venv/bin/python3 tools/test_app_secret_final.py
"""
import os
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
APP = str(ROOT / "app")
SECRET = "Zm9vYmFyYmF6cXV4MTIzNDU2Nzg5MGFiY2RlZmdoaWo"
PASS = []


def check(name, ok, extra=""):
    PASS.append(bool(ok))
    print(("PASS " if ok else "FAIL ") + name + (f"  [{extra}]" if extra else ""))


CODE = r'''
import sys; sys.path.insert(0, %r)
import appsecret, pickle, copy
c = appsecret.go2rtc_credentials()
pws = (c.api_password, c.rtsp_password)
ops = [("pickle2", lambda: pickle.dumps(c, 2)), ("pickle5", lambda: pickle.dumps(c, 5)),
       ("copy", lambda: copy.copy(c)), ("deepcopy", lambda: copy.deepcopy(c))]
for n, f in ops:
    try:
        f()
        print(n + "|NORAISE")
    except TypeError as e:
        m = str(e)
        print(n + "|TE|" + ("1" if "cannot be pickled or copied" in m else "0") + "|"
              + ("1" if m.startswith("Go2rtcCredentials") and m.endswith("copied") else "0") + "|" + ("1" if any(p in m for p in pws) else "0"))
    except BaseException as e:
        print(n + "|" + type(e).__name__)
print("dict|" + repr(hasattr(c, "__dict__")))
try:
    vars(c)
    print("vars|NORAISE")
except TypeError:
    print("vars|TE")
except BaseException as e:
    print("vars|" + type(e).__name__)
''' % APP


def main():
    with tempfile.TemporaryDirectory() as s:
        env = {k: v for k, v in os.environ.items() if k != "SENTINEL_APP_SECRET"}
        env.update(SENTINEL_DATA=s, SENTINEL_APP_SECRET=SECRET, PYTHONDONTWRITEBYTECODE="1")
        r = subprocess.run([sys.executable, "-c", CODE], capture_output=True, env=env, cwd=str(ROOT), timeout=60)
    rows = {l.split("|")[0]: l.split("|")[1:] for l in r.stdout.decode().splitlines()}
    check("child ran", r.returncode == 0 and len(rows) == 6, f"rc={r.returncode}")
    for n in ("pickle2", "pickle5", "copy", "deepcopy"):
        v = rows.get(n, [])
        check(f"{n}: raises TypeError", v[:1] == ["TE"], "|".join(v))
        check(f"{n}: message contains 'cannot be pickled or copied', starts with the class name and ends with 'copied'", v[1:3] == ["1", "1"])
        check(f"{n}: message contains neither derived password", v[3:4] == ["0"])
    check("no __dict__ on the credentials object", rows.get("dict") == ["False"])
    check("vars(obj) raises TypeError", rows.get("vars") == ["TE"])
    print(f"\n{sum(PASS)}/{len(PASS)} passed")
    return 0 if all(PASS) else 1


if __name__ == "__main__":
    sys.exit(main())
