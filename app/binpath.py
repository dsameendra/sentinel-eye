"""Which ffmpeg, ffprobe and go2rtc the backend spawns.

By default the bare names "ffmpeg" and "ffprobe", resolved from PATH exactly as before. The macOS app bundles its own
binaries and points SENTINEL_FFMPEG / SENTINEL_FFPROBE / SENTINEL_GO2RTC at them (absolute paths). A set but unusable value stops the
import with a message that does not echo the value: it is a filesystem path of the user's machine and silently
falling back to PATH would run a different ffmpeg than the one the app shipped and tested.
"""
import os
import sys


def _pick(var: str, default: str) -> str:
    val = os.environ.get(var)
    if not val:
        return default
    # No whitespace: go2rtc 1.9.14 splits its ffmpeg exec string on whitespace and quoting breaks its version probe,
    # so a path with a space cannot work there. The Mac supervisor passes a space-free symlink.
    if any(c.isspace() for c in val) or not (os.path.isabs(val) and os.path.isfile(val) and os.access(val, os.X_OK)):
        sys.exit(f"{var} must be an absolute path to an executable")
    return val


FFMPEG = _pick("SENTINEL_FFMPEG", "ffmpeg")
FFPROBE = _pick("SENTINEL_FFPROBE", "ffprobe")
GO2RTC = _pick("SENTINEL_GO2RTC", "")   # "" = the default location, chosen in go2rtc.py
