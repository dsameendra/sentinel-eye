#!/usr/bin/env bash
# Runs the checks a macOS unit must pass and prints one PASS/FAIL line per step.
#
# Usage: bash mac/build/gate.sh <label> [frozen py swift app it release ...]     (default: all but release)
#   frozen  checksums in docs/mac/frozen/        py   compile, node --check and tools/test_*.py
#   swift   SentinelCore package tests           app  lint scripts, app build and SentinelEyeTests
#   it      tools/mac_it_*.py
#   release Release build without any SENTINEL_EYE_DEV* developer override in its binary (AC-814)
#
# Environment overrides:
#   GATE_LOGS         log directory (default: $TMPDIR/sentinel-gate)
#   SENTINEL_PYTHON   Python with requirements-dev.txt (default: this checkout's .venv, else the main checkout's)
set -u

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
[ $# -ge 1 ] || { sed -n '2,13p' "$0" >&2; exit 2; }
LABEL="$1"
shift
STEPS="${*:-frozen py swift app it}"
LOGS="${GATE_LOGS:-${TMPDIR:-/tmp}/sentinel-gate}"
mkdir -p "$LOGS"
cd "$REPO" || exit 2

# A worktree has neither .venv nor bin/ of its own; link the main checkout's (both are never committed).
MAIN="$(cd "$(git rev-parse --git-common-dir)/.." && pwd)"
for shared in .venv bin; do
  if [ ! -e "$shared" ] && [ -e "$MAIN/$shared" ]; then ln -s "$MAIN/$shared" "$shared"; fi
done
export SENTINEL_PYTHON="${SENTINEL_PYTHON:-$REPO/.venv/bin/python3}"

failed=0
step() {
  local name="$1" log="$LOGS/$LABEL-$1.log" started=$SECONDS
  if "run_$name" >"$log" 2>&1; then
    echo "PASS $name ($((SECONDS - started))s)"
  else
    echo "FAIL $name ($((SECONDS - started))s) -> $log"
    grep -E '^(FAILED|BAD)' "$log"
    failed=1
  fi
}

each_script() {
  local rc=0 script one="$LOGS/$LABEL-one.log"
  for script in "$@"; do
    if "$SENTINEL_PYTHON" "$script" >"$one" 2>&1; then
      echo "ok $script"
    else
      echo "FAILED $script"
      tail -25 "$one"
      rc=1
    fi
  done
  return $rc
}

run_frozen() {
  local rc=0 list
  for list in docs/mac/frozen/U-*.md; do
    grep -E '^[0-9a-f]{64}  ' "$list" | shasum -a 256 -c --quiet - || { echo "BAD: $list"; rc=1; }
  done
  return $rc
}

run_py() {
  local rc=0 script scripts=()
  find app tools -name '*.py' -exec python3 -m py_compile {} + || rc=1
  find web -name '*.js' -print0 | xargs -0 -n1 node --check || rc=1
  for script in tools/test_*.py; do
    # Talks to a real recorder.
    [ "$script" = tools/test_m0.py ] || scripts+=("$script")
  done
  each_script "${scripts[@]}" || rc=1
  return $rc
}

run_swift() {
  swift test --package-path mac/SentinelCore --force-resolved-versions
}

run_app() {
  # macOS runs one copy of the app per bundle identifier, so gates in two worktrees would block each other.
  local bundle_id
  bundle_id="com.sentineleye.app.gate.$(printf '%s' "$LABEL" | tr -c 'A-Za-z0-9' '-')"
  bash mac/build/check_no_web.sh && bash mac/build/check_app_sockets.sh && xcodegen generate --spec mac/project.yml &&
    xcodebuild test -project mac/SentinelEye.xcodeproj -scheme SentinelEye -destination 'platform=macOS,arch=arm64' \
      -derivedDataPath "$REPO/.dd" -only-testing:SentinelEyeTests SENTINEL_BUNDLE_ID="$bundle_id" \
      CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO
}

run_it() {
  each_script tools/mac_it_*.py
}

run_release() {
  local binary="$REPO/.dd/Build/Products/Release/SentinelEye.app/Contents/MacOS/SentinelEye" found
  rm -f "$binary"
  xcodegen generate --spec mac/project.yml &&
    xcodebuild build -project mac/SentinelEye.xcodeproj -scheme SentinelEye -configuration Release \
      -destination 'platform=macOS,arch=arm64' -derivedDataPath "$REPO/.dd" \
      CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO || return 1
  found="$(strings - "$binary")" && [ -n "$found" ] || { echo "FAILED: no strings read from $binary"; return 1; }
  case "$found" in
    *SENTINEL_EYE_DEV*) echo "FAILED: the Release binary reads a SENTINEL_EYE_DEV variable"; return 1 ;;
  esac
}

for name in $STEPS; do
  case "$name" in
    frozen | py | swift | app | it | release) step "$name" ;;
    *) echo "gate: unknown step $name" >&2; exit 2 ;;
  esac
done
exit $failed
