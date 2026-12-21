"""Additional M100 mutation-survivor checks for U-15 (go2rtc private unix socket,
random RTSP port, internal stream names).

Pure Python, scratch dirs only; never touches data/ or a real go2rtc binary.
Covers:
  1. M4: appsecret.internal_stream_name("c1_sub") raises exact RuntimeError
     (not TypeError or another exception) in a fresh subprocess with
     SENTINEL_APP_SECRET unset.
  2. M5: go2rtc._make_socket_dir() unix socket path boundary at exact UTF-8
     lengths 103 bytes (succeeds, returns a 103-byte path) and 104 bytes
     (raises ValueError without echoing the path).
  3. go2rtc.Go2rtc._verify_rtsp_listener(port, pid, is_up=True) fail-closed
     checks for _listener_pids returning set(), {pid, 9999}, {9999}, and {pid}.

   .venv/bin/python3 tools/test_go2rtc_auth_m100.py
"""
import json
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parent.parent
APP_DIR = str(ROOT / "app")
PY = sys.executable
TEST_SECRET = "AQgPFh0kKzI5QEdOVVxjanF4f4aNlJuiqbC3vsXM09o"  # test value only

# "<tmp>/se-<8 hex>/g.sock" => len(tmp) + 1 + 3 + 8 + 7 == len(tmp) + 19
SUFFIX_LEN = len("/") + len("se-") + 8 + len("/g.sock")
assert SUFFIX_LEN == 19

PASS = []


def check(name, ok, extra=""):
    ok = bool(ok)
    PASS.append(ok)
    extra = " ".join(str(extra).split())[:240]
    print(("PASS " if ok else "FAIL ") + name + (f"  [{extra}]" if extra and not ok else ""))


def _make_base_env(data_dir: Path, secret: str | None) -> dict:
    env = {k: v for k, v in os.environ.items() if not k.startswith("SENTINEL_")}
    env["SENTINEL_DATA"] = str(data_dir)
    env["PYTHONDONTWRITEBYTECODE"] = "1"
    if secret is not None:
        env["SENTINEL_APP_SECRET"] = secret
    return env


def _run_py(code: str, data_dir: Path, secret: str | None) -> subprocess.CompletedProcess:
    return subprocess.run(
        [PY, "-c", code],
        cwd=str(ROOT),
        env=_make_base_env(data_dir, secret),
        capture_output=True,
        text=True,
        timeout=30,
    )


def _exact_len_dir(parent: Path, target_len: int) -> Path:
    parent_str = str(parent)
    pad_len = target_len - len(parent_str.encode("utf-8")) - 1
    if pad_len < 1:
        raise RuntimeError(f"base temp dir too long ({len(parent_str)} bytes) for target {target_len}")
    d = parent / ("a" * pad_len)
    d.mkdir(mode=0o700, parents=True, exist_ok=True)
    actual_len = len(str(d).encode("utf-8"))
    if actual_len != target_len:
        raise RuntimeError(f"expected dir length {target_len}, got {actual_len}")
    return d


def test_m4_internal_stream_name_raises_exact_runtime_error():
    scratch = Path(tempfile.mkdtemp(prefix="se-u15-m4-"))
    try:
        data_dir = scratch / "data"
        data_dir.mkdir(mode=0o700)
        code = f"""
import json, sys
sys.path.insert(0, {APP_DIR!r})
import appsecret
try:
    appsecret.internal_stream_name("c1_sub")
    print(json.dumps({{"raised": False, "exc_type": None, "msg": None}}))
except BaseException as exc:
    print(json.dumps({{
        "raised": True,
        "exc_type": type(exc).__name__,
        "is_exact_runtime_error": type(exc) is RuntimeError,
        "msg": str(exc),
    }}))
"""
        r = _run_py(code, data_dir, secret=None)
        check("M4: fresh subprocess exited 0", r.returncode == 0, r.stderr.strip())
        if r.returncode != 0:
            return
        info = json.loads(r.stdout.strip().splitlines()[-1])
        check("M4: internal_stream_name raises when SENTINEL_APP_SECRET unset", info["raised"], info)
        check(
            "M4: internal_stream_name raises exact RuntimeError",
            info.get("is_exact_runtime_error") is True,
            f"got exc_type={info.get('exc_type')!r} msg={info.get('msg')!r}",
        )
    finally:
        shutil.rmtree(scratch, ignore_errors=True)


