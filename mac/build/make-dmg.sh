#!/bin/bash
# Builds a compressed DMG from a signed SentinelEye.app, verifies it, and writes its SHA-256 checksum.
# Usage: make-dmg.sh <app_path> [output_dmg]
set -euo pipefail

usage() {
  echo "Usage: $0 <app_path> [output_dmg]" >&2
  exit 2
}

if [ $# -lt 1 ] || [ $# -gt 2 ]; then
  usage
fi

APP="$1"
if [ ! -d "$APP" ]; then
  echo "ERROR: app bundle directory not found: $APP" >&2
  exit 1
fi

MAIN_EXE="$APP/Contents/MacOS/SentinelEye"
INFO_PLIST="$APP/Contents/Info.plist"
if [ ! -x "$MAIN_EXE" ] || [ ! -s "$MAIN_EXE" ]; then
  echo "ERROR: placeholder or incomplete app bundle (missing executable Contents/MacOS/SentinelEye): $APP" >&2
  exit 1
fi
if [ ! -f "$INFO_PLIST" ]; then
  echo "ERROR: placeholder or incomplete app bundle (missing Contents/Info.plist): $APP" >&2
  exit 1
fi

APP_NAME=$(basename "$APP" .app)
if [ $# -eq 2 ]; then
  OUT_DMG="$2"
else
  OUT_DMG="$(dirname "$APP")/${APP_NAME}.dmg"
fi

OUT_DIR=$(dirname "$OUT_DMG")
OUT_BASE=$(basename "$OUT_DMG")
mkdir -p "$OUT_DIR"

STAGE=$(mktemp -d "${TMPDIR:-/tmp}/sentinel-dmg-stage.XXXXXX")
chmod 700 "$STAGE"
WORK_DIR=$(mktemp -d "${OUT_DIR}/.sentinel-dmg-work.XXXXXX")
chmod 700 "$WORK_DIR"
TMP_DMG="${WORK_DIR}/${OUT_BASE}"
TMP_SHA="${WORK_DIR}/${OUT_BASE}.sha256"

cleanup() {
  rm -rf "$STAGE" "$WORK_DIR"
}
trap cleanup EXIT

ditto "$APP" "$STAGE/$(basename "$APP")"
ln -s /Applications "$STAGE/Applications"

hdiutil create -volname "$APP_NAME" -srcfolder "$STAGE" -ov -format UDZO "$TMP_DMG"
hdiutil verify "$TMP_DMG"
(cd "$WORK_DIR" && shasum -a 256 -- "$OUT_BASE") > "$TMP_SHA"

mv -f "$TMP_DMG" "$OUT_DMG"
mv -f "$TMP_SHA" "${OUT_DMG}.sha256"

echo "Created and verified DMG: $OUT_DMG"
echo "Wrote checksum: ${OUT_DMG}.sha256"
