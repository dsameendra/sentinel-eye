"""Red-team checks for H-9 / AC-017 owner-only creation of go2rtc.yaml and export_signing_key.pem (plan U-09).

Covers edge cases when SENTINEL_APP_SECRET is set:
  1. Symlink at go2rtc.yaml (target 0666 / 0644 must not be chmodded or overwritten)
  2. Symlink at export_signing_key.pem (valid Ed25519 0666 must raise and stay 0666; non-key 0644 must stay 0644)
  3. Directory at go2rtc.yaml / export_signing_key.pem (0755 must not lose +x)
  4. FIFO at go2rtc.yaml / export_signing_key.pem (0644 must not hang past 3 s and must stay 0644)
  5. Non-atomic write / 0-byte key file (mid-write failure must leave no 0-byte file; retry must succeed)
  6. Raw fd leak on os.fdopen error (fd from os.open must be closed, fstat -> EBADF)
  7. Unset-secret parity quick check

   .venv/bin/python3 tools/test_perms_redteam.py

Each case runs in a fresh child interpreter (--child) with a scratch data dir. Never touches data/, a recorder, or the
real go2rtc.
"""
import errno
import json
import os
import shlex
import shutil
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
SECRET = "u09-redteam-secret-" + "X9y8Z7w6" * 4   # matches [A-Za-z0-9_-]{32,}; test value only
DVR_PASSWORD = "u09-redteam-dvr-pass"
SAFE_CONTENT = b"do not touch"


def lmode(p):
    return os.lstat(p).st_mode & 0o7777


def is_fifo(p):
    return stat.S_ISFIFO(os.lstat(p).st_mode)


def is_dir(p):
    return stat.S_ISDIR(os.lstat(p).st_mode)


def make_key_pem():
    sys.path.insert(0, str(APP))
    from Crypto.PublicKey import ECC
    k = ECC.generate(curve="Ed25519")
    return k.export_key(format="PEM").encode(), k.public_key().export_key(format="raw").hex()


def make_fake_go2rtc(scratch, marker):
    fake = scratch / "go2rtc-fake"
    rec = "import os,sys;print(format(os.stat(sys.argv[1]).st_mode & 0o777, 'o'))"
    fake.write_text("#!/bin/sh\n" + shlex.quote(sys.executable) + " -c " + shlex.quote(rec) + ' "$2" >> "' + str(marker)
                    + '"\nexec sleep 300\n')
    fake.chmod(0o755)
    return fake


