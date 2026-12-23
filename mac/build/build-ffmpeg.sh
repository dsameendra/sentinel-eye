#!/bin/bash
# Builds an LGPL-only ffmpeg + ffprobe for arm64 macOS from the pinned source tarball.
# Usage: build-ffmpeg.sh [--sha-only] <tarball> <out-dir> [sig-file]
#
# --sha-only skips the GPG check, for a local, never-published build on a machine without gpg. The SHA-256 pin is
# still enforced. Without the flag the build fails closed, as every release build must (AC-905).
#
# Verifies BOTH (inside a private 0700 work directory to prevent TOCTOU races):
#   1. Tarball SHA-256 against FFMPEG_SHA256 from mac/build/pins.env.
#   2. Detached GPG signature (<sig-file>, default <tarball>.asc) against FFMPEG_GPG_FINGERPRINT
#      using an isolated GNUPGHOME and separate --status-file.
#
# Runs configure/make/install under `env -i` with a bare PATH and HOME=$WORK so external
# package managers and user configs cannot leak in. --disable-autodetect disables all optional
# external libraries; only VideoToolbox and zlib are enabled.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=pins.env
. "$HERE/pins.env"

SHA_ONLY=0
if [ "${1:-}" = "--sha-only" ]; then
  SHA_ONLY=1
  shift
fi

