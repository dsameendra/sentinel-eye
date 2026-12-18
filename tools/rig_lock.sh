#!/bin/bash
# Cross-agent lock for the shared test rig (docs/mac/PLAN.md U-02, M-026): only one tool session may own the
# rig's ports at a time.   tools/rig_lock.sh acquire|release|status
# The lock is a directory ($SENTINEL_RIG_LOCK, default ${TMPDIR:-/tmp}/sentinel-rig.lock) because mkdir is atomic.
# It holds a file `pid` with the CALLER's pid ($PPID: this script exits at once, so its own pid means nothing).
# acquire: 0 taken, 75 (EX_TEMPFAIL) busy. A lock whose pid is dead is taken over. status: 0 held by a live pid.
LOCK="${SENTINEL_RIG_LOCK:-${TMPDIR:-/tmp}/sentinel-rig.lock}"
LOCK="${LOCK%/}"

holder() { cat "$LOCK/pid" 2>/dev/null | tr -d '[:space:]'; }
# EPERM (a live process we may not signal, e.g. pid 1) counts as alive; only "No such process" is dead.
alive()  {
  local out
  [ -n "$1" ] || return 1
  out=$(kill -0 "$1" 2>&1) && return 0
  case "$out" in *"ot permitted"*) return 0;; esac
  return 1
}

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
    # Stale (dead pid). Test-only hook: widen the window between reading the dead pid and acting on it.
    [ -n "${RIG_LOCK_TEST_PAUSE_AFTER_STALE_READ:-}" ] && sleep "$RIG_LOCK_TEST_PAUSE_AFTER_STALE_READ"
    # Take over only inside a second mkdir guard, and only if the pid is still the dead one we read: otherwise
    # another taker already replaced it with a live lock that we must not steal.
    if mkdir "$LOCK.takeover" 2>/dev/null; then
      if [ "$(holder)" = "$pid" ]; then
        mv "$LOCK" "$LOCK.stale.$$" 2>/dev/null && rm -rf "$LOCK.stale.$$"
        rmdir "$LOCK.takeover" 2>/dev/null
      else
        rmdir "$LOCK.takeover" 2>/dev/null
        echo "rig busy: the lock changed hands during takeover ($LOCK)" >&2
        return 75
      fi
    else
      sleep 0.1   # another taker holds the guard; look again
    fi
  done
  echo "rig lock: could not acquire $LOCK" >&2
  return 75
}

case "$1" in
acquire) acquire; exit $?;;
release)
  [ -d "$LOCK" ] || exit 0
  pid=$(holder)
  # Only the holder (the caller whose pid is recorded) may release.
  if [ "$pid" != "$PPID" ]; then echo "rig lock: held by pid ${pid:-?}, not by caller $PPID; not releasing" >&2; exit 1; fi
  rm -rf "$LOCK"; exit 0;;
status)
  pid=$(holder)
  if alive "$pid"; then echo "held by pid $pid"; exit 0; fi
  echo "free"; exit 1;;
*) echo "usage: $0 acquire|release|status" >&2; exit 2;;
esac
