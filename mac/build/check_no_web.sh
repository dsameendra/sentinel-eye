#!/usr/bin/env bash
set -euo pipefail

# Fails if any source file under <repo_root>/mac/ imports WebKit or references WKWebView.
# When run on a git repo root with main or origin/main available, also ensures nothing under web/ differs from it,
# except files pinned in <repo_root>/mac/build/web_diff_allowlist.txt: `<git hash-object>  <path>`, so a listed file
# passes only with exactly the reviewed content.
#
# Usage: bash mac/build/check_no_web.sh [repo_root]

if [[ $# -ge 1 ]]; then
  ROOT="$(cd "$1" && pwd)"
else
  ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
fi

MAC_DIR="$ROOT/mac"
PATTERN='(^|[^[:alnum:]_])(import[[:space:]]+WebKit|WKWebView)([^[:alnum:]_]|$)'
FAILED=0

if [[ -d "$MAC_DIR" ]]; then
  while IFS= read -r -d '' file; do
    if grep -En "$PATTERN" "$file"; then
      echo "check_no_web: forbidden WebKit/WKWebView reference in ${file#"$ROOT/"}" >&2
      FAILED=1
    fi
  done < <(
    find "$MAC_DIR" \
      \( -name '.build' -o -name 'DerivedData' -o -name '*.xcodeproj' -o -name 'spikes' \) -prune \
      -o -type f \( -name '*.swift' -o -name '*.m' -o -name '*.mm' -o -name '*.h' \) -print0
  )
fi

if [[ -d "$ROOT/.git" || -f "$ROOT/.git" ]]; then
  BASE_REF=""
  if git -C "$ROOT" rev-parse --verify --quiet main >/dev/null 2>&1; then
    BASE_REF="main"
  elif git -C "$ROOT" rev-parse --verify --quiet origin/main >/dev/null 2>&1; then
    BASE_REF="origin/main"
  fi

  if [[ -n "$BASE_REF" ]]; then
    WEB_DIFF="$(git -C "$ROOT" diff --name-only "$BASE_REF" -- web/ || true)"
    ALLOWLIST_FILE="$ROOT/mac/build/web_diff_allowlist.txt"
    if [[ -n "$WEB_DIFF" && -f "$ALLOWLIST_FILE" ]]; then
      # An entry is a whole line, "<hash>  <path>": trim each line and drop blanks and comments. A changed, deleted or
      # unlisted file has no matching entry and stays in the diff.
      ALLOWED="$(sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e '/^$/d' -e '/^#/d' "$ALLOWLIST_FILE")"
      UNAPPROVED=""
      while IFS= read -r path; do
        HASH="$(git -C "$ROOT" hash-object -- "$path" 2>/dev/null || true)"
        if [[ -z "$HASH" ]] || ! grep -Fxq -- "$HASH  $path" <<<"$ALLOWED"; then
          UNAPPROVED+="$path"$'\n'
        fi
      done <<<"$WEB_DIFF"
      WEB_DIFF="${UNAPPROVED%$'\n'}"
    fi
    if [[ -n "$WEB_DIFF" ]]; then
      echo "check_no_web: unexpected changes under web/ relative to $BASE_REF:" >&2
      echo "$WEB_DIFF" >&2
      FAILED=1
    fi
  else
    echo "check_no_web: skipping web/ diff check (neither main nor origin/main ref found)"
  fi
fi

exit "$FAILED"
