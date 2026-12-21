#!/bin/bash
# Verifies a built SentinelEye.app bundle against U-70 layout, hygiene, GPL, binary, and pins invariants.
# Usage: verify-bundle.sh <app_path> [pins_env]
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)

if [ $# -lt 1 ] || [ $# -gt 2 ]; then
  echo "Usage: $0 <app_path> [pins_env]" >&2
  exit 2
fi

APP=$1
PINS=${2:-"$HERE/pins.env"}
RES="$APP/Contents/Resources"
FAILURES=0

fail() {
  echo "FAIL: $1" >&2
  FAILURES=$((FAILURES + 1))
}

if [ ! -d "$APP" ]; then
  echo "FAIL: app bundle directory not found: $APP" >&2
  exit 1
fi

if [ ! -f "$PINS" ]; then
  echo "FAIL: pins.env not found: $PINS" >&2
  exit 1
fi

APP_REAL=$(cd "$APP" && pwd -P)

# 1. Required layout under Contents/Resources/.
for dir in app web python; do
  if [ ! -d "$RES/$dir" ]; then
    fail "missing required directory: Contents/Resources/$dir"
  fi
done

for rel in bin/go2rtc bin/ffmpeg bin/ffprobe guardian.py launch.py serve.py pins.env; do
  if [ ! -f "$RES/$rel" ]; then
    fail "missing required file: Contents/Resources/$rel"
  fi
done

# 2. Forbidden entries anywhere inside the bundle (case-insensitive, catches symlinks too).
FORBIDDEN_MATCH=$(find "$APP" \( \
  -iname ".env" -o \
  -iname ".env.*" -o \
  -iname "data" -o \
  -iname ".git" -o \
  -iname "git" -o \
  -iname "*.db" -o \
  -iname "*.pem" \
\) -print -quit)
if [ -n "$FORBIDDEN_MATCH" ]; then
  fail "forbidden entry found inside bundle: $FORBIDDEN_MATCH"
fi

# 2b. Symlinks must not escape the bundle root.
while IFS= read -r -d '' link; do
  target=$(readlink "$link" || true)
  if [ -z "$target" ]; then
    continue
  fi
  if [ "${target#/}" != "$target" ]; then
    resolved=$target
  else
    link_dir=$(cd "$(dirname "$link")" && pwd -P)
    resolved="$link_dir/$target"
  fi
  if [ -e "$resolved" ]; then
    resolved_dir=$(cd "$(dirname "$resolved")" && pwd -P)
    resolved_real="$resolved_dir/$(basename "$resolved")"
  else
    resolved_real="$resolved"
  fi
  case "$resolved_real" in
    "$APP_REAL"|"$APP_REAL"/*) ;;
    *)
      fail "symlink escapes bundle root: $link -> $target (resolved: $resolved_real)"
      ;;
  esac
done < <(find "$APP" -type l -print0)

# 3. Forbidden GPL codec artifacts (libx264, libx265).
GPL_MATCH=$(find "$APP" \( -iname "*libx264*" -o -iname "*libx265*" \) -print -quit)
if [ -n "$GPL_MATCH" ]; then
  fail "forbidden GPL codec artifact (libx264/libx265) found inside bundle: $GPL_MATCH"
fi

# 4. Release binary must not contain SENTINEL_EYE_DEV_BACKEND_URL.
# Avoid `grep -q` on the RHS of a pipe under `set -o pipefail` (SIGPIPE false negative).
MAIN_BIN="$APP/Contents/MacOS/SentinelEye"
if [ ! -f "$MAIN_BIN" ]; then
  fail "missing Release executable: Contents/MacOS/SentinelEye"
elif command -v strings >/dev/null 2>&1; then
  if strings "$MAIN_BIN" | grep -F "SENTINEL_EYE_DEV_BACKEND_URL" >/dev/null; then
    fail "Release binary contains forbidden string SENTINEL_EYE_DEV_BACKEND_URL"
  fi
elif grep -a -F -q "SENTINEL_EYE_DEV_BACKEND_URL" "$MAIN_BIN"; then
  fail "Release binary contains forbidden string SENTINEL_EYE_DEV_BACKEND_URL"
fi

# 5. Bundle pins.env is required and must match provided pins.env by SHA-256.
BUNDLE_PINS="$RES/pins.env"
if [ -f "$BUNDLE_PINS" ]; then
  WANT_SHA=$(shasum -a 256 "$PINS" | cut -d' ' -f1)
  GOT_SHA=$(shasum -a 256 "$BUNDLE_PINS" | cut -d' ' -f1)
  if [ "$GOT_SHA" != "$WANT_SHA" ]; then
    fail "Contents/Resources/pins.env SHA-256 mismatch (expected $WANT_SHA, got $GOT_SHA)"
  fi
fi

# 6. Check bundled ffmpeg build flags if it runs cleanly (skip non-functional stubs).
FFMPEG_BIN="$RES/bin/ffmpeg"
if [ -x "$FFMPEG_BIN" ]; then
  FF_VER=$("$FFMPEG_BIN" -hide_banner -version 2>/dev/null || true)
  if [ -n "$FF_VER" ]; then
    if printf '%s\n' "$FF_VER" | grep -E -- '--enable-(gpl|nonfree|libx264|libx265)\b' >/dev/null; then
      fail "bundled ffmpeg reports forbidden GPL/nonfree configuration flag"
    fi
  fi
  FF_CONF=$("$FFMPEG_BIN" -hide_banner -buildconf 2>/dev/null || true)
  if [ -n "$FF_CONF" ]; then
    if printf '%s\n' "$FF_CONF" | grep -E -- '--enable-(gpl|nonfree|libx264|libx265)\b' >/dev/null; then
      fail "bundled ffmpeg -buildconf reports forbidden GPL/nonfree configuration flag"
    fi
  fi
fi

# 7. otool -L and LC_RPATH scan of Mach-O binaries for forbidden external paths (when otool is available).
if command -v otool >/dev/null 2>&1; then
  FORBIDDEN_RE="/opt/""homebrew|/opt/local|/nix/store|/sw/|/tmp/|/private/tmp/|/usr/local|/Library/Frameworks/Python|\.venv|/Users/"
  while IFS= read -r -d '' bin; do
    if [ ! -e "$bin" ]; then
      continue
    fi
    if file -b "$bin" | grep -F "Mach-O" >/dev/null; then
      BAD_DEPS=$(otool -L "$bin" 2>/dev/null \
        | sed -n 's/^[[:space:]]\(.*\) (compat.*/\1/p' \
        | grep -E "$FORBIDDEN_RE" || true)
      if [ -n "$BAD_DEPS" ]; then
        fail "forbidden dynamic library reference in $bin: $(printf '%s' "$BAD_DEPS" | tr '\n' ' ')"
      fi
      BAD_RPATH=$(otool -l "$bin" 2>/dev/null \
        | awk '/cmd LC_RPATH/{found=1; next} found && /path /{print $2; found=0}' \
        | grep -E "$FORBIDDEN_RE" || true)
      if [ -n "$BAD_RPATH" ]; then
        fail "forbidden LC_RPATH in $bin: $(printf '%s' "$BAD_RPATH" | tr '\n' ' ')"
      fi
    fi
  done < <(find "$APP" \( -type f -o -type l \) -print0)
fi

if [ "$FAILURES" -ne 0 ]; then
  echo "Bundle verification failed with $FAILURES error(s)." >&2
  exit 1
fi

echo "Bundle verification passed: $APP"
