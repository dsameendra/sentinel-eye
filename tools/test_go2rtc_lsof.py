"""The macOS app starts the backend with PATH holding only the bundle's own bin/ (docs/mac/SPEC.md section 1.6), so the
RTSP listener check must find lsof without PATH; otherwise a healthy go2rtc is killed as "squatted". Skips the live
check where /usr/sbin/lsof does not exist (Linux).

   .venv/bin/python3 tools/test_go2rtc_lsof.py
"""
import os
import socket
import sys
import tempfile
from pathlib import Path
from unittest import mock

SCRATCH = tempfile.TemporaryDirectory()
os.environ["SENTINEL_DATA"] = SCRATCH.name
sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "app"))
import go2rtc

FAILED = []


def check(name, ok):
    print(("PASS " if ok else "FAIL ") + name)
    if not ok:
        FAILED.append(name)


if Path("/usr/sbin/lsof").exists():
    with socket.create_server(("127.0.0.1", 0)) as srv, mock.patch.dict(os.environ, {"PATH": SCRATCH.name}):
        check("finds the listener's pid with nothing useful on PATH",
              go2rtc._listener_pids(srv.getsockname()[1]) == {os.getpid()})
with mock.patch.object(go2rtc.os.path, "exists", return_value=False):
    check("falls back to PATH where /usr/sbin/lsof is missing", go2rtc._lsof() == "lsof")

print("FAILED: " + ", ".join(FAILED) if FAILED else "all passed")
sys.exit(1 if FAILED else 0)