def child():
    spec = json.loads(os.environ["U09_RT_SPEC"])
    sys.path.insert(0, str(APP))
    what = spec["what"]
    mode_kind = spec.get("kind", "normal")
    res = {"raised": None}

    opened_fds = []
    fdopen_calls = 0
    write_fault_fired = False
    real_os_open = os.open
    real_os_fdopen = os.fdopen
    real_os_write = os.write
    data_dir = os.environ["SENTINEL_DATA"]

    if mode_kind == "midwrite_fail":
        target_fds = set()

        def tracking_open(path, flags, m=0o777, *a, **k):
            fd = real_os_open(path, flags, m, *a, **k)
            p = str(path)
            if (flags & os.O_CREAT) and (p.startswith(data_dir) or "export_signing_key" in p):
                target_fds.add(fd)
            return fd

        class _FailWrite:
            def __init__(self, f):
                self._f = f

            def write(self, data):
                nonlocal write_fault_fired
                if not write_fault_fired:
                    write_fault_fired = True
                    raise OSError(errno.ENOSPC, "simulated mid-write failure")
                return self._f.write(data)

            def __enter__(self):
                return self

            def __exit__(self, *exc):
                return self._f.__exit__(*exc)

            def __getattr__(self, name):
                return getattr(self._f, name)

        def fail_fdopen(fd, *a, **k):
            nonlocal fdopen_calls
            f = real_os_fdopen(fd, *a, **k)
            if fd in target_fds and not write_fault_fired:
                fdopen_calls += 1
                return _FailWrite(f)
            return f

        def fail_os_write(fd, data):
            nonlocal write_fault_fired
            if fd in target_fds and not write_fault_fired:
                write_fault_fired = True
                raise OSError(errno.ENOSPC, "simulated mid-write failure")
            return real_os_write(fd, data)

        os.open = tracking_open
        os.fdopen = fail_fdopen
        os.write = fail_os_write

    elif mode_kind == "fdopen_fail":
        def tracking_open(path, flags, m=0o777, *a, **k):
            fd = real_os_open(path, flags, m, *a, **k)
            p = str(path)
            if (flags & os.O_CREAT) and (p.startswith(data_dir) or "go2rtc.yaml" in p or "export_signing_key" in p):
                opened_fds.append(fd)
            return fd

        def fail_once_fdopen(fd, *a, **k):
            nonlocal fdopen_calls
            if fd in opened_fds and fdopen_calls == 0:
                fdopen_calls += 1
                raise RuntimeError("simulated os.fdopen failure")
            return real_os_fdopen(fd, *a, **k)

        os.open = tracking_open
        os.fdopen = fail_once_fdopen

    if what == "go2rtc":
        import go2rtc
        from settings import Channel, Connection, Settings
        st = Settings(connection=Connection(host="10.0.0.5", username="admin", password=DVR_PASSWORD,
                                            encrypted=False, key=""), channels=[Channel(id="c1", channel=1)])
        g = go2rtc.Go2rtc(lambda: st)
        try:
            g._spawn()
        except BaseException as e:  # noqa: BLE001
            res["raised"] = type(e).__name__
            res["error"] = str(e)
        finally:
            try:
                g.stop()
            except BaseException:  # noqa: BLE001
                pass
    else:
        import export
        try:
            key = export._signing_key()
            res["public"] = key.public_key().export_key(format="raw").hex()
        except BaseException as e:  # noqa: BLE001
            res["raised"] = type(e).__name__
            res["error"] = str(e)

        if mode_kind == "midwrite_fail":
            # Inspect the file state right after the failed first write, before retry
            key_path = Path(data_dir) / "export_signing_key.pem"
            res["exists_after_fail"] = key_path.exists()
            res["size_after_fail"] = key_path.stat().st_size if key_path.exists() else None
            res["write_fault_fired"] = write_fault_fired
            # Restore real functions and retry
            os.open = real_os_open
            os.fdopen = real_os_fdopen
            os.write = real_os_write
            try:
                key2 = export._signing_key()
                res["retry_raised"] = None
                res["retry_public"] = key2.public_key().export_key(format="raw").hex()
            except BaseException as e:  # noqa: BLE001
                res["retry_raised"] = type(e).__name__
                res["retry_error"] = str(e)

    if mode_kind == "fdopen_fail":
        res["fdopen_calls"] = fdopen_calls
        res["opened_count"] = len(opened_fds)
        leaked = []
        for fd in opened_fds:
            try:
                os.fstat(fd)
                leaked.append(fd)
            except OSError as e:
                if e.errno != errno.EBADF:
                    leaked.append(f"{fd}:{e.errno}")
        res["leaked_fds"] = leaked

    print("RESULT:" + json.dumps(res))


def run_child(scratch, data, what, secret=True, kind="normal", timeout=15):
    marker = scratch / "launch.log"
    fake = make_fake_go2rtc(scratch, marker)
    env = {k: v for k, v in os.environ.items() if not k.startswith("SENTINEL_")}
    env.update(
        SENTINEL_DATA=str(data),
        SENTINEL_GO2RTC=str(fake),
        PYTHONDONTWRITEBYTECODE="1",
        U09_RT_SPEC=json.dumps({"what": what, "kind": kind}),
    )
    if secret:
        env["SENTINEL_APP_SECRET"] = SECRET
    try:
        r = subprocess.run(
            [sys.executable, str(HERE), "--child"],
            capture_output=True,
            text=True,
            env=env,
            timeout=timeout,
            cwd=str(ROOT),
            preexec_fn=lambda: os.umask(0o000),
        )
        lines = [l for l in r.stdout.splitlines() if l.startswith("RESULT:")]
        res = json.loads(lines[0][7:]) if lines else {}
        res["ran"] = bool(lines)
        res["timed_out"] = False
        res["tail"] = (r.stdout + r.stderr)[-300:]
        return res
    except subprocess.TimeoutExpired:
        return {"ran": False, "timed_out": True, "tail": f"timed out after {timeout}s"}


