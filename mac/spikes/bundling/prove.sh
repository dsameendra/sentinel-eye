#!/bin/bash
# Relocation + clean-environment proof for build/SentinelSpike.app. Usage: prove.sh [path-to-app]
# Copies the app to a random path containing spaces, launches it under `env -i` (no Homebrew, no venv, bare PATH),
# curls it, kills it, then verifies the signature again and scans every Mach-O for forbidden install names.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
SRC=${1:-${BUILD_DIR:-$HERE/build}/SentinelSpike.app}
ROOT_TMP=${TMPDIR:-/tmp}/sentinel-spike-$RANDOM; D="$ROOT_TMP/x y"; mkdir -p "$D"; cp -R "$SRC" "$D/"; R="$D/SentinelSpike.app"
DATA=$(mktemp -d "$ROOT_TMP/data.XXXX"); PORT=8091
echo "# relocated copy: $R"
( env -i HOME="$HOME" PATH=/usr/bin:/bin SENTINEL_DATA="$DATA" SENTINEL_VERSION=spike SENTINEL_PORT=$PORT \
    SENTINEL_API_PORT=19840 SENTINEL_RTSP_PORT=18554 SENTINEL_WEBRTC_PORT=18555 \
    "$R/Contents/MacOS/SentinelSpike" > "$ROOT_TMP/run.log" 2>&1 & echo $! > "$ROOT_TMP/pid" )
for i in $(seq 1 60); do curl -s -m 2 -o /dev/null "http://127.0.0.1:$PORT/api/status" && break; sleep 1; done
echo "# ready after ~${i}s"
echo '$ curl http://127.0.0.1:8091/api/status'; curl -s -m 5 -w "\nHTTP %{http_code}\n" "http://127.0.0.1:$PORT/api/status" | cut -c1-120
echo '$ curl http://127.0.0.1:8091/'; curl -s -m 5 -o /dev/null -w "HTTP %{http_code} %{content_type} %{size_download} bytes\n" "http://127.0.0.1:$PORT/"
echo "# children"; ps -axo pid,ppid,comm | grep "$ROOT_TMP" | grep -v grep | sed "s|$ROOT_TMP|…|"
kill "$(cat "$ROOT_TMP/pid")"; sleep 1
echo '$ codesign --verify --deep --strict (after launch)'; codesign --verify --deep --strict --verbose=2 "$R" && echo "verify OK"
echo "# new files written into the bundle during the run: $(find "$R" -newer "$ROOT_TMP/pid" -type f | wc -l | tr -d ' ')"
echo '# otool -L scan of every Mach-O'
total=0; bad=0; : > "$ROOT_TMP/deps"
while IFS= read -r f; do
  total=$((total+1))
  otool -L "$f" 2>/dev/null | sed -n 's/^[[:space:]]\(.*\) (compat.*/\1/p' >> "$ROOT_TMP/deps"
done < <(find "$R" -type f -exec sh -c 'file -b "$1" | grep -q Mach-O && echo "$1"' _ {} \;)
bad=$(grep -cE "/opt/homebrew|/usr/local|/Library/Frameworks/Python|\.venv|/Users/" "$ROOT_TMP/deps")
echo "Mach-O scanned: $total  dependency edges: $(wc -l < "$ROOT_TMP/deps" | tr -d ' ')  forbidden references (/opt/homebrew, /usr/local, Python.framework, .venv, /Users): $bad"
echo "# dependency prefixes that are not @loader_path/@rpath/@executable_path (unique):"
grep -vE "^(@loader_path|@rpath|@executable_path)" "$ROOT_TMP/deps" | sort -u
echo "# app size"; du -sh "$R"
rm -rf "$ROOT_TMP"
