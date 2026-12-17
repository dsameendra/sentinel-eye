#!/bin/bash
# Builds an LGPL-only ffmpeg + ffprobe for arm64 macOS from the pinned source tarball.
# Usage: build-ffmpeg.sh <tarball> <out-dir>   (out-dir receives bin/ffmpeg, bin/ffprobe, configuration.txt)
# Runs configure under `env -i` with a bare PATH so Homebrew can never leak in; --disable-autodetect turns off
# every optional external library (x264, x265, openssl, iconv, ...) and we then enable only system ones.
set -euo pipefail
TAR=$1 OUT=$2
WORK=$(mktemp -d "${TMPDIR:-/tmp}/ffbuild.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
tar -xJf "$TAR" -C "$WORK" --strip-components=1
mkdir -p "$OUT"
cd "$WORK"
env -i HOME="$HOME" PATH=/usr/bin:/bin:/usr/sbin:/sbin DEVELOPER_DIR="$(xcode-select -p)" ./configure \
  --prefix="$OUT" --arch=arm64 --cc=clang \
  --disable-gpl --disable-nonfree --disable-version3 --disable-autodetect \
  --enable-videotoolbox --enable-zlib \
  --disable-doc --disable-ffplay --disable-debug --disable-shared --enable-static \
  --extra-cflags="-mmacosx-version-min=26.0" --extra-ldflags="-mmacosx-version-min=26.0" > "$OUT/configure.log" 2>&1
env -i HOME="$HOME" PATH=/usr/bin:/bin:/usr/sbin:/sbin DEVELOPER_DIR="$(xcode-select -p)" make -j"$(sysctl -n hw.ncpu)" > "$OUT/make.log" 2>&1
env -i HOME="$HOME" PATH=/usr/bin:/bin:/usr/sbin:/sbin make install > "$OUT/install.log" 2>&1
"$OUT/bin/ffmpeg" -hide_banner -version > "$OUT/configuration.txt"
