#!/usr/bin/env bash
# Runs the XCUITests against tools/mac_ui_stub.py: starts it on free ports, always stops it, and fails when tests were
# skipped, so a missing stub can't look like a pass. Takes over the desktop while it runs. The app under test has its
# own bundle identifier, so an installed Sentinel Eye keeps running. Nothing touches data/, the Keychain or a recorder.
#
# Usage: bash mac/build/ui_tests.sh [SentinelEyeUITests/SignInTests ...]     (default: the whole UI target)
#
# Environment overrides:
#   UI_TESTS_DERIVED   DerivedData path (default: <repo>/.dd/ui)
#   UI_TESTS_RESULT    where to keep the .xcresult bundle (default: discarded with the scratch directory)
#   SENTINEL_PYTHON    Python 3 for the stub (default: python3; standard library only)
set -euo pipefail

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
DERIVED="${UI_TESTS_DERIVED:-$REPO/.dd/ui}"
BUNDLE_ID="com.sentineleye.app.uitests"

SCRATCH="$(mktemp -d "${TMPDIR:-/tmp}/sentinel-ui-tests.XXXXXX")"
STUB_PID=""
cleanup() {
  [ -z "$STUB_PID" ] || { kill "$STUB_PID" 2>/dev/null || true; wait "$STUB_PID" 2>/dev/null || true; }
  rm -rf "$SCRATCH"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

PYTHON="${SENTINEL_PYTHON:-python3}"
SECRET="$("$PYTHON" -c 'import secrets; print(secrets.token_urlsafe(32))')"
SENTINEL_UI_STUB_SECRET="$SECRET" "$PYTHON" "$REPO/tools/mac_ui_stub.py" --ports-file "$SCRATCH/ports" &
STUB_PID=$!
for _ in $(seq 1 100); do
  [ ! -s "$SCRATCH/ports" ] || break
  kill -0 "$STUB_PID" 2>/dev/null || { echo "ui_tests: the stub backend exited" >&2; exit 1; }
  sleep 0.1
done
[ -s "$SCRATCH/ports" ] || { echo "ui_tests: the stub backend didn't start" >&2; exit 1; }

ONLY=()
for name in "${@:-SentinelEyeUITests}"; do ONLY+=("-only-testing:$name"); done
RESULT="${UI_TESTS_RESULT:-$SCRATCH/ui.xcresult}"
rm -rf "$RESULT"

xcodegen generate --spec "$REPO/mac/project.yml"
status=0
# xcodebuild hands TEST_RUNNER_<NAME> to the test process as <NAME>.
TEST_RUNNER_SENTINEL_UI_STUB_PORTS="$(cat "$SCRATCH/ports")" TEST_RUNNER_SENTINEL_UI_STUB_SECRET="$SECRET" \
  xcodebuild test -project "$REPO/mac/SentinelEye.xcodeproj" -scheme SentinelEye \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath "$DERIVED" -resultBundlePath "$RESULT" \
  "${ONLY[@]}" SENTINEL_BUNDLE_ID="$BUNDLE_ID" || status=$?

xcrun xcresulttool get test-results summary --path "$RESULT" | "$PYTHON" -c '
import json, sys
s = json.load(sys.stdin)
passed, failed, skipped = (s.get(k, 0) for k in ("passedTests", "failedTests", "skippedTests"))
print(f"ui_tests: {passed} passed, {failed} failed, {skipped} skipped")
sys.exit(0 if passed and not failed and not skipped else 1)' || status=1
exit "$status"
