#!/usr/bin/env bash
set -euo pipefail

# Fails if any Swift source file under <repo_root>/mac/SentinelEye/ references
# URLSession, URLRequest, or WKWebView unless its repo-relative path is listed
# in <repo_root>/mac/build/app_socket_allowlist.txt.
#
# Usage: bash mac/build/check_app_sockets.sh [repo_root]

if [[ $# -ge 1 ]]; then
  ROOT="$(cd "$1" && pwd)"
else
  ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
fi

APP_DIR="$ROOT/mac/SentinelEye"
ALLOWLIST_FILE="$ROOT/mac/build/app_socket_allowlist.txt"
PATTERN='(^|[^[:alnum:]_])(URLSession|URLRequest|WKWebView)([^[:alnum:]_]|$)'

ALLOWED=()
if [[ -f "$ALLOWLIST_FILE" ]]; then
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    # Trim leading/trailing whitespace
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    if [[ -z "$line" || "$line" == \#* ]]; then
      continue
    fi
    ALLOWED+=("$line")
  done < "$ALLOWLIST_FILE"
fi

is_allowed() {
  local target="$1"
  local entry
  for entry in "${ALLOWED[@]+"${ALLOWED[@]}"}"; do
    if [[ "$entry" == "$target" ]]; then
      return 0
    fi
  done
  return 1
}

FAILED=0

if [[ -d "$APP_DIR" ]]; then
  while IFS= read -r -d '' file; do
    rel="${file#"$ROOT/"}"
    if is_allowed "$rel"; then
      continue
    fi
    if matches="$(grep -En "$PATTERN" "$file")"; then
      echo "check_app_sockets: disallowed networking/webview symbol in $rel:" >&2
      echo "$matches" >&2
      FAILED=1
    fi
  done < <(
    find "$APP_DIR" \
      \( -name '.build' -o -name 'DerivedData' -o -name '*.xcodeproj' \) -prune \
      -o -type f -name '*.swift' -print0
  )
fi

exit "$FAILED"
