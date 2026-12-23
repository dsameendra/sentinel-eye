"""Checks that the recorder password is never written into a go2rtc.yaml that cannot be made owner-only (U-89).

An existing file that is group- or world-readable and whose permissions cannot be changed (owned by another user, but
writable by us) must make `Go2rtc._spawn` raise before anything is written or launched, with the app secret unset and
set. A file that is already owner-only still works when permission changes are refused.

   .venv/bin/python3 tools/test_go2rtc_config_refused.py

Each case runs in a child interpreter (this file with --child). Scratch dirs only; nothing touches data/, a recorder or
the real go2rtc.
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
SECRET = "u89-refused-secret-" + "A1b2C3d4" * 4   # matches [A-Za-z0-9_-]{32,}; a test value, not a real one
DVR_PASSWORD = "u89-refused-dvr-pass-not-real"


def child():
    sys.path.insert(0, str(APP))

    def refuse(*a, **k):
        raise PermissionError(1, "permission change forbidden by the test")

    os.chmod = os.fchmod = refuse   # Path.chmod goes through os.chmod
    import go2rtc
    from settings import Channel, Connection, Settings
    st = Settings(connection=Connection(host="10.0.0.5", username="admin", password=DVR_PASSWORD,
                                        encrypted=False, key=""), channels=[Channel(id="c1", channel=1)])
    g = go2rtc.Go2rtc(lambda: st)
    launched = []
    g._popen = lambda *a, **k: launched.append(1) or type("P", (), {"pid": 0, "poll": lambda s: 0})()
    g.up = lambda: True
    g._verify_rtsp_listener = lambda *a, **k: True
    raised, message = None, ""
    try:
        g._spawn()
    except BaseException as e:   # noqa: BLE001 - recorded, judged by the parent
        raised, message = type(e).__name__, str(e)
    finally:
        g._cleanup_socket_dir()
    print("RESULT:" + json.dumps({"raised": raised, "message": message, "launched": len(launched)}))


def run(data, secret):
    env = {k: v for k, v in os.environ.items() if not k.startswith("SENTINEL_")}
    env.update(SENTINEL_DATA=str(data), PYTHONDONTWRITEBYTECODE="1")
    if secret:
        env["SENTINEL_APP_SECRET"] = SECRET
    r = subprocess.run([sys.executable, str(HERE), "--child"], capture_output=True, text=True, env=env, timeout=60)
    line = [l for l in r.stdout.splitlines() if l.startswith("RESULT:")]
    res = json.loads(line[0][7:]) if line else {"raised": "child did not finish: " + r.stderr[-300:], "launched": None}
    res["stderr"] = r.stderr
    return res


def main():
    for label, secret in (("secret unset", False), ("secret set", True)):
        for premode in (0o666, 0o644, 0o640, 0o600):
            with tempfile.TemporaryDirectory(prefix="refused-") as d:
                config = Path(d) / "go2rtc.yaml"
                config.write_bytes(b"# stale\n")
                config.chmod(premode)
                r = run(d, secret)
                wrote = DVR_PASSWORD.encode() in config.read_bytes()
                if premode & 0o077:
                    check(f"{label}, {premode:03o} go2rtc.yaml that cannot be chmodded: refused, nothing launched",
                          r["raised"] == "PermissionError" and r["launched"] == 0, r)
                    check(f"{label}, {premode:03o} go2rtc.yaml that cannot be chmodded: no password written", not wrote)
                    check(f"{label}, {premode:03o} go2rtc.yaml that cannot be chmodded: error and stderr name the file",
                          "go2rtc.yaml" in r.get("message", "") and "go2rtc: go2rtc.yaml" in r["stderr"]
                          and DVR_PASSWORD not in r["stderr"], r)
                else:
                    check(f"{label}, 0600 go2rtc.yaml with permission changes refused: still written and launched",
                          r["raised"] is None and r["launched"] == 1 and wrote, r)

    print(f"{sum(PASS)}/{len(PASS)} passed")
    sys.exit(0 if all(PASS) else 1)


if __name__ == "__main__":
    if "--child" in sys.argv:
        child()
    else:
        main()
