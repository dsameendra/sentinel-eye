#!/usr/bin/env bash
# Fail (exit 1) unless every path listed in ci-required.txt is a regular file inside the checkout. Run first in the
# macos CI job so the hashFiles-guarded steps cannot silently skip. Entries are exact repo-relative paths: no "..",
# no leading "/", no "//"; a symlink is accepted only if it resolves to a regular file inside the repo root.
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
list="$(cd "$(dirname "$0")" && pwd)/ci-required.txt"
real_root="$(realpath "$root")"
bad=0
count=0
while IFS= read -r line || [ -n "$line" ]; do
  line="${line#"${line%%[![:space:]]*}"}"; line="${line%"${line##*[![:space:]]}"}"
  case "$line" in ''|'#'*) continue ;; esac
  count=$((count + 1))
  case "$line" in
    /*|*//*|..|../*|*/..|*/../*) echo "$line (not a plain repo-relative path)" >&2; bad=1; continue ;;
  esac
  if [ ! -f "$root/$line" ]; then
    echo "$line (missing or not a regular file)" >&2; bad=1; continue
  fi
  resolved="$(realpath "$root/$line")"
  case "$resolved" in
    "$real_root"/*) ;;
    *) echo "$line (resolves outside the repo)" >&2; bad=1 ;;
  esac
done < "$list"
if [ "$count" -eq 0 ]; then
  echo "no required paths listed in $list" >&2
  exit 1
fi
exit "$bad"