def test_m5_socket_path_boundary_103_vs_104():
    scratch = Path(tempfile.mkdtemp(prefix="se-u15-m5-"))
    short_parent = None
    try:
        data_dir = scratch / "data"
        data_dir.mkdir(mode=0o700)

        # Ensure parent dir is short enough to pad to exactly 84 and 85 UTF-8 bytes.
        if len(str(scratch).encode("utf-8")) + 2 > 84:
            short_parent = Path(tempfile.mkdtemp(prefix="m5-", dir="/tmp"))
            base = short_parent
        else:
            base = scratch

        dir_84 = _exact_len_dir(base, 103 - SUFFIX_LEN)  # 84 bytes -> 103-byte socket path
        dir_85 = _exact_len_dir(base, 104 - SUFFIX_LEN)  # 85 bytes -> 104-byte socket path

        code = f"""
import json, shutil, sys, tempfile
from pathlib import Path
from unittest import mock

sys.path.insert(0, {APP_DIR!r})
import go2rtc

out = {{}}

# 103-byte boundary: must succeed
dir_84 = {str(dir_84)!r}
sock_dir_103 = None
try:
    with mock.patch.object(tempfile, "gettempdir", return_value=dir_84):
        sock_dir_103, sock_path_103 = go2rtc._make_socket_dir()
    out["ok_103"] = {{
        "raised": False,
        "sock_dir": str(sock_dir_103),
        "sock_path": sock_path_103,
        "utf8_len": len(sock_path_103.encode("utf-8")),
        "dir_exists": Path(sock_dir_103).is_dir(),
    }}
except BaseException as exc:
    out["ok_103"] = {{
        "raised": True,
        "exc_type": type(exc).__name__,
        "msg": str(exc),
    }}
finally:
    if sock_dir_103 is not None:
        shutil.rmtree(sock_dir_103, ignore_errors=True)

# 104-byte boundary: must raise ValueError without echoing path
dir_85 = {str(dir_85)!r}
try:
    with mock.patch.object(tempfile, "gettempdir", return_value=dir_85):
        sock_dir_104, sock_path_104 = go2rtc._make_socket_dir()
    shutil.rmtree(sock_dir_104, ignore_errors=True)
    out["err_104"] = {{"raised": False, "sock_path": sock_path_104}}
except BaseException as exc:
    out["err_104"] = {{
        "raised": True,
        "is_value_error": isinstance(exc, ValueError),
        "exc_type": type(exc).__name__,
        "msg": str(exc),
    }}

print(json.dumps(out))
"""
        r = _run_py(code, data_dir, secret=TEST_SECRET)
        check("M5: boundary subprocess exited 0", r.returncode == 0, r.stderr.strip())
        if r.returncode != 0:
            return
        res = json.loads(r.stdout.strip().splitlines()[-1])

        ok103 = res["ok_103"]
        check(
            "M5: 103-byte socket path succeeds",
            not ok103["raised"] and ok103.get("dir_exists") is True,
            ok103,
        )
        check(
            "M5: 103-byte socket path has exact UTF-8 length 103",
            not ok103["raised"] and ok103.get("utf8_len") == 103,
            ok103,
        )
        if not ok103["raised"]:
            check(
                "M5: 103-byte created socket dir cleaned up",
                not Path(ok103["sock_dir"]).exists(),
                ok103["sock_dir"],
            )

        err104 = res["err_104"]
        check(
            "M5: 104-byte socket path raises ValueError",
            err104["raised"] and err104.get("is_value_error") is True,
            err104,
        )
        msg104 = err104.get("msg") or ""
        check(
            "M5: 104-byte ValueError does not echo temp dir path",
            err104["raised"] and str(dir_85) not in msg104 and "g.sock" not in msg104,
            msg104,
        )
    finally:
        if short_parent is not None:
            shutil.rmtree(short_parent, ignore_errors=True)
        shutil.rmtree(scratch, ignore_errors=True)


def test_verify_rtsp_listener_fail_closed():
    scratch = Path(tempfile.mkdtemp(prefix="se-u15-rtsp-"))
    try:
        data_dir = scratch / "data"
        data_dir.mkdir(mode=0o700)
        old_data = os.environ.get("SENTINEL_DATA")
        old_secret = os.environ.get("SENTINEL_APP_SECRET")
        old_path = list(sys.path)
        try:
            os.environ["SENTINEL_DATA"] = str(data_dir)
            os.environ["SENTINEL_APP_SECRET"] = TEST_SECRET
            if APP_DIR not in sys.path:
                sys.path.insert(0, APP_DIR)
            for mod_name in ("go2rtc", "appsecret", "settings"):
                sys.modules.pop(mod_name, None)
            import go2rtc

            g = go2rtc.Go2rtc(lambda: None)
            pid = 4242
            port = 28554
            cases = [
                ("empty set", set(), False),
                ("pid plus foreign pid", {pid, 9999}, False),
                ("foreign pid only", {9999}, False),
                ("exact pid only", {pid}, True),
            ]
            for label, pids, expected in cases:
                with mock.patch.object(go2rtc, "_listener_pids", return_value=pids):
                    got = g._verify_rtsp_listener(port, pid, is_up=True)
                check(
                    f"_verify_rtsp_listener({label}) -> {expected}",
                    got is expected,
                    f"pids={pids!r} got={got!r} expected={expected!r}",
                )
        finally:
            sys.path[:] = old_path
            if old_data is None:
                os.environ.pop("SENTINEL_DATA", None)
            else:
                os.environ["SENTINEL_DATA"] = old_data
            if old_secret is None:
                os.environ.pop("SENTINEL_APP_SECRET", None)
            else:
                os.environ["SENTINEL_APP_SECRET"] = old_secret
    finally:
        shutil.rmtree(scratch, ignore_errors=True)


def main():
    test_m4_internal_stream_name_raises_exact_runtime_error()
    test_m5_socket_path_boundary_103_vs_104()
    test_verify_rtsp_listener_fail_closed()

    passed = sum(PASS)
    total = len(PASS)
    print(f"\n{passed}/{total} passed")
    sys.exit(0 if passed == total else 1)


if __name__ == "__main__":
    main()
