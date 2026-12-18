#!/bin/bash
# Fetch go2rtc for the macOS test rigs and CI (docs/mac/PLAN.md U-02). Same pin as run.sh (go2rtc v1.9.14,
# go2rtc_mac_arm64.zip); a hash mismatch installs nothing and leaves no temp file behind.
#   GO2RTC_URL     default: the v1.9.14 release zip (file:// works, for offline tests)
#   GO2RTC_SHA256  default: the run.sh pin for that zip
#   GO2RTC_DEST    default: <repo>/bin
set -u
GO2RTC_VERSION="v1.9.14"
GO2RTC_URL="${GO2RTC_URL:-https://github.com/AlexxIT/go2rtc/releases/download/$GO2RTC_VERSION/go2rtc_mac_arm64.zip}"
GO2RTC_SHA256="${GO2RTC_SHA256:-919b78adc759d6b3883d1e1b2ac915ac0985bb903ff1897b4d228527bd64690c}"
GO2RTC_DEST="${GO2RTC_DEST:-$(cd "$(dirname "$0")/.." && pwd)/bin}"

work=$(mktemp -d "${TMPDIR:-/tmp}/fetch-go2rtc.XXXXXX") || exit 1
trap 'rm -rf "$work"' EXIT
die() { echo "fetch_go2rtc: $*" >&2; exit 1; }

curl -fsSL "$GO2RTC_URL" -o "$work/go2rtc.zip" || die "download failed: $GO2RTC_URL"
got=$(shasum -a 256 "$work/go2rtc.zip" | awk '{print $1}')
[ "$got" = "$GO2RTC_SHA256" ] || die "SHA-256 mismatch: expected $GO2RTC_SHA256, got $got. Not installing it."
unzip -q -o "$work/go2rtc.zip" -d "$work/x" || die "unzip failed"
[ -f "$work/x/go2rtc" ] || die "the archive has no go2rtc binary"
mkdir -p "$GO2RTC_DEST" || exit 1
mv "$work/x/go2rtc" "$GO2RTC_DEST/go2rtc" || exit 1
chmod +x "$GO2RTC_DEST/go2rtc"
xattr -d com.apple.quarantine "$GO2RTC_DEST/go2rtc" 2>/dev/null || true
echo "go2rtc $GO2RTC_VERSION installed to $GO2RTC_DEST/go2rtc"
