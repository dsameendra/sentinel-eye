"""The message a non-admin's live tile gets for a go2rtc error still reads as "can't reach the camera" (U-84).

web/js/tile.js chooses the tile's message from words in the error. Non-admins don't receive go2rtc's own words
(tools/test_error_redaction.py), so what they do receive has to lead tile.js to the same message for a refused,
timed-out or unrouted connection, and say nothing about the recorder.

Calls server's frame rewriter directly, with tile.js's own patterns. No network, no go2rtc, a scratch
SENTINEL_DATA.

   .venv/bin/python3 tools/test_ws_error_unreachable.py
"""
import json
import os
import re
import shutil
import sys
import tempfile
from pathlib import Path

DATA = tempfile.mkdtemp(prefix="se-ws-wording-")
os.environ["SENTINEL_DATA"] = DATA
for k in ("SENTINEL_ADMIN_PASSWORD", "SENTINEL_APP_SECRET", "SENTINEL_APP_MODE"):
    os.environ.pop(k, None)
sys.path.insert(0, "app")
import server

PASS = []
TILE = Path(__file__).resolve().parent.parent / "web" / "js" / "tile.js"
UNREACHABLE = "Can't reach the camera — retrying"


def check(name, ok, extra=""):
    PASS.append(bool(ok))
    print(("PASS " if ok else "FAIL ") + name + (f"  [{str(extra)[:220]}]" if extra and not ok else ""))


def tile_message(err):
    """friendlyError() from tile.js: the first of its patterns that matches, else its fallback."""
    block = TILE.read_text().split("const friendlyError", 1)[1].split("};", 1)[0]
    for pattern, quote, text in re.findall(r"if \(/(.+?)/i\.test\(err\)\) return (['\"])(.+?)\2;", block):
        if re.search(pattern, err, re.I):
            return text
    return "Connecting…"


def main():
    check("precondition: tile.js's patterns were read",
          tile_message("connection refused") == UNREACHABLE and tile_message("zzz") == "Connecting…")
    raw = {
        "refused": "streams: dial tcp 192.0.2.10:10554: connect: connection refused",
        "timed out": "streams: dial tcp 192.0.2.10:10554: i/o timeout (timed out)",
        "no route": "streams: dial tcp 192.0.2.10:10554: connect: no route to host",
    }
    for prefix in ("mse:", "webrtc/offer:"):
        for label, detail in raw.items():
            out = server._public_ws_frame(json.dumps({"type": "error", "value": f"{prefix} {detail}"}))
            check(f"{prefix} {label}: exactly `{prefix} stream unreachable`",
                  json.loads(out) == {"type": "error", "value": f"{prefix} stream unreachable"}, out)
            check(f"{prefix} {label}: the tile says it can't reach the camera",
                  tile_message(json.loads(out)["value"]) == UNREACHABLE, out)
        out = server._public_ws_frame(json.dumps(
            {"type": "error", "value": f"{prefix} codecs not matched: video:H265 => video:H264"}))
        check(f"{prefix} an unsupported codec is still told apart",
              json.loads(out)["value"] == f"{prefix} codecs not matched", out)


if __name__ == "__main__":
    try:
        main()
    finally:
        shutil.rmtree(DATA, ignore_errors=True)
    print(f"\n{sum(PASS)}/{len(PASS)} passed")
    sys.exit(0 if PASS and all(PASS) else 1)
