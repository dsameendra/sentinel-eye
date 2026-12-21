"""Checks for atomic creation of export_signing_key.pem (U-90, H-12, AC-024).

Uses only scratch SENTINEL_DATA directories (never touches data/) and tests
both with SENTINEL_APP_SECRET unset and set:
  1. 16 separate subprocesses call export._signing_key() concurrently against
     an empty data directory: all exit 0, all return the same public key hex,
     exactly one key file (export_signing_key.pem) exists with mode 0600, and
     no temporary files remain.
  2. A pre-existing truncated/unparseable export_signing_key.pem causes
     export._signing_key() to raise without changing its bytes or mtime.
  3. An existing valid key is returned untouched (same bytes, public key hex,
     fingerprint, mtime, mode 0600).
  4. A new key created under umask 0 has mode 0600.
  5. A symlink at export_signing_key.pem raises without modifying the target's
     content or mode.

   .venv/bin/python3 tools/test_signing_key.py
"""
import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
APP_DIR = str(ROOT / "app")
PY = sys.executable
SECRET = "u90-test-secret-" + "A1b2C3d4" * 4   # matches [A-Za-z0-9_-]{32,}; test value only

CONCURRENCY = 16
CONCURRENCY_ROUNDS = 2
PASS = []


def check(name, ok, extra=""):
    ok = bool(ok)
    PASS.append(ok)
    print(("PASS " if ok else "FAIL ") + name + (f"  [{extra}]" if extra else ""))


def _env(data_dir, secret=False):
    env = {k: v for k, v in os.environ.items() if k != "SENTINEL_APP_SECRET"}
    env["SENTINEL_DATA"] = str(data_dir)
    if secret:
        env["SENTINEL_APP_SECRET"] = SECRET
    return env


def _run(code, data_dir, secret=False, timeout=30):
    return subprocess.run(
        [PY, "-c", code],
        cwd=str(ROOT),
        env=_env(data_dir, secret=secret),
        capture_output=True,
        text=True,
        timeout=timeout,
    )


WORKER_CODE = """
import json, os, sys, time
from pathlib import Path

sys.path.insert(0, sys.argv[1])
ready_file = Path(sys.argv[2])
go_file = Path(sys.argv[3])

import export

ready_file.write_text("ready")
deadline = time.monotonic() + 20.0
while not go_file.exists():
    if time.monotonic() > deadline:
        raise TimeoutError("barrier timed out")
    time.sleep(0.001)

key = export._signing_key()
pub = export.public_key_hex()
print(json.dumps({
    "pub": pub,
    "fp": export.key_fingerprint(pub),
    "key_file": str(export.KEY_FILE),
    "data_dir": str(export.DATA),
    "has_key": key is not None,
}))
"""


def _is_lock_file(name):
    return name.endswith(".lock")


def test_concurrency(label, secret):
    for rnd in range(1, CONCURRENCY_ROUNDS + 1):
        prefix = f"{label} round {rnd}: "
        base = Path(tempfile.mkdtemp(prefix="se-u90-conc-"))
        data_dir = base / "data"
        data_dir.mkdir(mode=0o700)
        ready_dir = base / "ready"
        ready_dir.mkdir()
        go_file = base / "go"
        procs = []
        try:
            env = _env(data_dir, secret=secret)
            for i in range(CONCURRENCY):
                p = subprocess.Popen(
                    [PY, "-c", WORKER_CODE, APP_DIR, str(ready_dir / str(i)), str(go_file)],
                    cwd=str(ROOT),
                    env=env,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    text=True,
                )
                procs.append(p)

            deadline = time.monotonic() + 15.0
            while len(list(ready_dir.iterdir())) < CONCURRENCY:
                if time.monotonic() > deadline:
                    break
                time.sleep(0.005)
            go_file.write_text("go")

            results = []
            failures = []
            for i, p in enumerate(procs):
                out, err = p.communicate(timeout=30)
                if p.returncode != 0:
                    failures.append((i, p.returncode, (err or out).strip().splitlines()[-1:]))
                else:
                    try:
                        results.append(json.loads(out.strip().splitlines()[-1]))
                    except Exception as exc:
                        failures.append((i, "bad-json", str(exc)))

            check(
                prefix + f"all {CONCURRENCY} processes exit 0",
                len(results) == CONCURRENCY and not failures,
                f"ok={len(results)}/{CONCURRENCY}" + (f" err={failures[:2]}" if failures else ""),
            )

            pubs = {r["pub"] for r in results}
            fps = {r["fp"] for r in results}
            check(
                prefix + "all callers return identical public key hex",
                len(results) == CONCURRENCY and len(pubs) == 1 and len(next(iter(pubs))) == 64,
                f"unique_pubs={len(pubs)} unique_fps={len(fps)}",
            )

            key_path = data_dir / "export_signing_key.pem"
            entries = sorted(p.name for p in data_dir.iterdir())
            non_lock = [n for n in entries if not _is_lock_file(n)]
            is_reg = key_path.exists() and not key_path.is_symlink() and key_path.is_file()
            mode = stat.S_IMODE(os.lstat(key_path).st_mode) if key_path.exists() else None
            check(
                prefix + "exactly one key file, regular file, mode 0600",
                is_reg and mode == 0o600,
                f"exists={key_path.exists()} reg={is_reg} mode={oct(mode) if mode is not None else None}",
            )
            check(
                prefix + "no temporary files left in SENTINEL_DATA",
                non_lock == ["export_signing_key.pem"],
                f"entries={entries}",
            )
        finally:
            for p in procs:
                if p.poll() is None:
                    p.kill()
                    p.wait()
            shutil.rmtree(base, ignore_errors=True)


