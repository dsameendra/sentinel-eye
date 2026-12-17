#!/usr/bin/env bash
# Fail (exit 1) when a path listed in ci-required.txt is missing from the checkout. Run first in the macos CI job.
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
list="$(cd "$(dirname "$0")" && pwd)/ci-required.txt"
missing=0
while IFS= read -r line || [ -n "$line" ]; do
  line="${line#"${line%%[![:space:]]*}"}"; line="${line%"${line##*[![:space:]]}"}"
  case "$line" in ''|'#'*) continue ;; esac
  if [ ! -e "$root/$line" ]; then
    echo "$line" >&2
    missing=1
  fi
done < "$list"
exit "$missing"
