#!/bin/bash
# Signs SentinelEye.app inside-out with hardened runtime and enforces safe credential/key output paths.
# Usage: sign.sh <app_path> --identity <identity> [--export-key-out <path>] [--credentials-out <path>]
set -euo pipefail
umask 077

HERE=$(cd "$(dirname "$0")" && pwd -P)
ENTITLEMENTS="${HERE}/../SentinelEye/Resources/SentinelEye.entitlements"

usage() {
  echo "Usage: $0 <app_path> --identity <identity> [--export-key-out <path>] [--credentials-out <path>]" >&2
  exit 2
}

if [ $# -lt 1 ]; then
  usage
fi

# Validate an output path immediately so duplicate flags cannot hide an earlier forbidden value.
# Checks Desktop, Documents, Mobile Documents, and any iCloud container reported by `brctl status`
# (bounded with a 3s timeout), case-insensitively across expanded, normpath, and realpath forms
# (handling existing symlinks, dangling symlinks, relative paths, and `..` through missing dirs).
check_output_path() {
  local flag="$1"
  local raw="$2"
  [ -n "$raw" ] || return 0

  python3 - "$flag" "$raw" <<'PY'
import os
import re
import shutil
import subprocess
import sys

flag = sys.argv[1]
raw = sys.argv[2]
home = os.environ.get("HOME", os.path.expanduser("~"))

prefixes = [
    os.path.join(home, "Desktop"),
    os.path.join(home, "Documents"),
    os.path.join(home, "Library", "Mobile Documents"),
]

def add_prefix(p):
    p = p.strip().rstrip("/")
    if not p:
        return
    prefixes.append(p)
    prefixes.append(os.path.normpath(p))
    prefixes.append(os.path.realpath(p))

for base in list(prefixes):
    add_prefix(base)

if shutil.which("brctl"):
    try:
        res = subprocess.run(
            ["brctl", "status"],
            capture_output=True,
            text=True,
            timeout=3,
            check=False,
        )
        out = res.stdout or ""
    except (OSError, subprocess.TimeoutExpired):
        out = ""
    for line in out.splitlines():
        m_container = re.search(r"container:\s*(/.*)", line)
        if m_container:
            cpath = m_container.group(1).strip().rstrip(">,;)\"'")
            add_prefix(cpath)
        m_mobile = re.search(r"(/[^\n]*?/Library/Mobile Documents[^>,;)\"']*)", line)
        if m_mobile:
            add_prefix(m_mobile.group(1).strip().rstrip(">,;)\"'"))

expanded = os.path.expanduser(raw)
if not os.path.isabs(expanded):
    expanded = os.path.join(os.getcwd(), expanded)

candidates = {
    expanded.rstrip("/") or "/",
    os.path.normpath(expanded),
    os.path.realpath(expanded),
    os.path.join(os.path.realpath(os.path.dirname(expanded)), os.path.basename(expanded)),
    os.path.join(os.path.realpath(os.path.dirname(os.path.normpath(expanded))), os.path.basename(os.path.normpath(expanded))),
}

norm_prefixes = []
for p in prefixes:
    cf = (p.rstrip("/") or "/").casefold()
    if cf and cf not in norm_prefixes:
        norm_prefixes.append(cf)

for cand in candidates:
    cand_cf = (cand.rstrip("/") or "/").casefold()
    for pref in norm_prefixes:
        if cand_cf == pref or cand_cf.startswith(pref + "/"):
            print(
                f"ERROR: refusing {flag} inside forbidden synced/user location ({pref}): {raw}",
                file=sys.stderr,
            )
            sys.exit(1)
PY
}

APP=""
IDENTITY=""

while [ $# -gt 0 ]; do
  case "$1" in
    --identity)
      [ $# -ge 2 ] || usage
      IDENTITY="$2"
      shift 2
      ;;
    --identity=*)
      IDENTITY="${1#--identity=}"
      shift
      ;;
    --export-key-out)
      [ $# -ge 2 ] || usage
      check_output_path "--export-key-out" "$2"
      shift 2
      ;;
    --export-key-out=*)
      check_output_path "--export-key-out" "${1#--export-key-out=}"
      shift
      ;;
    --credentials-out)
      [ $# -ge 2 ] || usage
      check_output_path "--credentials-out" "$2"
      shift 2
      ;;
    --credentials-out=*)
      check_output_path "--credentials-out" "${1#--credentials-out=}"
      shift
      ;;
    -h|--help)
      usage
      ;;
    -*)
      echo "ERROR: unknown option: $1" >&2
      usage
      ;;
    *)
      if [ -z "$APP" ]; then
        APP="$1"
        shift
      else
        echo "ERROR: unexpected argument: $1" >&2
        usage
      fi
      ;;
  esac
done

if [ -z "$APP" ] || [ -z "$IDENTITY" ]; then
  usage
fi

if [ ! -d "$APP" ]; then
  echo "ERROR: app bundle directory not found: $APP" >&2
  exit 1
fi

if [ ! -f "$ENTITLEMENTS" ]; then
  echo "ERROR: entitlements file not found: $ENTITLEMENTS" >&2
  exit 1
fi

if [ ! -x "$APP/Contents/MacOS/SentinelEye" ]; then
  echo "ERROR: missing executable Contents/MacOS/SentinelEye in: $APP" >&2
  exit 1
fi

RES="$APP/Contents/Resources"
FRAMEWORKS="$APP/Contents/Frameworks"

# Sign bundled shared libraries inside Contents/Resources/ and Contents/Frameworks/.
for scan_dir in "$RES" "$FRAMEWORKS"; do
  if [ -d "$scan_dir" ]; then
    while IFS= read -r -d '' lib; do
      codesign --force --options runtime --sign "$IDENTITY" "$lib"
    done < <(find "$scan_dir" -type f \( -name "*.dylib" -o -name "*.so" \) -print0)
  fi
done

# Sign bundled runtime executables with hardened runtime (no DYLD injection entitlement).
# python3.14 also gets the app's entitlements (disable-library-validation, nothing for DYLD): an ad-hoc or self-signed
# identity has no Team ID, so without it library validation refuses every compiled module and the engine cannot start.
for rel in \
  "python/bin/python3.14" \
  "bin/go2rtc" \
  "bin/ffmpeg" \
  "bin/ffprobe"; do
  target="$RES/$rel"
  if [ ! -f "$target" ]; then
    echo "ERROR: required bundled executable not found: $target" >&2
    exit 1
  fi
  if [ "$rel" = "python/bin/python3.14" ]; then
    codesign --force --options runtime --entitlements "$ENTITLEMENTS" --sign "$IDENTITY" "$target"
  else
    codesign --force --options runtime --sign "$IDENTITY" "$target"
  fi
done

# Sign the main app bundle with SentinelEye.entitlements and hardened runtime.
codesign --force --options runtime --entitlements "$ENTITLEMENTS" --sign "$IDENTITY" "$APP"

# Verify signature integrity strictly.
codesign --verify --deep --strict "$APP"

echo "Signed and verified: $APP"