def make_scratch():
    scratch = Path(tempfile.mkdtemp(prefix="perms-rt-", dir="/private/tmp" if Path("/private/tmp").is_dir() else None))
    data = scratch / "data"
    data.mkdir(mode=0o700)
    return scratch, data


def main():
    pem, _pub = make_key_pem()

    # ---------------------------------------------------------------- 1. Symlink at go2rtc.yaml (HIGH)
    for target_mode in (0o666, 0o644):
        scratch, data = make_scratch()
        try:
            ext = scratch / "target.yaml"
            ext.write_bytes(SAFE_CONTENT)
            os.chmod(ext, target_mode)
            link = data / "go2rtc.yaml"
            link.symlink_to(ext)

            r = run_child(scratch, data, "go2rtc", secret=True)
            t = f"[symlink go2rtc.yaml -> {target_mode:03o}] "
            actual_mode = lmode(ext)
            actual_bytes = ext.read_bytes()
            check(t + f"target mode stays {target_mode:03o}", r.get("ran") and actual_mode == target_mode,
                  f"got {oct(actual_mode)} raised={r.get('raised')} {r.get('tail', '')}")
            check(t + "target content stays 'do not touch'", r.get("ran") and actual_bytes == SAFE_CONTENT,
                  f"got {actual_bytes[:40]!r}")
        finally:
            shutil.rmtree(scratch, ignore_errors=True)

    # ---------------------------------------------------------------- 2. Symlink at export_signing_key.pem (HIGH)
    scratch, data = make_scratch()
    try:
        ext = scratch / "real_key.pem"
        ext.write_bytes(pem)
        os.chmod(ext, 0o666)
        link = data / "export_signing_key.pem"
        link.symlink_to(ext)

        r = run_child(scratch, data, "key", secret=True)
        t = "[symlink export_signing_key.pem -> valid key 0666] "
        actual_mode = lmode(ext)
        check(t + "raises (does not read through symlink)", r.get("ran") and r.get("raised") is not None,
              f"raised={r.get('raised')} {r.get('tail', '')}")
        check(t + "target mode stays 0666", r.get("ran") and actual_mode == 0o666,
              f"got {oct(actual_mode)}")
    finally:
        shutil.rmtree(scratch, ignore_errors=True)

    scratch, data = make_scratch()
    try:
        ext = scratch / "not_a_key.txt"
        ext.write_bytes(SAFE_CONTENT)
        os.chmod(ext, 0o644)
        link = data / "export_signing_key.pem"
        link.symlink_to(ext)

        r = run_child(scratch, data, "key", secret=True)
        t = "[symlink export_signing_key.pem -> non-key 0644] "
        actual_mode = lmode(ext)
        check(t + "target mode stays 0644", r.get("ran") and actual_mode == 0o644,
              f"got {oct(actual_mode)} raised={r.get('raised')}")
        check(t + "target content unchanged", r.get("ran") and ext.read_bytes() == SAFE_CONTENT,
              f"got {ext.read_bytes()[:40]!r}")
    finally:
        shutil.rmtree(scratch, ignore_errors=True)

    # ---------------------------------------------------------------- 3. Directory at target path (MEDIUM)
    for what, fname in (("go2rtc", "go2rtc.yaml"), ("key", "export_signing_key.pem")):
        scratch, data = make_scratch()
        try:
            d = data / fname
            d.mkdir(mode=0o755)
            os.chmod(d, 0o755)  # ignore umask

            r = run_child(scratch, data, what, secret=True)
            t = f"[directory at {fname} 0755] "
            actual_mode = lmode(d)
            check(t + "remains a directory with mode 0755 (does not strip +x)",
                  r.get("ran") and is_dir(d) and actual_mode == 0o755,
                  f"is_dir={is_dir(d)} mode={oct(actual_mode)} raised={r.get('raised')}")
        finally:
            shutil.rmtree(scratch, ignore_errors=True)

    # ---------------------------------------------------------------- 4. FIFO at target path (MEDIUM)
    for what, fname in (("go2rtc", "go2rtc.yaml"), ("key", "export_signing_key.pem")):
        scratch, data = make_scratch()
        try:
            fifo = data / fname
            os.mkfifo(fifo, 0o644)
            os.chmod(fifo, 0o644)  # ignore umask

            r = run_child(scratch, data, what, secret=True, timeout=3)
            t = f"[FIFO at {fname} 0644] "
            check(t + "finishes within 3s timeout (does not block)", not r.get("timed_out") and r.get("ran"),
                  r.get("tail", ""))
            check(t + "FIFO stays a FIFO with mode 0644",
                  fifo.exists() and is_fifo(fifo) and lmode(fifo) == 0o644,
                  f"exists={fifo.exists()} mode={oct(lmode(fifo)) if fifo.exists() else None}")
        finally:
            shutil.rmtree(scratch, ignore_errors=True)

    # ---------------------------------------------------------------- 5. Non-atomic write / 0-byte key file (MEDIUM)
    scratch, data = make_scratch()
    try:
        r = run_child(scratch, data, "key", secret=True, kind="midwrite_fail")
        t = "[mid-write failure creating export_signing_key.pem] "
        check(t + "write fault actually fired", r.get("ran") and r.get("write_fault_fired") is True,
              f"ran={r.get('ran')} raised={r.get('raised')} {r.get('tail', '')}")
        check(t + "first attempt raised", r.get("raised") is not None, f"raised={r.get('raised')}")
        check(t + "no 0-byte export_signing_key.pem left behind",
              not (r.get("exists_after_fail") and r.get("size_after_fail") == 0),
              f"exists={r.get('exists_after_fail')} size={r.get('size_after_fail')}")
        check(t + "subsequent _signing_key() succeeds",
              r.get("retry_raised") is None and bool(r.get("retry_public")),
              f"retry_raised={r.get('retry_raised')} retry_error={r.get('retry_error')}")
    finally:
        shutil.rmtree(scratch, ignore_errors=True)

    # ---------------------------------------------------------------- 6. Raw fd leak on os.fdopen error (LOW)
    for what, fname in (("go2rtc", "go2rtc.yaml"), ("key", "export_signing_key.pem")):
        scratch, data = make_scratch()
        try:
            r = run_child(scratch, data, what, secret=True, kind="fdopen_fail")
            t = f"[os.fdopen error in {fname}] "
            check(t + "os.fdopen hook fired on opened fd",
                  r.get("ran") and r.get("fdopen_calls", 0) == 1 and r.get("opened_count", 0) >= 1,
                  f"fdopen_calls={r.get('fdopen_calls')} opened={r.get('opened_count')} {r.get('tail', '')}")
            check(t + "no leaked fd (os.fstat raises EBADF)",
                  r.get("ran") and r.get("leaked_fds") == [],
                  f"leaked={r.get('leaked_fds')}")
        finally:
            shutil.rmtree(scratch, ignore_errors=True)

    # ---------------------------------------------------------------- 7. Unset-secret parity quick check
    for what, fname in (("go2rtc", "go2rtc.yaml"), ("key", "export_signing_key.pem")):
        scratch, data = make_scratch()
        try:
            r = run_child(scratch, data, what, secret=False)
            p = data / fname
            check(f"[secret unset parity] {fname} created cleanly with mode 0600",
                  r.get("ran") and r.get("raised") is None and p.exists() and lmode(p) == 0o600,
                  f"raised={r.get('raised')} mode={oct(lmode(p)) if p.exists() else None} {r.get('tail', '')}")
        finally:
            shutil.rmtree(scratch, ignore_errors=True)

    print(f"{sum(PASS)}/{len(PASS)} passed")
    sys.exit(0 if all(PASS) else 1)


if __name__ == "__main__":
    if "--child" in sys.argv:
        child()
    else:
        main()