def test_truncated_key(label, secret):
    base = Path(tempfile.mkdtemp(prefix="se-u90-trunc-"))
    try:
        key_path = base / "export_signing_key.pem"
        garbage = b"-----BEGIN PRIVATE KEY-----\ntruncated"
        key_path.write_bytes(garbage)
        os.chmod(key_path, 0o600)
        st_before = os.lstat(key_path)

        r = _run(
            f"import sys; sys.path.insert(0, {APP_DIR!r}); import export; export._signing_key()",
            base,
            secret=secret,
        )
        st_after = os.lstat(key_path)
        bytes_after = key_path.read_bytes()
        non_lock = sorted(p.name for p in base.iterdir() if not _is_lock_file(p.name))

        check(
            f"{label}: truncated key raises",
            r.returncode != 0,
            f"rc={r.returncode}",
        )
        check(
            f"{label}: truncated key bytes unchanged",
            bytes_after == garbage,
            f"len_before={len(garbage)} len_after={len(bytes_after)}",
        )
        check(
            f"{label}: truncated key mtime unchanged",
            st_after.st_mtime_ns == st_before.st_mtime_ns,
            f"before={st_before.st_mtime_ns} after={st_after.st_mtime_ns}",
        )
        check(
            f"{label}: truncated key leaves no temp files",
            non_lock == ["export_signing_key.pem"],
            f"non_lock={non_lock}",
        )
    finally:
        shutil.rmtree(base, ignore_errors=True)


def test_existing_valid_key(label, secret):
    base = Path(tempfile.mkdtemp(prefix="se-u90-valid-"))
    try:
        code = (
            f"import json, sys; sys.path.insert(0, {APP_DIR!r}); import export; "
            "export._signing_key(); pub = export.public_key_hex(); "
            "print(json.dumps({'pub': pub, 'fp': export.key_fingerprint(pub)}))"
        )
        r1 = _run(code, base, secret=secret)
        check(f"{label}: initial key creation succeeds", r1.returncode == 0, (r1.stderr or "").strip())
        if r1.returncode != 0:
            return
        info1 = json.loads(r1.stdout.strip().splitlines()[-1])
        key_path = base / "export_signing_key.pem"
        bytes1 = key_path.read_bytes()
        st1 = os.lstat(key_path)

        r2 = _run(code, base, secret=secret)
        check(f"{label}: second _signing_key() call succeeds", r2.returncode == 0, (r2.stderr or "").strip())
        if r2.returncode != 0:
            return
        info2 = json.loads(r2.stdout.strip().splitlines()[-1])
        bytes2 = key_path.read_bytes()
        st2 = os.lstat(key_path)

        check(
            f"{label}: existing valid key bytes unchanged",
            bytes2 == bytes1,
        )
        check(
            f"{label}: existing valid key public hex and fingerprint unchanged",
            info2["pub"] == info1["pub"] and info2["fp"] == info1["fp"],
            f"fp={info2['fp']}",
        )
        check(
            f"{label}: existing valid key mtime unchanged and mode 0600",
            st2.st_mtime_ns == st1.st_mtime_ns and stat.S_IMODE(st2.st_mode) == 0o600,
            f"mode={oct(stat.S_IMODE(st2.st_mode))}",
        )
    finally:
        shutil.rmtree(base, ignore_errors=True)


def test_umask_zero(label, secret):
    base = Path(tempfile.mkdtemp(prefix="se-u90-umask-"))
    try:
        code = (
            f"import os, sys; os.umask(0); sys.path.insert(0, {APP_DIR!r}); "
            "import export; export._signing_key()"
        )
        r = _run(code, base, secret=secret)
        key_path = base / "export_signing_key.pem"
        exists = key_path.exists() and not key_path.is_symlink()
        mode = stat.S_IMODE(os.lstat(key_path).st_mode) if exists else None
        check(
            f"{label}: new key created under umask 0 has mode 0600",
            r.returncode == 0 and exists and mode == 0o600,
            f"rc={r.returncode} mode={oct(mode) if mode is not None else None}",
        )
    finally:
        shutil.rmtree(base, ignore_errors=True)


def test_symlink_refused(label, secret):
    base = Path(tempfile.mkdtemp(prefix="se-u90-sym-"))
    try:
        target = base / "target.pem"
        target_bytes = b"sentinel-target-bytes\n"
        target.write_bytes(target_bytes)
        os.chmod(target, 0o644)
        data_dir = base / "data"
        data_dir.mkdir(mode=0o700)
        key_path = data_dir / "export_signing_key.pem"
        key_path.symlink_to(target)

        r = _run(
            f"import sys; sys.path.insert(0, {APP_DIR!r}); import export; export._signing_key()",
            data_dir,
            secret=secret,
        )
        st_target = os.lstat(target)
        check(
            f"{label}: symlink key raises",
            r.returncode != 0,
            f"rc={r.returncode}",
        )
        check(
            f"{label}: symlink target bytes and mode unchanged",
            target.read_bytes() == target_bytes and stat.S_IMODE(st_target.st_mode) == 0o644,
            f"mode={oct(stat.S_IMODE(st_target.st_mode))}",
        )
        check(
            f"{label}: export_signing_key.pem remains a symlink",
            key_path.is_symlink(),
        )
    finally:
        shutil.rmtree(base, ignore_errors=True)


def main():
    for label, secret in (("secret unset", False), ("secret set", True)):
        test_concurrency(label, secret)
        test_truncated_key(label, secret)
        test_existing_valid_key(label, secret)
        test_umask_zero(label, secret)
        test_symlink_refused(label, secret)

    passed = sum(PASS)
    total = len(PASS)
    print(f"\n{passed}/{total} passed")
    sys.exit(0 if passed == total else 1)


if __name__ == "__main__":
    main()
