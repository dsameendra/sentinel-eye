"""Additional M100 mutation-survivor checks for export_signing_key.pem (U-90, H-12, AC-024).

Uses only scratch SENTINEL_DATA directories (never touches data/) and covers
three exact mutation survivors:
  1. M3 (secret unset): a symlink at export_signing_key.pem pointing to a VALID
     Ed25519 key (mode 0644) causes export._signing_key() to raise without
     changing the target's bytes or mode.
  2. M5 (secret set): first-time creation of export_signing_key.pem passes
     os.O_EXCL alongside os.O_CREAT to os.open.
  3. M8 (in-process): the directory fd opened on DATA is closed (os.fstat(fd)
     raises OSError(errno.EBADF)) both on normal return and when a truncated
     key raises ValueError.

   .venv/bin/python3 tools/test_signing_key_m100.py
"""
import errno
import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
APP_DIR = str(ROOT / "app")
PY = sys.executable
SECRET = "u90-m100-secret-" + "A1b2C3d4" * 4  # matches [A-Za-z0-9_-]{32,}; test value only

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


def _generate_valid_key_bytes(scratch_dir):
    gen_dir = scratch_dir / "gen"
    gen_dir.mkdir(mode=0o700)
    r = _run(
        f"import sys; sys.path.insert(0, {APP_DIR!r}); import export; export._signing_key()",
        gen_dir,
        secret=False,
    )
    if r.returncode != 0:
        raise RuntimeError(f"failed to generate valid Ed25519 key: {r.stderr or r.stdout}")
    return (gen_dir / "export_signing_key.pem").read_bytes()


def test_m3_symlink_to_valid_key_secret_unset():
    base = Path(tempfile.mkdtemp(prefix="se-u90-m3-"))
    try:
        valid_bytes = _generate_valid_key_bytes(base)
        target = base / "target.pem"
        target.write_bytes(valid_bytes)
        os.chmod(target, 0o644)

        data_dir = base / "data"
        data_dir.mkdir(mode=0o700)
        key_path = data_dir / "export_signing_key.pem"
        key_path.symlink_to(target)

        code = f"""
import json, sys
sys.path.insert(0, {APP_DIR!r})
import export
try:
    export._signing_key()
    print(json.dumps({{"raised": False}}))
except Exception as exc:
    print(json.dumps({{
        "raised": True,
        "exc_type": type(exc).__name__,
        "errno": getattr(exc, "errno", None),
        "msg": str(exc),
    }}))
"""
        r = _run(code, data_dir, secret=False)
        check("M3 (secret unset): probe subprocess exited 0", r.returncode == 0, (r.stderr or "").strip())
        if r.returncode != 0:
            return
        info = json.loads(r.stdout.strip().splitlines()[-1])
        st_target = os.lstat(target)
        mode_after = stat.S_IMODE(st_target.st_mode)
        bytes_after = target.read_bytes()

        check(
            "M3 (secret unset): symlink to valid Ed25519 key raises",
            info["raised"],
            f"exc={info.get('exc_type')} errno={info.get('errno')}",
        )
        check(
            "M3 (secret unset): target mode unchanged (0644)",
            mode_after == 0o644,
            f"mode={oct(mode_after)}",
        )
        check(
            "M3 (secret unset): target bytes unchanged",
            bytes_after == valid_bytes,
            f"len_before={len(valid_bytes)} len_after={len(bytes_after)}",
        )
        check(
            "M3 (secret unset): export_signing_key.pem remains a symlink",
            key_path.is_symlink(),
        )
    finally:
        shutil.rmtree(base, ignore_errors=True)


def test_m5_o_excl_on_creation_secret_set():
    base = Path(tempfile.mkdtemp(prefix="se-u90-m5-"))
    try:
        data_dir = base / "data"
        data_dir.mkdir(mode=0o700)

        code = f"""
import json, os, sys
sys.path.insert(0, {APP_DIR!r})
import export

calls = []
real_open = os.open
def spy_open(path, flags, *args, **kwargs):
    try:
        p = os.fsdecode(path)
    except TypeError:
        p = str(path)
    calls.append({{"path": p, "flags": flags}})
    return real_open(path, flags, *args, **kwargs)

os.open = spy_open
try:
    export._signing_key()
finally:
    os.open = real_open

key_creat = [
    c for c in calls
    if os.path.basename(c["path"]) == "export_signing_key.pem"
    and (c["flags"] & os.O_CREAT) != 0
]
print(json.dumps({{
    "count": len(key_creat),
    "all_excl": all((c["flags"] & os.O_EXCL) != 0 for c in key_creat),
    "flags": [c["flags"] for c in key_creat],
}}))
"""
        r = _run(code, data_dir, secret=True)
        check("M5 (secret set): creation subprocess exited 0", r.returncode == 0, (r.stderr or "").strip())
        if r.returncode != 0:
            return
        info = json.loads(r.stdout.strip().splitlines()[-1])
        check(
            "M5 (secret set): os.open called with O_CREAT on export_signing_key.pem",
            info["count"] >= 1,
            f"count={info['count']}",
        )
        check(
            "M5 (secret set): O_CREAT call includes O_EXCL",
            info["count"] >= 1 and info["all_excl"],
            f"flags={info['flags']} O_EXCL={os.O_EXCL}",
        )
    finally:
        shutil.rmtree(base, ignore_errors=True)


