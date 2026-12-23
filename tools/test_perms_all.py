"""Checks for H-9 for every install: go2rtc.yaml and export_signing_key.pem are owner-only from the moment they exist,
whether or not SENTINEL_APP_SECRET is set (docs/mac/SPEC.md H-9, SEC-e; PARITY M-009; AC-017; PLAN U-89).

Every case runs twice, with the secret unset (the run.sh / Docker shape, what U-89 changes) and set (the control: the
behaviour U-09 already shipped). With `umask 0` or 022 and `Path.chmod` / `os.chmod` raising, `Go2rtc._spawn` and
`export._signing_key()` leave their file 0600; a wider file is never created and then tightened; a pre-existing wider
file is repaired to 0600; an existing key keeps its bytes and fingerprint. The hardening U-09 gave the secret-set path
(symlink, directory, FIFO, failed write, fd leak) applies to everyone too.

   .venv/bin/python3 tools/test_perms_all.py

Each case runs in a child interpreter (this file with --child). A fake go2rtc script records the config's mode at the
moment it is launched. Scratch dirs only; nothing touches data/, a recorder or the real go2rtc.
"""
import json
import os
import shlex
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time
from pathlib import Path

PASS = []


def check(name, ok, extra=""):
    PASS.append(bool(ok))
    extra = " ".join(str(extra).split())[:300]
    print(("PASS " if ok else "FAIL ") + name + (f"  [{extra}]" if extra and not ok else ""))


HERE = Path(__file__).resolve()
ROOT = HERE.parent.parent
APP = ROOT / "app"
SECRET = "u89-test-secret-" + "A1b2C3d4" * 4   # matches [A-Za-z0-9_-]{32,}; a test value, not a real one
DVR_PASSWORD = "u89-dvr-pass-not-real"
JUNK = b"# stale and wide\n" + b"x" * 4000 + b"\n"
SAFE_CONTENT = b"do not touch"
NAMES = {"go2rtc": "go2rtc.yaml", "key": "export_signing_key.pem"}
STATES = (("secret unset", False), ("secret set", True))


def lmode(p):
    return os.lstat(p).st_mode & 0o7777


def octal(m):
    return None if m is None else oct(m)


# ---------------------------------------------------------------------------------------------------------- child side

def open_files():
    """Descriptors that refer to a regular file or a directory, as {fd: (dev, ino)}."""
    out = {}
    for fd in range(3, 512):
        try:
            st = os.fstat(fd)
        except OSError:
            continue
        if stat.S_ISREG(st.st_mode) or stat.S_ISDIR(st.st_mode):
            out[fd] = (st.st_dev, st.st_ino)
    return out


