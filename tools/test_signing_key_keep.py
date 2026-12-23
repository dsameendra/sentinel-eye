"""Checks that creating export_signing_key.pem never replaces or removes a key that is already there (U-89).

Losing that key breaks the link between this install and every package it has already signed. With the app secret
unset and set:
  1. a key that appears between the "no key yet" lookup and the exclusive create (a restore copying data/ back does
     not take our lock) is left alone, and the next call returns it;
  2. an existing key that cannot be read (mode 000) raises and is not regenerated;
  3. an existing empty key file raises and is not regenerated;
  4. a failure while opening an existing key for reading raises and leaves it in place;
  5. a dangling symlink raises, and nothing is created at its target.

   .venv/bin/python3 tools/test_signing_key_keep.py

Each case runs in a child interpreter (this file with --child). Scratch dirs only; nothing touches data/.
"""
import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

PASS = []


def check(name, ok, extra=""):
    PASS.append(bool(ok))
    print(("PASS " if ok else "FAIL ") + name + (f"  [{extra}]" if extra and not ok else ""))


HERE = Path(__file__).resolve()
APP = HERE.parent.parent / "app"
SECRET = "u89-keep-secret-" + "A1b2C3d4" * 4   # matches [A-Za-z0-9_-]{32,}; a test value, not a real one


def child(kind):
    sys.path.insert(0, str(APP))
    import export

    real_open, key_path = os.open, str(export.KEY_FILE)
    theirs = os.environ.get("U89_OTHER_KEY", "").encode()

    def fake_open(path, flags, *a, **k):
        if os.fsdecode(path) == key_path:
            if kind == "race" and flags & os.O_CREAT and not os.path.lexists(key_path):
                fd = real_open(key_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
                os.write(fd, theirs)
                os.close(fd)
            if kind == "read_error" and not flags & os.O_CREAT:
                raise OSError(24, "simulated: too many open files")
        return real_open(path, flags, *a, **k)

    os.open = fake_open
    try:
        export._signing_key()
        print("RESULT:" + json.dumps({"raised": None}))
    except BaseException as e:   # noqa: BLE001 - recorded, judged by the parent
        print("RESULT:" + json.dumps({"raised": type(e).__name__, "message": str(e)}))


def run(data, secret, kind="normal", other=b""):
    env = {k: v for k, v in os.environ.items() if not k.startswith("SENTINEL_")}
    env.update(SENTINEL_DATA=str(data), PYTHONDONTWRITEBYTECODE="1", U89_OTHER_KEY=other.decode())
    if secret:
        env["SENTINEL_APP_SECRET"] = SECRET
    r = subprocess.run([sys.executable, str(HERE), "--child", kind], capture_output=True, text=True, env=env, timeout=60)
    line = [l for l in r.stdout.splitlines() if l.startswith("RESULT:")]
    return json.loads(line[0][7:]) if line else {"raised": "child did not finish: " + r.stderr[-300:], "broken": True}


def snapshot(path):
    st = os.lstat(path)
    return st.st_ino, st.st_mode & 0o7777, st.st_mtime_ns


def main():
    from Crypto.PublicKey import ECC
    pem = ECC.generate(curve="Ed25519").export_key(format="PEM").encode()

    for label, secret in (("secret unset", False), ("secret set", True)):
        with tempfile.TemporaryDirectory(prefix="keep-") as d:
            key = Path(d) / "export_signing_key.pem"
            r = run(d, secret, kind="race", other=pem)
            check(f"{label}: a key that appears before the create is not overwritten or removed",
                  r["raised"] == "FileExistsError" and key.exists() and key.read_bytes() == pem, r["raised"])
            r = run(d, secret)
            check(f"{label}: the next call loads that key", r["raised"] is None and key.read_bytes() == pem, r["raised"])

        if os.geteuid() != 0:   # root can read a 000 file
            with tempfile.TemporaryDirectory(prefix="keep-") as d:
                key = Path(d) / "export_signing_key.pem"
                key.write_bytes(pem)
                key.chmod(0o000)
                before = snapshot(key)
                r = run(d, secret)
                after = snapshot(key)
                key.chmod(0o600)
                check(f"{label}: an unreadable key raises and stays as it was",
                      r["raised"] == "PermissionError" and after == before and key.read_bytes() == pem, r["raised"])

        with tempfile.TemporaryDirectory(prefix="keep-") as d:
            key = Path(d) / "export_signing_key.pem"
            key.write_bytes(b"")
            key.chmod(0o600)
            before = snapshot(key)
            r = run(d, secret)
            check(f"{label}: an empty key file raises and is not regenerated",
                  r["raised"] == "ValueError" and snapshot(key) == before and key.read_bytes() == b"", r["raised"])

        with tempfile.TemporaryDirectory(prefix="keep-") as d:
            key = Path(d) / "export_signing_key.pem"
            key.write_bytes(pem)
            key.chmod(0o600)
            before = snapshot(key)
            r = run(d, secret, kind="read_error")
            check(f"{label}: an error opening the key raises and leaves it in place",
                  r["raised"] == "OSError" and snapshot(key) == before and key.read_bytes() == pem, r["raised"])

        with tempfile.TemporaryDirectory(prefix="keep-") as d, tempfile.TemporaryDirectory(prefix="keep-out-") as out:
            key = Path(d) / "export_signing_key.pem"
            target = Path(out) / "not-there.pem"
            key.symlink_to(target)
            r = run(d, secret)
            check(f"{label}: a dangling symlink raises and nothing is created at its target",
                  not r.get("broken") and r["raised"] is not None and key.is_symlink() and not target.exists(), r["raised"])
            check(f"{label}: the error says the key is a symlink",
                  "export_signing_key.pem is a symlink" in r.get("message", ""), r.get("message"))

    print(f"{sum(PASS)}/{len(PASS)} passed")
    sys.exit(0 if all(PASS) else 1)


if __name__ == "__main__":
    if "--child" in sys.argv:
        child(sys.argv[-1])
    else:
        main()
