"""Checks for H-9, secret-gated owner-only creation of go2rtc.yaml and export_signing_key.pem (docs/mac/SPEC.md H-9,
AC-017; plan U-09).

With SENTINEL_APP_SECRET set, `Go2rtc._spawn` creates go2rtc.yaml and `export._signing_key()` creates
export_signing_key.pem with `os.open(path, O_WRONLY|O_CREAT|O_TRUNC, 0o600)`, so neither is ever wider than 0600, even
with `umask 0` (or 022) and with `Path.chmod` patched to raise. The `chmod` stays as a repair: a pre-existing file with
a looser mode is tightened to 0600 (go2rtc.yaml is also truncated and rewritten in full; an existing key's bytes and
fingerprint are unchanged). With the secret unset it is today's behaviour: `write_text` then `chmod 0600` for the
config, `write_text` then a best-effort `chmod 0600` for a new key, no chmod for an existing key.

   .venv/bin/python3 tools/test_perms.py

Each case runs in a child interpreter (this file with --child) so the secret is read at a fresh import, under a chosen
umask. A fake go2rtc script records the config's mode at the moment it is launched. Scratch dirs only; nothing touches
data/, a recorder or the real go2rtc.
"""
import json
import os
import shlex
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

PASS = []


def check(name, ok, extra=""):
    PASS.append(bool(ok))
    extra = " ".join(str(extra).split())[:300]
    print(("PASS " if ok else "FAIL ") + name + (f"  [{extra}]" if extra and not ok else ""))


HERE = Path(__file__).resolve()
ROOT = HERE.parent.parent
APP = ROOT / "app"
SECRET = "u09-test-secret-" + "A1b2C3d4" * 4   # matches [A-Za-z0-9_-]{32,}; a test value, not a real one
DVR_PASSWORD = "u09-dvr-pass-not-real"
JUNK = "# stale and wide\n" + "x" * 4000 + "\n"


def mode(p):
    return os.stat(p).st_mode & 0o7777


def child():
    spec = json.loads(os.environ["U09_SPEC"])
    sys.path.insert(0, str(APP))
    from pathlib import Path as P
    res = {}
    chmods = []
    real_chmod = P.chmod

    def spy(self, m, *a, **k):
        chmods.append((P(self).name, m))
        if spec["chmod"] == "raise":
            raise PermissionError(1, "chmod forbidden by the test")
        return real_chmod(self, m, *a, **k)
    P.chmod = spy
    real_os_chmod, real_os_open = os.chmod, os.open
    opens = []

    def os_chmod(path, m, *a, **k):
        chmods.append((Path(str(path)).name, m))
        if spec["chmod"] == "raise":
            raise PermissionError(1, "chmod forbidden by the test")
        return real_os_chmod(path, m, *a, **k)

    def os_open(path, flags, m=0o777, *a, **k):
        if flags & os.O_CREAT:
            opens.append((Path(str(path)).name, m))
        return real_os_open(path, flags, m, *a, **k)
    # P.chmod is already wrapped; Path.chmod calls os.chmod internally, so only wrap os.chmod for direct callers
    os.chmod, os.open = os_chmod, os_open
    if spec["what"] == "go2rtc":
        import go2rtc
        from settings import Channel, Connection, Settings
        st = Settings(connection=Connection(host="10.0.0.5", username="admin", password=spec["dvr_password"],
                                            encrypted=False, key=""), channels=[Channel(id="c1", channel=1)])
        g = go2rtc.Go2rtc(lambda: st)
        try:
            g._spawn()
            res["raised"] = None
        except BaseException as e:   # noqa: BLE001 - recorded, judged by the parent
            res["raised"] = type(e).__name__
        try:
            import time
            marker = Path(spec["marker"])
            end = time.time() + 5
            while time.time() < end and not (marker.exists() and marker.read_text().strip()):
                time.sleep(0.1)
        finally:
            g.stop()
        res["render"] = go2rtc.render_config(st)
    else:
        import export
        try:
            key = export._signing_key()
            res["raised"] = None
            res["public"] = key.public_key().export_key(format="raw").hex()
            res["fingerprint"] = export.key_fingerprint(export.public_key_hex())
        except BaseException as e:   # noqa: BLE001
            res["raised"] = type(e).__name__
    res["chmods"] = chmods
    res["opens"] = opens
    print("RESULT:" + json.dumps(res))