def child():
    spec = json.loads(os.environ["U89_SPEC"])
    sys.path.insert(0, str(APP))
    what, kind = spec["what"], spec["kind"]
    data = os.path.realpath(os.environ["SENTINEL_DATA"])
    res = {"raised": None}
    opens, fchmods, data_fds = [], [], set()
    real_chmod, real_fchmod, real_open, real_fdopen = os.chmod, os.fchmod, os.open, os.fdopen

    def chmod(path, mode, *a, **k):
        if spec["chmod"] in ("raise", "refused"):
            raise PermissionError(1, "chmod forbidden by the test")
        return real_chmod(path, mode, *a, **k)

    def fchmod(fd, mode):
        # recorded, and blocked only when every permission change is refused: a repair may use it, but it must not be
        # what makes a new file narrow
        fchmods.append(os.fstat(fd).st_mode & 0o777)
        if spec["chmod"] == "refused":
            raise PermissionError(1, "fchmod forbidden by the test")
        return real_fchmod(fd, mode)

    def spy_open(path, flags, mode=0o777, *a, **k):
        fd = real_open(path, flags, mode, *a, **k)
        p = os.fsdecode(path)
        if k.get("dir_fd") is not None or os.path.realpath(os.path.dirname(os.path.abspath(p))) == data:
            data_fds.add(fd)
            if flags & os.O_CREAT:
                opens.append((os.path.basename(p), mode))
        return fd

    # Path.chmod goes through os.chmod, so this covers both
    os.chmod, os.fchmod, os.open = chmod, fchmod, spy_open

    if kind == "fdopen_fail":
        fired = []

        def fail_once_fdopen(fd, *a, **k):
            if fd in data_fds and not fired:
                fired.append(fd)
                raise RuntimeError("simulated os.fdopen failure")
            return real_fdopen(fd, *a, **k)

        os.fdopen = fail_once_fdopen

    if what == "go2rtc":
        import go2rtc
        from settings import Channel, Connection, Settings
        st = Settings(connection=Connection(host="10.0.0.5", username="admin", password=DVR_PASSWORD,
                                            encrypted=False, key=""), channels=[Channel(id="c1", channel=1)])
        g = go2rtc.Go2rtc(lambda: st)
        call = g._spawn
    else:
        import export

        def call():
            key = export._signing_key()
            res["public"] = key.public_key().export_key(format="raw").hex()
            res["fingerprint"] = export.key_fingerprint(export.public_key_hex())

    before = open_files()
    if kind == "write_fail":
        # a real short write from the kernel, whichever way the code writes: nothing may grow past 10 bytes
        import resource
        signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
        limits = resource.getrlimit(resource.RLIMIT_FSIZE)
        resource.setrlimit(resource.RLIMIT_FSIZE, (10, limits[1]))
    try:
        call()
    except BaseException as e:   # noqa: BLE001 - recorded, judged by the parent
        res["raised"] = type(e).__name__
    finally:
        if kind == "write_fail":
            resource.setrlimit(resource.RLIMIT_FSIZE, limits)

    if kind in ("write_fail", "fdopen_fail"):
        log = os.path.join(data, "go2rtc.log")
        log_id = (os.stat(log).st_dev, os.stat(log).st_ino) if os.path.exists(log) else None
        res["leaked_fds"] = [fd for fd, ident in open_files().items() if before.get(fd) != ident and ident != log_id]

    if what == "key" and kind == "write_fail":
        key_path = Path(data) / NAMES["key"]
        res["size_after_fail"] = key_path.stat().st_size if key_path.exists() else None
        first = res.pop("raised")
        try:
            call()
            res["retry_raised"] = None
        except BaseException as e:   # noqa: BLE001
            res["retry_raised"] = type(e).__name__
        res["raised"] = first

    if what == "go2rtc":
        try:
            if res["raised"] is None and kind == "normal":
                marker = Path(spec["marker"])
                end = time.time() + 5
                while time.time() < end and not (marker.exists() and marker.read_text().strip()):
                    time.sleep(0.05)
        finally:
            g.stop()
        if kind == "normal":
            res["render"] = go2rtc.render_config(st)

    res["opens"] = opens
    res["fchmods"] = fchmods
    print("RESULT:" + json.dumps(res))


# --------------------------------------------------------------------------------------------------------- parent side