def _check_dir_fds_closed(label, data_dir, secret, truncated):
    old_data = os.environ.get("SENTINEL_DATA")
    old_secret = os.environ.get("SENTINEL_APP_SECRET")
    old_sys_path = list(sys.path)
    real_open = os.open
    data_real = os.path.realpath(str(data_dir))
    dir_fds = []
    raised = None

    try:
        os.environ["SENTINEL_DATA"] = str(data_dir)
        if secret:
            os.environ["SENTINEL_APP_SECRET"] = SECRET
        else:
            os.environ.pop("SENTINEL_APP_SECRET", None)

        if APP_DIR not in sys.path:
            sys.path.insert(0, APP_DIR)

        for mod_name in ("export", "settings", "appsecret"):
            sys.modules.pop(mod_name, None)
        import export as export_mod

        def spy_open(path, flags, *args, **kwargs):
            fd = real_open(path, flags, *args, **kwargs)
            try:
                p = os.fsdecode(path)
                if os.path.realpath(p) == data_real:
                    dir_fds.append(fd)
            except Exception:
                pass
            return fd

        os.open = spy_open
        try:
            export_mod._signing_key()
        except Exception as exc:
            raised = exc
        finally:
            os.open = real_open

        if truncated:
            check(
                f"{label}: truncated key raises ValueError",
                isinstance(raised, ValueError),
                f"raised={type(raised).__name__ if raised else None}",
            )
        else:
            check(
                f"{label}: normal call returns without raising",
                raised is None,
                f"raised={type(raised).__name__ if raised else None}",
            )

        check(
            f"{label}: observed directory fd opened on DATA",
            len(dir_fds) >= 1,
            f"dir_fds={dir_fds}",
        )

        leaked = []
        for fd in dir_fds:
            try:
                os.fstat(fd)
                leaked.append((fd, "still-open"))
            except OSError as exc:
                if exc.errno != errno.EBADF:
                    leaked.append((fd, f"errno={exc.errno}"))
            finally:
                try:
                    os.close(fd)
                except OSError:
                    pass

        check(
            f"{label}: all DATA directory fds closed (EBADF)",
            len(dir_fds) >= 1 and not leaked,
            f"leaked={leaked}",
        )
    finally:
        os.open = real_open
        if old_data is None:
            os.environ.pop("SENTINEL_DATA", None)
        else:
            os.environ["SENTINEL_DATA"] = old_data
        if old_secret is None:
            os.environ.pop("SENTINEL_APP_SECRET", None)
        else:
            os.environ["SENTINEL_APP_SECRET"] = old_secret
        sys.path[:] = old_sys_path


def test_m8_lock_fd_closed_in_process():
    for secret_label, secret in (("secret unset", False), ("secret set", True)):
        base = Path(tempfile.mkdtemp(prefix="se-u90-m8-ok-"))
        try:
            _check_dir_fds_closed(f"M8 ({secret_label}, normal)", base, secret=secret, truncated=False)
        finally:
            shutil.rmtree(base, ignore_errors=True)

        base = Path(tempfile.mkdtemp(prefix="se-u90-m8-trunc-"))
        try:
            key_path = base / "export_signing_key.pem"
            key_path.write_bytes(b"-----BEGIN PRIVATE KEY-----\ntruncated")
            os.chmod(key_path, 0o600)
            _check_dir_fds_closed(f"M8 ({secret_label}, truncated)", base, secret=secret, truncated=True)
        finally:
            shutil.rmtree(base, ignore_errors=True)


def main():
    test_m3_symlink_to_valid_key_secret_unset()
    test_m5_o_excl_on_creation_secret_set()
    test_m8_lock_fd_closed_in_process()

    passed = sum(PASS)
    total = len(PASS)
    print(f"\n{passed}/{total} passed")
    sys.exit(0 if passed == total else 1)


if __name__ == "__main__":
    main()