def run_case(what, secret, umask, chmod, preexist=None, premode=0o666):
    """Run one scenario in a fresh interpreter; returns (result dict, data dir listing/modes, file bytes, tail)."""
    scratch = Path(tempfile.mkdtemp(prefix="perms-", dir="/private/tmp" if Path("/private/tmp").is_dir() else None))
    data = scratch / "data"
    data.mkdir(mode=0o700)
    fake = scratch / "go2rtc-fake"
    marker = scratch / "launch.log"
    # records the config's mode (octal, as %Lp/%a print it) when go2rtc "reads" it, then stays alive. Uses the test's own
    # interpreter, not stat: BSD `stat -f` is the mode format but on GNU `stat -f` means filesystem status and succeeds.
    rec = "import os,sys;print(format(os.stat(sys.argv[1]).st_mode & 0o777, 'o'))"
    fake.write_text("#!/bin/sh\n" + shlex.quote(sys.executable) + " -c " + shlex.quote(rec) + ' "$2" >> "' + str(marker)
                    + '"\nexec sleep 300\n')
    fake.chmod(0o755)
    target = data / ("go2rtc.yaml" if what == "go2rtc" else "export_signing_key.pem")
    if preexist is not None:
        target.write_bytes(preexist)
        os.chmod(target, premode)
    env = {k: v for k, v in os.environ.items() if not k.startswith("SENTINEL_")}
    env.update(SENTINEL_DATA=str(data), SENTINEL_GO2RTC=str(fake), PYTHONDONTWRITEBYTECODE="1",
               U09_SPEC=json.dumps({"what": what, "chmod": chmod, "marker": str(marker), "dvr_password": DVR_PASSWORD}))
    if secret:
        env["SENTINEL_APP_SECRET"] = SECRET
    try:
        r = subprocess.run([sys.executable, str(HERE), "--child"], capture_output=True, text=True, env=env, timeout=60,
                           cwd=str(ROOT), preexec_fn=lambda: os.umask(umask))
        line = [l for l in r.stdout.splitlines() if l.startswith("RESULT:")]
        res = json.loads(line[0][7:]) if line else {}
        res["tail"] = (r.stdout + r.stderr)[-400:]
        res["ran"] = bool(line)
        res["mode"] = mode(target) if target.exists() else None
        res["bytes"] = target.read_bytes() if target.exists() else None
        res["listing"] = sorted(p.name for p in data.iterdir())
        res["launch_modes"] = marker.read_text().split() if marker.exists() else []
        res["data_mode"] = mode(data)
        return res
    finally:
        shutil.rmtree(scratch, ignore_errors=True)


def make_key_pem():
    sys.path.insert(0, str(APP))
    from Crypto.PublicKey import ECC
    k = ECC.generate(curve="Ed25519")
    return k.export_key(format="PEM").encode(), k.public_key().export_key(format="raw").hex()


def creation_cases(what, secret):
    """secret set: never wider than 0600 from creation under umask 0 and 022, chmod raising. Returns {umask: res}."""
    return {u: run_case(what, secret, u, "raise") for u in (0o000, 0o022)}