class Scratch:
    """A scratch data directory plus the fake go2rtc; removed on exit."""

    def __enter__(self):
        self.dir = Path(tempfile.mkdtemp(prefix="perms-all-", dir="/private/tmp" if Path("/private/tmp").is_dir() else None))
        self.data = self.dir / "data"
        self.data.mkdir(mode=0o700)
        self.marker = self.dir / "launch.log"
        self.fake = self.dir / "go2rtc-fake"
        rec = "import os,sys;print(format(os.stat(sys.argv[1]).st_mode & 0o777, 'o'))"
        self.fake.write_text("#!/bin/sh\n" + shlex.quote(sys.executable) + " -c " + shlex.quote(rec) + ' "$2" >> "'
                             + str(self.marker) + '"\nexec sleep 300\n')
        self.fake.chmod(0o755)
        return self

    def __exit__(self, *exc):
        shutil.rmtree(self.dir, ignore_errors=True)

    def listing(self):
        return sorted(p.name for p in self.data.iterdir() if not p.name.endswith(".lock"))

    def run(self, what, secret, umask=0o022, chmod="real", kind="normal", timeout=60):
        env = {k: v for k, v in os.environ.items() if not k.startswith("SENTINEL_")}
        env.update(SENTINEL_DATA=str(self.data), SENTINEL_GO2RTC=str(self.fake), PYTHONDONTWRITEBYTECODE="1",
                   U89_SPEC=json.dumps({"what": what, "chmod": chmod, "kind": kind, "marker": str(self.marker)}))
        if secret:
            env["SENTINEL_APP_SECRET"] = SECRET
        proc = subprocess.Popen([sys.executable, str(HERE), "--child"], stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                text=True, env=env, cwd=str(ROOT), umask=umask, start_new_session=True)
        try:
            out, err = proc.communicate(timeout=timeout)
            timed_out = False
        except subprocess.TimeoutExpired:
            timed_out = True
        finally:
            try:
                os.killpg(proc.pid, signal.SIGKILL)   # nothing (a fake go2rtc included) may outlive the case
            except (ProcessLookupError, PermissionError):
                pass
        if timed_out:
            out, err = proc.communicate()
        line = [l for l in out.splitlines() if l.startswith("RESULT:")]
        res = json.loads(line[0][7:]) if line else {}
        res.update(ran=bool(line), timed_out=timed_out, tail=(out + err)[-300:])
        target = self.data / NAMES[what]
        is_file = os.path.lexists(target) and stat.S_ISREG(os.lstat(target).st_mode)
        res["mode"] = lmode(target) if is_file else None
        res["bytes"] = target.read_bytes() if is_file else None
        res["listing"] = self.listing()
        res["launch_modes"] = self.marker.read_text().split() if self.marker.exists() else []
        return res


def creating_opens(res):
    """(name, mode) of every os.open(O_CREAT) in the data dir, leaving out go2rtc.log and lock files."""
    return [(n, m) for n, m in res.get("opens", []) if not n.endswith((".log", ".lock"))]


def fresh_config(state, secret):
    for umask in (0o000, 0o022):
        with Scratch() as s:
            r = s.run("go2rtc", secret, umask=umask, chmod="raise")
        t = f"[{state}, umask {umask:03o}, chmod raises] go2rtc: "
        check(t + "_spawn ran and did not raise", r["ran"] and r.get("raised") is None, r.get("raised") or r["tail"])
        check(t + "go2rtc.yaml is 0600", r["mode"] == 0o600, octal(r["mode"]))
        check(t + "go2rtc.yaml created through os.open with a mode of 0600 or tighter",
              any(n == "go2rtc.yaml" and not m & 0o077 for n, m in creating_opens(r)), r.get("opens"))
        check(t + "no os.open(O_CREAT) in the data dir was wider than 0600",
              r["ran"] and all(not m & 0o077 for n, m in creating_opens(r)), r.get("opens"))
        check(t + "no file was made wide and tightened afterwards with fchmod",
              r["ran"] and all(not m & 0o077 for m in r.get("fchmods", [])), r.get("fchmods"))
        check(t + "content is exactly render_config(settings)",
              r["bytes"] is not None and r["bytes"].decode() == r.get("render"), (r["bytes"] or b"")[:60])
        check(t + "the config was already 0600 when go2rtc was launched",
              bool(r["launch_modes"]) and set(r["launch_modes"]) == {"600"}, r["launch_modes"])
        check(t + "no stray file in the data dir",
              "go2rtc.yaml" in r["listing"] and set(r["listing"]) <= {"go2rtc.yaml", "go2rtc.log"}, r["listing"])


def fresh_key(state, secret):
    for umask in (0o000, 0o022):
        with Scratch() as s:
            r = s.run("key", secret, umask=umask, chmod="raise")
        t = f"[{state}, umask {umask:03o}, chmod raises] key: "
        check(t + "generation did not raise", r["ran"] and r.get("raised") is None, r.get("raised") or r["tail"])
        check(t + "export_signing_key.pem is 0600", r["mode"] == 0o600, octal(r["mode"]))
        check(t + "no os.open(O_CREAT) in the data dir was wider than 0600",
              r["ran"] and all(not m & 0o077 for n, m in creating_opens(r)), r.get("opens"))
        check(t + "no file was made wide and tightened afterwards with fchmod",
              r["ran"] and all(not m & 0o077 for m in r.get("fchmods", [])), r.get("fchmods"))
        check(t + "the file is a PEM private key and a public key was returned",
              (r["bytes"] or b"").startswith(b"-----BEGIN PRIVATE KEY-----") and bool(r.get("public")), "")
        check(t + "no stray file in the data dir", r["listing"] == ["export_signing_key.pem"], r["listing"])


