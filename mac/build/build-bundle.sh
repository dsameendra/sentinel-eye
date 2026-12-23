#!/bin/bash
# Builds SentinelEye.app bundle resources: bundled CPython + pinned requirements + tracked backend
# + LGPL ffmpeg/ffprobe + go2rtc + launcher scripts + pins.env + hash-based pycs.
# Downloads are cached under $BUILD_DIR/cache and verified against mac/build/pins.env.
#
# Usage: mac/build/build-bundle.sh [--skip-app-binary] [--ffmpeg-sha-only]
# --ffmpeg-sha-only is passed to build-ffmpeg.sh as --sha-only (no GPG check; local builds only).
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/../.." && pwd)
# shellcheck source=pins.env
. "$HERE/pins.env"

SKIP_APP_BINARY=0
FFMPEG_SHA_ONLY=0
for arg in "$@"; do
  case "$arg" in
    --skip-app-binary)
      SKIP_APP_BINARY=1
      ;;
    --ffmpeg-sha-only)
      FFMPEG_SHA_ONLY=1
      ;;
    *)
      echo "Unknown option: $arg" >&2
      echo "Usage: $0 [--skip-app-binary] [--ffmpeg-sha-only]" >&2
      exit 2
      ;;
  esac
done

B="${BUILD_DIR:-$HERE/out}"
CACHE="$B/cache"
APP="$B/SentinelEye.app"
RES="$APP/Contents/Resources"

mkdir -p "$CACHE"

fetch() { # url file sha256
  local url=$1 file=$2 want=$3
  local dest="$CACHE/$file"
  local part="${dest}.part"
  if [ ! -f "$dest" ]; then
    rm -f "$part"
    curl -fsSL "$url" -o "$part"
    local got_part
    got_part=$(shasum -a 256 "$part" | cut -d' ' -f1)
    if [ "$got_part" != "$want" ]; then
      echo "SHA-256 mismatch: $file (expected $want, got $got_part)" >&2
      rm -f "$part"
      exit 1
    fi
    mv -f "$part" "$dest"
  else
    local got
    got=$(shasum -a 256 "$dest" | cut -d' ' -f1)
    if [ "$got" != "$want" ]; then
      echo "SHA-256 mismatch: $file (expected $want, got $got)" >&2
      rm -f "$dest"
      exit 1
    fi
  fi
}

fetch "$PYTHON_URL" "$PYTHON_FILE" "$PYTHON_SHA256"
fetch "$GO2RTC_URL" "$GO2RTC_FILE" "$GO2RTC_SHA256"
fetch "$FFMPEG_URL" "$FFMPEG_FILE" "$FFMPEG_SHA256"

# Atomic download of detached FFmpeg GPG signature.
if [ "$FFMPEG_SHA_ONLY" -eq 0 ] && [ ! -f "$CACHE/${FFMPEG_FILE}.asc" ]; then
  ASC_PART="$CACHE/${FFMPEG_FILE}.asc.part"
  rm -f "$ASC_PART"
  curl -fsSL "$FFMPEG_ASC_URL" -o "$ASC_PART"
  mv -f "$ASC_PART" "$CACHE/${FFMPEG_FILE}.asc"
fi

# Reuse cached LGPL ffmpeg build only when both binaries exist and stamp matches pinned SHA + GPG fpr.
# A --ffmpeg-sha-only build is stamped differently, so a later build without the flag rebuilds and verifies.
FFMPEG_STAMP_WANT="${FFMPEG_SHA256}:${FFMPEG_GPG_FINGERPRINT}"
FFMPEG_STAMP_SHA_ONLY="${FFMPEG_SHA256}:sha-only"
FFMPEG_STAMP_FILE="$B/ffmpeg/.stamp"
FFMPEG_STAMP_GOT=$(cat "$FFMPEG_STAMP_FILE" 2>/dev/null || true)
if [ ! -x "$B/ffmpeg/bin/ffmpeg" ] || [ ! -x "$B/ffmpeg/bin/ffprobe" ] \
   || { [ "$FFMPEG_STAMP_GOT" != "$FFMPEG_STAMP_WANT" ] \
        && { [ "$FFMPEG_SHA_ONLY" -eq 0 ] || [ "$FFMPEG_STAMP_GOT" != "$FFMPEG_STAMP_SHA_ONLY" ]; }; }; then
  rm -rf "$B/ffmpeg"
  if [ "$FFMPEG_SHA_ONLY" -eq 1 ]; then
    "$HERE/build-ffmpeg.sh" --sha-only "$CACHE/$FFMPEG_FILE" "$B/ffmpeg"
    printf '%s\n' "$FFMPEG_STAMP_SHA_ONLY" > "$FFMPEG_STAMP_FILE"
  else
    "$HERE/build-ffmpeg.sh" "$CACHE/$FFMPEG_FILE" "$B/ffmpeg" "$CACHE/${FFMPEG_FILE}.asc"
    printf '%s\n' "$FFMPEG_STAMP_WANT" > "$FFMPEG_STAMP_FILE"
  fi
fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$RES/bin"

if [ "$SKIP_APP_BINARY" -eq 0 ] && [ -n "${SENTINEL_APP_EXEC:-}" ]; then
  cp "$SENTINEL_APP_EXEC" "$APP/Contents/MacOS/SentinelEye"
  chmod +x "$APP/Contents/MacOS/SentinelEye"
fi

# Python: extract and install pinned requirements (isolated pip, binary wheels only).
tar -xzf "$CACHE/$PYTHON_FILE" -C "$RES"
PY_MINOR=$(printf '%s' "$PYTHON_VERSION" | cut -d. -f1,2)
PY="$RES/python/bin/python${PY_MINOR}"

sed '/^#/d;/^$/d' "$REPO/requirements.txt" > "$B/requirements.pinned.txt"
mkdir -p "$B/empty-home"
env -i HOME="$B/empty-home" PATH=/usr/bin:/bin PIP_CONFIG_FILE=/dev/null \
  "$PY" -I -m pip install --isolated --disable-pip-version-check --cache-dir "$CACHE/pip" \
  --only-binary=:all: --no-compile \
  -r "$B/requirements.pinned.txt" > "$B/pip.log" 2>&1

# Remove pip-generated console scripts with absolute shebangs.
rm -f "$RES"/python/bin/{uvicorn,watchfiles,websockets,dotenv,fastapi,f2py,numpy-config,idna,pyav}
rm -rf "$RES/python/lib/python${PY_MINOR}/test" "$RES/python/share" "$RES/python/include" "$RES/python/lib/pkgconfig"
rm -rf "$RES"/python/lib/{tcl*,tk*,itcl*,thread*,libtcl*,libtk*} \
       "$RES/python/lib/python${PY_MINOR}/"{tkinter,idlelib,turtledemo} \
       "$RES/python/lib/python${PY_MINOR}/lib-dynload/_tkinter"*
# numpy ships test fixtures in folders named data/ and pip vendors a CA bundle; verify-bundle.sh refuses both names.
# Neither is used: the app never runs numpy's tests, and pip only ever installs from local files (SPEC 9.3).
find "$RES/python/lib/python${PY_MINOR}/site-packages/numpy" -type d -path '*/tests/data' -prune -exec rm -rf {} +
rm -f "$RES/python/lib/python${PY_MINOR}/site-packages/pip/_vendor/certifi/cacert.pem"

# The PyPI PyAV wheel ships a library with a search path into /tmp, where any local user can plant a file. Nothing in
# it loads through that path (no @rpath dependency); sign.sh signs the edited file again.
for lib in "$RES/python/lib/python${PY_MINOR}/site-packages/av/.dylibs/"*.dylib; do
  if otool -l "$lib" | grep 'path /tmp/vendor/lib ' > /dev/null; then
    install_name_tool -delete_rpath /tmp/vendor/lib "$lib"
  fi
done

# Backend: only git-tracked files so .env, data/, .git, and footage can never enter the bundle.
# Refuse tracked symlinks under app/ or web/ so nothing can escape or shadow files inside the bundle.
while IFS= read -r -d '' rel; do
  if [ -L "$REPO/$rel" ]; then
    echo "Refusing tracked symlink in bundle input: $rel" >&2
    exit 1
  fi
  mkdir -p "$RES/$(dirname "$rel")"
  cp "$REPO/$rel" "$RES/$rel"
done < <(cd "$REPO" && git ls-files -z app web)

# App launcher Python helpers and pins manifest.
cp "$REPO/mac/SentinelEye/Resources/launch.py" \
   "$REPO/mac/SentinelEye/Resources/guardian.py" \
   "$REPO/mac/SentinelEye/Resources/serve.py" \
   "$RES/"
cp "$HERE/pins.env" "$RES/pins.env"

# Bundled LGPL ffmpeg/ffprobe and go2rtc.
cp "$B/ffmpeg/bin/ffmpeg" "$B/ffmpeg/bin/ffprobe" "$RES/bin/"
unzip -qo "$CACHE/$GO2RTC_FILE" -d "$RES/bin" go2rtc
chmod +x "$RES/bin/ffmpeg" "$RES/bin/ffprobe" "$RES/bin/go2rtc"

# Hash-based .pyc files remain valid across copies/DMG mtime changes. Fail loudly on syntax errors.
"$PY" -I -m compileall -q --invalidation-mode unchecked-hash \
  "$RES/python/lib/python${PY_MINOR}" "$RES/app" > /dev/null

echo "Bundle staged at: $APP"