def main():
    sys.path.insert(0, str(APP))

    # ---------------------------------------------------------------- secret set: go2rtc.yaml
    for u, r in creation_cases("go2rtc", True).items():
        t = f"[secret set, umask {u:03o}, chmod raises] "
        check(t + "_spawn ran and did not raise", r.get("ran") and r.get("raised") is None, r.get("tail") or r.get("raised"))
        check(t + "go2rtc.yaml is 0600", r.get("mode") == 0o600, oct(r["mode"]) if r.get("mode") is not None else r.get("tail"))
        check(t + "go2rtc.yaml created through os.open with a mode of 0600 or tighter",
              any(n == "go2rtc.yaml" and m & 0o077 == 0 for n, m in r.get("opens", [])), r.get("opens"))
        check(t + "no os.open(O_CREAT) of go2rtc.yaml was wider than 0600",
              all(m & 0o077 == 0 for n, m in r.get("opens", []) if n == "go2rtc.yaml"), r.get("opens"))
        check(t + "content is exactly render_config(settings)",
              r.get("bytes") is not None and r["bytes"].decode() == r.get("render"), "")
        check(t + "the config was already 0600 when go2rtc was launched", r.get("launch_modes") == ["600"], r.get("launch_modes"))
        check(t + "the data dir holds only go2rtc.yaml and go2rtc.log (no stray temp file)",
              set(r.get("listing", [])) <= {"go2rtc.yaml", "go2rtc.log"} and "go2rtc.yaml" in r.get("listing", []), r.get("listing"))

    # secret set: pre-existing wide file is repaired and rewritten in full (chmod works)
    for premode in (0o666, 0o644, 0o640):
        r = run_case("go2rtc", True, 0o000, "real", preexist=JUNK.encode(), premode=premode)
        t = f"[secret set, existing go2rtc.yaml {premode:03o}] "
        check(t + "repaired to 0600", r.get("mode") == 0o600, oct(r["mode"]) if r.get("mode") is not None else r.get("tail"))
        check(t + "rewritten in full (truncated, no stale tail)",
              r.get("bytes") is not None and r["bytes"].decode() == r.get("render"), (r.get("bytes") or b"")[:60])
        check(t + "0600 when go2rtc was launched", r.get("launch_modes") == ["600"], r.get("launch_modes"))
    r = run_case("go2rtc", True, 0o022, "real", preexist=JUNK.encode(), premode=0o600)
    check("[secret set, existing 0600 go2rtc.yaml] stays 0600 and is rewritten in full",
          r.get("mode") == 0o600 and r.get("bytes") is not None and r["bytes"].decode() == r.get("render"), r.get("mode"))
    r = run_case("go2rtc", True, 0o022, "real", preexist=JUNK.encode(), premode=0o400)
    check("[secret set, existing read-only 0400 go2rtc.yaml] does not leave a wider file",
          r.get("mode") is not None and r["mode"] & 0o077 == 0, oct(r["mode"]) if r.get("mode") is not None else r.get("tail"))

    # ---------------------------------------------------------------- secret unset: go2rtc.yaml is today's behaviour
    for u in (0o000, 0o022):
        r = run_case("go2rtc", False, u, "real")
        t = f"[secret unset, umask {u:03o}] "
        check(t + "go2rtc.yaml is 0600 after _spawn (write_text then chmod)", r.get("raised") is None and r.get("mode") == 0o600, r.get("mode"))
        check(t + "chmod(0o600) was called on go2rtc.yaml",
              ["go2rtc.yaml", 0o600] in [list(c) for c in r.get("chmods", [])], r.get("chmods"))
        check(t + "go2rtc.yaml was NOT created with os.open (today's write_text path)",
              not any(n == "go2rtc.yaml" for n, m in r.get("opens", [])), r.get("opens"))
        check(t + "content is exactly render_config(settings)", r.get("bytes") is not None and r["bytes"].decode() == r.get("render"), "")
    r = run_case("go2rtc", False, 0o022, "real", preexist=JUNK.encode(), premode=0o666)
    check("[secret unset, existing go2rtc.yaml 666] repaired to 0600 by the chmod, as today", r.get("mode") == 0o600, r.get("mode"))

    # ---------------------------------------------------------------- secret set: export_signing_key.pem
    for u, r in creation_cases("key", True).items():
        t = f"[secret set, umask {u:03o}, chmod raises] "
        check(t + "key generation did not raise", r.get("ran") and r.get("raised") is None, r.get("tail") or r.get("raised"))
        check(t + "export_signing_key.pem is 0600", r.get("mode") == 0o600, oct(r["mode"]) if r.get("mode") is not None else r.get("tail"))
        check(t + "created through os.open with a mode of 0600 or tighter",
              any(n == "export_signing_key.pem" and m & 0o077 == 0 for n, m in r.get("opens", [])), r.get("opens"))
        check(t + "no os.open(O_CREAT) of the key was wider than 0600",
              all(m & 0o077 == 0 for n, m in r.get("opens", []) if n == "export_signing_key.pem"), r.get("opens"))
        check(t + "the key is a valid PEM whose public key is the one returned",
              r.get("bytes") is not None and r["bytes"].startswith(b"-----BEGIN PRIVATE KEY-----") and bool(r.get("public")), "")
        check(t + "no stray temp file in the data dir", r.get("listing") == ["export_signing_key.pem"], r.get("listing"))

    pem, pub = make_key_pem()
    from Crypto.PublicKey import ECC  # noqa: F401
    import export as _unused  # noqa: F401  (fingerprint helper only; imported without a secret)
    fp = _unused.key_fingerprint(pub)
    for premode in (0o666, 0o644, 0o640):
        r = run_case("key", True, 0o022, "real", preexist=pem, premode=premode)
        t = f"[secret set, existing key {premode:03o}] "
        check(t + "repaired to 0600", r.get("mode") == 0o600, oct(r["mode"]) if r.get("mode") is not None else r.get("tail"))
        check(t + "key bytes unchanged", r.get("bytes") == pem, "")
        check(t + "public key and fingerprint unchanged", r.get("public") == pub and r.get("fingerprint") == fp, r.get("fingerprint"))
    r = run_case("key", True, 0o000, "raise", preexist=pem, premode=0o600)
    check("[secret set, existing 0600 key, chmod raises] returned the same key, bytes unchanged, still 0600",
          r.get("raised") is None and r.get("public") == pub and r.get("bytes") == pem and r.get("mode") == 0o600, r.get("raised"))

    # ---------------------------------------------------------------- secret unset: key is today's behaviour
    r = run_case("key", False, 0o022, "real")
    check("[secret unset, umask 022] new key is 0600 via write_text then chmod(0o600)",
          r.get("raised") is None and r.get("mode") == 0o600 and ["export_signing_key.pem", 0o600] in [list(c) for c in r.get("chmods", [])],
          f"{r.get('mode')} {r.get('chmods')}")
    check("[secret unset] new key was NOT created through os.open", not any(n == "export_signing_key.pem" for n, m in r.get("opens", [])), r.get("opens"))
    r = run_case("key", False, 0o000, "raise")
    check("[secret unset, umask 0, chmod raises] key creation still succeeds and the file is whatever write_text made (best-effort chmod)",
          r.get("raised") is None and r.get("mode") == 0o666, f"{r.get('raised')} {r.get('mode') if r.get('mode') is None else oct(r['mode'])}")
    r = run_case("key", False, 0o022, "real", preexist=pem, premode=0o644)
    check("[secret unset, existing key 644] mode untouched (today never chmods an existing key), bytes unchanged",
          r.get("mode") == 0o644 and r.get("bytes") == pem and r.get("public") == pub and r.get("fingerprint") == fp, r.get("mode"))

    print(f"{sum(PASS)}/{len(PASS)} passed")
    sys.exit(0 if all(PASS) else 1)


if __name__ == "__main__":
    if "--child" in sys.argv:
        child()
    else:
        main()