if [ $# -lt 2 ] || [ $# -gt 3 ]; then
  echo "Usage: $0 [--sha-only] <tarball> <out-dir> [sig-file]" >&2
  exit 2
fi

TAR_SRC=$1
OUT=$2
SIG_SRC=${3:-"${TAR_SRC}.asc"}

if [ ! -f "$TAR_SRC" ]; then
  echo "Missing ffmpeg tarball: $TAR_SRC" >&2
  exit 1
fi

if [ "$SHA_ONLY" -eq 0 ] && [ ! -f "$SIG_SRC" ]; then
  echo "Missing ffmpeg GPG signature file: $SIG_SRC" >&2
  exit 1
fi

if [ "$SHA_ONLY" -eq 0 ] && ! command -v gpg >/dev/null 2>&1; then
  echo "gpg is required to verify $SIG_SRC against $FFMPEG_GPG_FINGERPRINT" >&2
  exit 1
fi

# Canonicalise output directory before changing directory into $WORK.
mkdir -p "$OUT"
OUT=$(cd "$OUT" && pwd)

umask 077
WORK=$(mktemp -d "${TMPDIR:-/tmp}/ffbuild.XXXXXX")
chmod 700 "$WORK"
trap 'rm -rf "$WORK"' EXIT

# Copy inputs into the private work dir first so hash, GPG verification, and extraction
# all operate on the exact same immutable local copies (no TOCTOU).
TAR="$WORK/ffmpeg.tar.xz"
SIG="$WORK/ffmpeg.tar.xz.asc"
cp "$TAR_SRC" "$TAR"
if [ "$SHA_ONLY" -eq 0 ]; then cp "$SIG_SRC" "$SIG"; fi

# 1. Verify tarball SHA-256 against pins.env.
GOT_SHA=$(shasum -a 256 "$TAR" | cut -d' ' -f1)
if [ "$GOT_SHA" != "$FFMPEG_SHA256" ]; then
  echo "SHA-256 mismatch for $TAR_SRC: expected $FFMPEG_SHA256, got $GOT_SHA" >&2
  exit 1
fi

if [ "$SHA_ONLY" -eq 1 ]; then
  echo "WARNING: GPG signature of the ffmpeg tarball NOT verified (--sha-only). Local use only: do not publish." >&2
else

# 2. Verify detached GPG signature against FFMPEG_GPG_FINGERPRINT in an isolated GNUPGHOME.
GPG_HOME="$WORK/gnupg"
mkdir -m 700 "$GPG_HOME"
GPG_STATUS="$WORK/gpg.status"
GPG_STDERR="$WORK/gpg.stderr"

# Seed the isolated keyring with ONLY the pinned key fingerprint.
# Prefer an explicit FFMPEG_GPG_KEYRING file or checked-in key if present; otherwise export
# only the pinned fingerprint from the caller's keyring.
if [ -n "${FFMPEG_GPG_KEYRING:-}" ] && [ -f "$FFMPEG_GPG_KEYRING" ]; then
  gpg --batch --no-tty --homedir "$GPG_HOME" --import "$FFMPEG_GPG_KEYRING" >/dev/null 2>"$GPG_STDERR" || {
    echo "Failed to import FFMPEG_GPG_KEYRING: $FFMPEG_GPG_KEYRING" >&2
    cat "$GPG_STDERR" >&2
    exit 1
  }
elif [ -f "$HERE/ffmpeg-release.asc" ]; then
  gpg --batch --no-tty --homedir "$GPG_HOME" --import "$HERE/ffmpeg-release.asc" >/dev/null 2>"$GPG_STDERR" || {
    echo "Failed to import $HERE/ffmpeg-release.asc" >&2
    cat "$GPG_STDERR" >&2
    exit 1
  }
else
  if ! gpg --batch --no-tty --export "$FFMPEG_GPG_FINGERPRINT" > "$WORK/ffmpeg-pub.gpg" 2>"$GPG_STDERR" || [ ! -s "$WORK/ffmpeg-pub.gpg" ]; then
    echo "Pinned FFmpeg GPG key $FFMPEG_GPG_FINGERPRINT not found in keyring." >&2
    echo "Import the official FFmpeg release key or set FFMPEG_GPG_KEYRING." >&2
    exit 1
  fi
  gpg --batch --no-tty --homedir "$GPG_HOME" --import "$WORK/ffmpeg-pub.gpg" >/dev/null 2>"$GPG_STDERR" || {
    echo "Failed to import exported key $FFMPEG_GPG_FINGERPRINT into isolated keyring" >&2
    cat "$GPG_STDERR" >&2
    exit 1
  }
fi

if ! gpg --batch --no-tty --homedir "$GPG_HOME" --status-file "$GPG_STATUS" --verify "$SIG" "$TAR" >/dev/null 2>"$GPG_STDERR"; then
  echo "GPG signature verification failed for $TAR_SRC" >&2
  cat "$GPG_STDERR" >&2
  exit 1
fi

# Strict VALIDSIG field check (never merge stderr into status-file, no unanchored .*):
# [GNUPG:] VALIDSIG <fpr> <date> <sig-ts> <exp-ts> <sig-ver> <res> <pk-algo> <hash-algo> <sig-class> [<primary-fpr>]
VALIDSIG_RE="^\[GNUPG:\] VALIDSIG (${FFMPEG_GPG_FINGERPRINT} [0-9-]+ [0-9]+ [0-9]+ [0-9]+ [0-9]+ [0-9]+ [0-9]+ [0-9]+( [0-9A-F]{40})?|[0-9A-F]{40} [0-9-]+ [0-9]+ [0-9]+ [0-9]+ [0-9]+ [0-9]+ [0-9]+ [0-9]+ ${FFMPEG_GPG_FINGERPRINT})$"
if ! grep -E "$VALIDSIG_RE" "$GPG_STATUS" >/dev/null; then
  echo "GPG VALIDSIG did not match pinned FFMPEG_GPG_FINGERPRINT ($FFMPEG_GPG_FINGERPRINT)" >&2
  cat "$GPG_STATUS" >&2
  exit 1
fi

fi

SRC_DIR="$WORK/src"
mkdir -p "$SRC_DIR"
tar -xJf "$TAR" -C "$SRC_DIR" --strip-components=1
cd "$SRC_DIR"

DEV_DIR=$(xcode-select -p)
env -i HOME="$WORK" PATH=/usr/bin:/bin:/usr/sbin:/sbin DEVELOPER_DIR="$DEV_DIR" ./configure \
  --prefix="$OUT" --arch=arm64 --cc=clang \
  --disable-gpl --disable-nonfree --disable-version3 --disable-autodetect \
  --enable-videotoolbox --enable-zlib \
  --disable-doc --disable-ffplay --disable-debug --disable-shared --enable-static \
  --extra-cflags="-mmacosx-version-min=26.0" \
  --extra-ldflags="-mmacosx-version-min=26.0" > "$OUT/configure.log" 2>&1

env -i HOME="$WORK" PATH=/usr/bin:/bin:/usr/sbin:/sbin DEVELOPER_DIR="$DEV_DIR" \
  make -j"$(sysctl -n hw.ncpu)" > "$OUT/make.log" 2>&1

env -i HOME="$WORK" PATH=/usr/bin:/bin:/usr/sbin:/sbin DEVELOPER_DIR="$DEV_DIR" \
  make install > "$OUT/install.log" 2>&1

"$OUT/bin/ffmpeg" -hide_banner -version > "$OUT/configuration.txt"