def existing_config(state, secret):
    for premode in (0o666, 0o644, 0o640):
        with Scratch() as s:
            target = s.data / "go2rtc.yaml"
            target.write_bytes(JUNK)
            os.chmod(target, premode)
            r = s.run("go2rtc", secret, umask=0o000)
        t = f"[{state}, existing go2rtc.yaml {premode:03o}] "
        check(t + "repaired to 0600", r.get("raised") is None and r["mode"] == 0o600, f"{r.get('raised')} {octal(r['mode'])}")
        check(t + "rewritten in full (no stale tail)",
              r["bytes"] is not None and r["bytes"].decode() == r.get("render"), (r["bytes"] or b"")[:60])
        check(t + "0600 when go2rtc was launched",
              bool(r["launch_modes"]) and set(r["launch_modes"]) == {"600"}, r["launch_modes"])


def existing_key(state, secret, pem, public, fingerprint):
    for premode in (0o666, 0o644, 0o640):
        with Scratch() as s:
            target = s.data / "export_signing_key.pem"
            target.write_bytes(pem)
            os.chmod(target, premode)
            r = s.run("key", secret)
        t = f"[{state}, existing key {premode:03o}] "
        check(t + "repaired to 0600", r.get("raised") is None and r["mode"] == 0o600, f"{r.get('raised')} {octal(r['mode'])}")
        check(t + "key bytes unchanged", r["bytes"] == pem, "")
        check(t + "public key and fingerprint unchanged",
              r.get("public") == public and r.get("fingerprint") == fingerprint, r.get("fingerprint"))
    with Scratch() as s:
        target = s.data / "export_signing_key.pem"
        target.write_bytes(pem)
        os.chmod(target, 0o600)
        r = s.run("key", secret, umask=0o000, chmod="raise")
    check(f"[{state}, existing 0600 key, chmod raises] same key returned, bytes unchanged, still 0600",
          r.get("raised") is None and r.get("public") == public and r["bytes"] == pem and r["mode"] == 0o600,
          f"{r.get('raised')} {octal(r['mode'])}")
    with Scratch() as s:
        # a key owned by another uid (a Docker bind mount) cannot be repaired; exports must still be signable
        target = s.data / "export_signing_key.pem"
        target.write_bytes(pem)
        os.chmod(target, 0o644)
        r = s.run("key", secret, chmod="refused")
    check(f"[{state}, existing 0644 key, every permission change refused] the key still loads, bytes unchanged",
          r.get("raised") is None and r.get("public") == public and r["bytes"] == pem, r.get("raised") or r["tail"])


