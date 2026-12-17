#!/bin/bash
# Cross-agent lock for the shared test rig (docs/mac/PLAN.md U-02, M-026): only one tool session may own the
# rig's ports at a time.   tools/rig_lock.sh acquire|release|status
# The lock is a directory ($SENTINEL_RIG_LOCK, default ${TMPDIR:-/tmp}/sentinel-rig.lock) because mkdir is atomic.
# It holds a file `pid` with the CALLER's pid ($PPID: this script exits at once, so its own pid means nothing).
# acquire: 0 taken, 75 (EX_TEMPFAIL) busy. A lock whose pid is dead is taken over. status: 0 held by a live pid.
LOCK="${SENTINEL_RIG_LOCK:-${TMPDIR:-/tmp}/sentinel-rig.lock}"
LOCK="${LOCK%/}"

holder() { cat "$LOCK/pid" 2>/dev/null | tr -d '[:space:]'; }
alive()  { [ -n "$1" ] && kill -0 "$1" 2>/dev/null; }

acquire() {
  local tries pid
  for tries in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
    if mkdir "$LOCK" 2>/dev/null; then
      echo "$PPID" > "$LOCK/pid"
      return 0
    fi
    pid=$(holder)
    if [ -z "$pid" ]; then
      # Another process just made the directory and has not written its pid yet (or a crash left it empty).
      sleep 0.1
      pid=$(holder)
      [ -z "$pid" ] && [ "$tries" -lt 10 ] && continue
    fi
    if alive "$pid"; then
      echo "rig busy: held by pid $pid ($LOCK)" >&2
      return 75
    fi
    # Stale: rename it away first (only one racing taker wins the rename), then remove it and retry the mkdir.
    if mv "$LOCK" "$LOCK.stale.$$" 2>/dev/null; then rm -rf "$LOCK.stale.$$"; fi
  done
  echo "rig lock: could not acquire $LOCK" >&2
  return 75
}

case "$1" in
acquire) acquire; exit $?;;
release) rm -rf "$LOCK"; exit 0;;
status)
  pid=$(holder)
  if alive "$pid"; then echo "held by pid $pid"; exit 0; fi
  echo "free"; exit 1;;
*) echo "usage: $0 acquire|release|status" >&2; exit 2;;
esac
