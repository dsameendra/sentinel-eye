#!/bin/bash
# Builds and installs PyAV from the pinned sdist against the bundled LGPL ffmpeg (D-05 (a)).
# Usage: build-pyav.sh <python> <ffmpeg-dir> [sdist-tarball]
#
# Verifies sdist SHA-256 against PYAV_SHA256 from mac/build/pins.env inside a private
# 0700 work directory before invoking pip. Runs pip isolated with --no-binary av and
# scans the installed site-packages to fail if any libx264 or libx265 library appears.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=pins.env
. "$HERE/pins.env"

if [ $# -lt 2 ] || [ $# -gt 3 ]; then
  echo "Usage: $0 <python> <ffmpeg-dir> [sdist-tarball]" >&2
  exit 2
fi

PY=$1
FFMPEG_DIR=$2
SDIST_SRC=${3:-""}

if [ ! -x "$PY" ]; then
  echo "Missing or non-executable Python: $PY" >&2
  exit 1
fi

if [ ! -d "$FFMPEG_DIR/lib/pkgconfig" ]; then
  echo "Missing LGPL ffmpeg pkgconfig dir: $FFMPEG_DIR/lib/pkgconfig" >&2
  exit 1
fi

PY=$(cd "$(dirname "$PY")" && pwd)/$(basename "$PY")
FFMPEG_DIR=$(cd "$FFMPEG_DIR" && pwd)

umask 077
WORK=$(mktemp -d "${TMPDIR:-/tmp}/pyavbuild.XXXXXX")
chmod 700 "$WORK"
trap 'rm -rf "$WORK"' EXIT

mkdir -m 700 "$WORK/home"
SDIST="$WORK/$PYAV_FILE"

if [ -n "$SDIST_SRC" ]; then
  if [ ! -f "$SDIST_SRC" ]; then
    echo "Missing PyAV sdist: $SDIST_SRC" >&2
    exit 1
  fi
  cp "$SDIST_SRC" "$SDIST"
else
  PART="${SDIST}.part"
  rm -f "$PART"
  curl -fsSL "$PYAV_URL" -o "$PART"
  mv -f "$PART" "$SDIST"
fi

# Verify sdist SHA-256 against pins.env before building.
GOT_SHA=$(shasum -a 256 "$SDIST" | cut -d' ' -f1)
if [ "$GOT_SHA" != "$PYAV_SHA256" ]; then
  echo "SHA-256 mismatch for $PYAV_FILE: expected $PYAV_SHA256, got $GOT_SHA" >&2
  exit 1
fi

DEV_DIR=$(xcode-select -p)
PKG_CONFIG_PATH="$FFMPEG_DIR/lib/pkgconfig"

env -i \
  HOME="$WORK/home" \
  PATH=/usr/bin:/bin \
  PIP_CONFIG_FILE=/dev/null \
  DEVELOPER_DIR="$DEV_DIR" \
  PKG_CONFIG_PATH="$PKG_CONFIG_PATH" \
  CFLAGS="-mmacosx-version-min=26.0" \
  LDFLAGS="-mmacosx-version-min=26.0" \
  "$PY" -I -m pip install \
    --isolated \
    --disable-pip-version-check \
    --no-cache-dir \
    --no-deps \
    --no-binary av \
    --no-compile \
    --force-reinstall \
    "$SDIST"

SITE_DIRS=()
while IFS= read -r dir; do
  if [ -n "$dir" ]; then
    SITE_DIRS+=("$dir")
  fi
done < <("$PY" -I -c "
import sysconfig
paths = sysconfig.get_paths()
seen = set()
for key in ('platlib', 'purelib'):
    p = paths.get(key)
    if p and p not in seen:
        seen.add(p)
        print(p)
")

if [ "${#SITE_DIRS[@]}" -eq 0 ]; then
  echo "Failed to resolve site-packages directories from $PY" >&2
  exit 1
fi

SCAN_DIRS=("${SITE_DIRS[@]}" "$FFMPEG_DIR")
BAD_LIBS=$(find "${SCAN_DIRS[@]}" \( -iname '*libx264*' -o -iname '*libx265*' \))
if [ -n "$BAD_LIBS" ]; then
  echo "Forbidden GPL encoder library detected:" >&2
  echo "$BAD_LIBS" >&2
  exit 1
fi

# Defense-in-depth: inspect Mach-O dependencies of installed PyAV extension modules.
for site_dir in "${SITE_DIRS[@]}"; do
  if [ -d "$site_dir/av" ]; then
    while IFS= read -r so_file; do
      if [ -n "$so_file" ]; then
        LINKED_DEPS=$(otool -L "$so_file")
        if printf '%s\n' "$LINKED_DEPS" | grep -iE 'libx264|libx265' >/dev/null; then
          echo "Forbidden GPL encoder linkage in $so_file:" >&2
          printf '%s\n' "$LINKED_DEPS" >&2
          exit 1
        fi
      fi
    done < <(find "$site_dir/av" -type f -name '*.so')
  fi
done