def hostile_paths(state, secret, pem):
    """What the U-09 red-team asked of the secret-set path, for whatever now stands where the file should be."""
    for target_mode in (0o666, 0o644):
        with Scratch() as s:
            ext = s.dir / "elsewhere.yaml"
            ext.write_bytes(SAFE_CONTENT)
            os.chmod(ext, target_mode)
            (s.data / "go2rtc.yaml").symlink_to(ext)
            r = s.run("go2rtc", secret, umask=0o000)
            t = f"[{state}, go2rtc.yaml is a symlink to a {target_mode:03o} file] "
            check(t + "the target keeps its mode", r["ran"] and lmode(ext) == target_mode, f"{oct(lmode(ext))} {r['tail']}")
            check(t + "the target keeps its content (the password is not written through the link)",
                  r["ran"] and ext.read_bytes() == SAFE_CONTENT, ext.read_bytes()[:40])

    with Scratch() as s:
        ext = s.dir / "elsewhere.pem"
        ext.write_bytes(pem)
        os.chmod(ext, 0o666)
        (s.data / "export_signing_key.pem").symlink_to(ext)
        r = s.run("key", secret, umask=0o000)
        check(f"[{state}, key is a symlink to a 0666 key] refused, target keeps its mode and bytes",
              r["ran"] and r.get("raised") is not None and lmode(ext) == 0o666 and ext.read_bytes() == pem,
              f"raised={r.get('raised')} {oct(lmode(ext))}")

    for what in ("go2rtc", "key"):
        with Scratch() as s:
            path = s.data / NAMES[what]
            path.mkdir()
            os.chmod(path, 0o755)
            r = s.run(what, secret, umask=0o000)
            check(f"[{state}, {NAMES[what]} is a directory] it keeps mode 0755 (the repair does not strip +x)",
                  r["ran"] and path.is_dir() and lmode(path) == 0o755, f"{oct(lmode(path))} {r['tail']}")
        with Scratch() as s:
            path = s.data / NAMES[what]
            os.mkfifo(path)
            os.chmod(path, 0o644)
            r = s.run(what, secret, umask=0o000, timeout=10)
            t = f"[{state}, {NAMES[what]} is a FIFO] "
            check(t + "does not block", r["ran"] and not r["timed_out"], "timed out after 10s" if r["timed_out"] else r["tail"])
            check(t + "stays a FIFO with mode 0644",
                  os.path.lexists(path) and stat.S_ISFIFO(os.lstat(path).st_mode) and lmode(path) == 0o644, "")


def failures(state, secret):
    with Scratch() as s:
        r = s.run("key", secret, umask=0o000, kind="write_fail")
    t = f"[{state}, key write fails part-way] "
    check(t + "the call raised", r["ran"] and r.get("raised") is not None, r.get("raised") or r["tail"])
    check(t + "no partial key is left under its name", r["ran"] and r.get("size_after_fail") is None, r.get("size_after_fail"))
    check(t + "no open descriptor left behind", r.get("leaked_fds") == [], r.get("leaked_fds"))
    check(t + "the next call succeeds and leaves one 0600 key",
          r["ran"] and r.get("retry_raised") is None and r["mode"] == 0o600 and r["listing"] == ["export_signing_key.pem"],
          f"{r.get('retry_raised')} {octal(r['mode'])} {r['listing']}")

    with Scratch() as s:
        r = s.run("go2rtc", secret, umask=0o000, kind="write_fail")
    t = f"[{state}, go2rtc.yaml write fails part-way] "
    check(t + "_spawn raised and launched nothing",
          r["ran"] and r.get("raised") is not None and r["launch_modes"] == [], f"{r.get('raised')} {r['launch_modes']}")
    check(t + "no open descriptor left behind", r.get("leaked_fds") == [], r.get("leaked_fds"))
    check(t + "whatever is left is not wider than 0600", r["ran"] and (r["mode"] is None or not r["mode"] & 0o077),
          octal(r["mode"]))

    for what in ("go2rtc", "key"):
        with Scratch() as s:
            r = s.run(what, secret, umask=0o000, kind="fdopen_fail")
        check(f"[{state}, os.fdopen fails on {NAMES[what]}] no open descriptor left behind",
              r["ran"] and r.get("leaked_fds") == [], r.get("leaked_fds") if r["ran"] else r["tail"])


def main():
    sys.path.insert(0, str(APP))
    from Crypto.PublicKey import ECC
    with tempfile.TemporaryDirectory(prefix="perms-all-parent-") as parent_data:
        os.environ["SENTINEL_DATA"] = parent_data   # export is imported only for the fingerprint helper
        os.environ.pop("SENTINEL_APP_SECRET", None)
        import export
        key = ECC.generate(curve="Ed25519")
        pem = key.export_key(format="PEM").encode()
        public = key.public_key().export_key(format="raw").hex()
        fingerprint = export.key_fingerprint(public)

    for state, secret in STATES:
        fresh_config(state, secret)
        fresh_key(state, secret)
        existing_config(state, secret)
        existing_key(state, secret, pem, public, fingerprint)
        hostile_paths(state, secret, pem)
        failures(state, secret)

    print(f"{sum(PASS)}/{len(PASS)} passed")
    sys.exit(0 if all(PASS) else 1)


if __name__ == "__main__":
    if "--child" in sys.argv:
        child()
    else:
        main()
