#!/bin/bash
# Builds build/SentinelSpike.app: bundled CPython + pinned requirements + backend + ffmpeg/ffprobe (LGPL) + go2rtc,
# signed ad-hoc inside-out. Downloads are cached in build/cache and verified against pins.env.
# Usage: mac/spikes/bundling/build.sh [--no-entitlements]   (default signs with entitlements.plist)
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/../../.." && pwd)
. "$HERE/pins.env"
# Build outside iCloud-synced folders (~/Documents): File Provider adds xattrs to the bundle root that codesign rejects.
B="${BUILD_DIR:-$HERE/build}"; CACHE="$B/cache"; APP="$B/SentinelSpike.app"; RES="$APP/Contents/Resources"
ENT=(--entitlements "$HERE/entitlements.plist"); [ "${1:-}" = "--no-entitlements" ] && ENT=()
mkdir -p "$CACHE"

fetch() { # url file sha256
  [ -f "$CACHE/$2" ] || curl -fsSL "$1" -o "$CACHE/$2"
  [ "$(shasum -a 256 "$CACHE/$2" | cut -d' ' -f1)" = "$3" ] || { echo "SHA-256 mismatch: $2" >&2; rm -f "$CACHE/$2"; exit 1; }
}
fetch "$PBS_URL" "$PBS_FILE" "$PBS_SHA256"
fetch "$GO2RTC_URL" "$GO2RTC_FILE" "$GO2RTC_SHA256"
fetch "$FFMPEG_URL" "$FFMPEG_FILE" "$FFMPEG_SHA256"
[ -x "$B/ffmpeg/bin/ffmpeg" ] || "$HERE/build-ffmpeg.sh" "$CACHE/$FFMPEG_FILE" "$B/ffmpeg"

rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS" "$RES/bin"
cp "$HERE/Info.plist" "$APP/Contents/Info.plist"
swiftc -O "$HERE/launcher.swift" -o "$APP/Contents/MacOS/SentinelSpike" -target arm64-apple-macos26.0

# Python: extract, install pinned requirements (binary wheels only, so a missing cp314/arm64 wheel fails loudly)
tar -xzf "$CACHE/$PBS_FILE" -C "$RES"
PY="$RES/python/bin/python3.14"
sed '/^#/d;/^$/d' "$REPO/requirements.txt" > "$B/requirements.pinned.txt"   # drops the commented AI-enhancer block
"$PY" -I -m pip install --disable-pip-version-check --no-cache-dir --only-binary=:all: --no-compile \
  -r "$B/requirements.pinned.txt" > "$B/pip.log" 2>&1
rm -f "$RES"/python/bin/{uvicorn,watchfiles,websockets,dotenv,fastapi,f2py,numpy-config} # pip scripts: absolute shebangs
rm -rf "$RES/python/lib/python3.14/test" "$RES/python/share" "$RES/python/include" "$RES/python/lib/pkgconfig"
# Tcl/Tk and idle are not used by a headless backend (about 15 MB)
rm -rf "$RES"/python/lib/{tcl*,tk*,itcl*,thread*,libtcl*,libtk*} "$RES"/python/lib/python3.14/{tkinter,idlelib,turtledemo} \
       "$RES"/python/lib/python3.14/lib-dynload/_tkinter*

# Backend: only tracked files, so data/, .env, .git and footage can never be copied in
( cd "$REPO" && git ls-files -z app web | xargs -0 -I{} sh -c 'mkdir -p "$1/$(dirname "$2")" && cp "$2" "$1/$2"' _ "$RES" {} )
cp "$B/ffmpeg/bin/ffmpeg" "$B/ffmpeg/bin/ffprobe" "$RES/bin/"
unzip -qo "$CACHE/$GO2RTC_FILE" -d "$RES/bin" go2rtc
chmod +x "$RES/bin/"*
"$PY" -I -m compileall -q --invalidation-mode unchecked-hash "$RES/python/lib/python3.14" "$RES/app" > /dev/null || true   # unchecked-hash pycs stay valid when the .app is copied (cp/DMG change mtimes), so nothing is rewritten

xattr -cr "$APP"   # signing refuses resource forks / quarantine / provenance attributes
# Sign every Mach-O inside-out (deepest first), then the bundle
find "$APP" -type f -not -path "*/Contents/MacOS/*" | while read -r f; do
  case "$(file -b "$f")" in *Mach-O*) echo "$f" ;; esac
done > "$B/macho.list"
awk '{print length($0) " " $0}' "$B/macho.list" | sort -rn | cut -d' ' -f2- | while read -r f; do
  codesign --force --sign - --options runtime --timestamp=none ${ENT[@]+"${ENT[@]}"} "$f"
done
codesign --force --sign - --options runtime --timestamp=none ${ENT[@]+"${ENT[@]}"} "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"
echo "Mach-O files signed: $(wc -l < "$B/macho.list")"
