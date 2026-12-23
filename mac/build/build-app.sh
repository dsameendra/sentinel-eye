#!/bin/bash
# Builds mac/build/out/SentinelEye.app: the Release app with its engine inside (CPython, backend, ffmpeg, go2rtc),
# ad-hoc signed. Rerunnable; downloads, the ffmpeg build and Python wheels are cached under mac/build/out/.
# Never uses a signing identity or release credentials.
#
# Usage: mac/build/build-app.sh [--ffmpeg-sha-only]
#   --ffmpeg-sha-only  build ffmpeg without the GPG check (SHA-256 pin only), for a Mac without gpg. Local use only.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/../.." && pwd)

BUNDLE_ARGS=(--skip-app-binary)
for arg in "$@"; do
  case "$arg" in
    --ffmpeg-sha-only) BUNDLE_ARGS+=(--ffmpeg-sha-only) ;;
    *)
      echo "Usage: $0 [--ffmpeg-sha-only]" >&2
      exit 2
      ;;
  esac
done

OUT="$HERE/out"
APP="$OUT/SentinelEye.app"
DERIVED="$REPO/.dd/app"
BUILT="$DERIVED/Build/Products/Release/SentinelEye.app"
mkdir -p "$OUT"

echo "== 1/4 app (xcodegen, Release xcodebuild; log: $OUT/xcodebuild.log)"
xcodegen generate --spec "$REPO/mac/project.yml"
rm -rf "$BUILT"
xcodebuild build -project "$REPO/mac/SentinelEye.xcodeproj" -scheme SentinelEye -configuration Release \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath "$DERIVED" \
  CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO > "$OUT/xcodebuild.log" 2>&1 || {
  grep -E "error:|BUILD FAILED" "$OUT/xcodebuild.log" | head -20 >&2
  exit 1
}

echo "== 2/4 engine (Python, backend, ffmpeg, go2rtc)"
BUILD_DIR="$OUT" "$HERE/build-bundle.sh" "${BUNDLE_ARGS[@]}"
# The staged bundle has no executable, Info.plist or asset catalogue yet: take all of them from the Xcode product.
ditto "$BUILT/Contents" "$APP/Contents"

echo "== 3/4 ad-hoc signature"
"$HERE/sign.sh" "$APP" --identity -

echo "== 4/4 bundle checks"
# The signature decides whether the bundled Python may load its compiled modules, so prove it on the signed copy.
env -i HOME="$OUT" PATH=/usr/bin:/bin "$APP/Contents/Resources/python/bin/python3.14" -I -B -c \
  'import av, httptools, numpy, pydantic_core, uvloop, watchfiles, websockets, yaml; from Crypto.Cipher import AES'
codesign --verify --deep --strict "$APP"
# One failure is known and tolerated in a local build: the pinned PyAV wheel carries GPL libx264/libx265
# (docs/mac/DECISIONS.md D-05; build-pyav.sh is not wired into build-bundle.sh yet). Anything else is fatal.
if ! "$HERE/verify-bundle.sh" "$APP" > "$OUT/verify.log" 2>&1; then
  cat "$OUT/verify.log"
  # Both lines must be there: a verifier that died without printing a FAIL line must not count as the known failure.
  grep '^FAIL: forbidden GPL codec artifact' "$OUT/verify.log" > /dev/null &&
    grep -x 'Bundle verification failed with 1 error(s).' "$OUT/verify.log" > /dev/null || exit 1
  echo "WARNING: this app contains GPL libx264/libx265 (PyAV wheel). Run it locally; do not distribute it."
else
  cat "$OUT/verify.log"
fi
echo "Built: $APP"
