"""Which ffmpeg and ffprobe the backend spawns.

By default the bare names "ffmpeg" and "ffprobe", resolved from PATH exactly as before. The macOS app bundles its own
binaries and points SENTINEL_FFMPEG / SENTINEL_FFPROBE at them (absolute paths). A set but unusable value stops the
import with a message that does not echo the value: it is a filesystem path of the user's machine and silently
falling back to PATH would run a different ffmpeg than the one the app shipped and tested.
"""
import os
import sys


def _pick(var: str, default: str) -> str:
    val = os.environ.get(var)
    if not val:
        return default
    if not (os.path.isabs(val) and os.path.isfile(val) and os.access(val, os.X_OK)):
        sys.exit(f"{var} must be an absolute path to an executable")
    return val


FFMPEG = _pick("SENTINEL_FFMPEG", "ffmpeg")
FFPROBE = _pick("SENTINEL_FFPROBE", "ffprobe")
