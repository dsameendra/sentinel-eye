"""Orphan guard for the Sentinel Eye Mac app (PLAN U-19, SPEC 1.1/1.6, D-07).

The app spawns this as the leader of a fresh process group (POSIX_SPAWN_SETPGROUP, so pgid == our pid), through
`python -I -B launch.py script guardian.py APP_PID GRACE -- CMD...`, with stdin = the read end of a pipe whose only write
end the app holds. We run the real backend as our child (same process group, so go2rtc, its exec: relays and every ffmpeg
inherit the group) and wait on a kqueue for ANY of: pipe EOF, the app pid exiting, TERM/INT/HUP, or the backend exiting.
In every case the whole group is torn down (TERM, grace, then KILL), so nothing outlives the app, even after SIGKILL of
the app. The reason is printed on stderr as `guardian: <reason>; ...` (pipe-eof, app-exit, signal, backend-exit).

The child gets an environment built from scratch from an allow-list (SPEC 1.6, AC-101), umask 077, stdin /dev/null and no
inherited descriptors above 2. SENTINEL_APP_SECRET is removed from our own os.environ as soon as the child environment
exists (it stays in the initial process environment for a same-uid `ps -E`; that is out of scope, SPEC section 3).

Usage: guardian.py APP_PID GRACE_SECONDS -- CMD [ARGS...]
"""
import os
import select
import signal
import subprocess
import sys
import time

# SPEC 1.6. Nothing else is passed: no PYTHON*, TZ, DVR_*, SENTINEL_HWACCEL*, admin variables. SENTINEL_FFMPEG/FFPROBE are
# space-free symlinks set by the supervisor (U-24): go2rtc breaks on a path with a space.
ALLOWED_ENV = (
    "SENTINEL_DATA", "SENTINEL_API_PORT", "SENTINEL_RTSP_PORT", "SENTINEL_WEBRTC_PORT", "SENTINEL_WEBRTC_BIND",
    "SENTINEL_FFMPEG", "SENTINEL_FFPROBE", "SENTINEL_GO2RTC", "SENTINEL_VERSION", "SENTINEL_APP_SECRET",
    "PATH", "HOME", "TMPDIR", "LANG",
)


def build_child_env(environ):
    """Pure: the child's environment from `environ`. Allow-listed keys only, SENTINEL_APP_MODE forced to 1."""
    env = {k: environ[k] for k in ALLOWED_ENV if k in environ}
    env["SENTINEL_APP_MODE"] = "1"
    return env


def _usage(msg):
    sys.exit(f"guardian: {msg}")


def main(argv=None):
    argv = list(sys.argv[1:] if argv is None else argv)
    try:
        app_pid, grace = int(argv[0]), float(argv[1])
        cmd = argv[argv.index("--") + 1:]
    except (IndexError, ValueError):
        _usage("usage: APP_PID GRACE_SECONDS -- CMD [ARGS...]")
    if not cmd:
        _usage("no command given")

    pgid = os.getpid()
    if os.getpgrp() != pgid:
        os.setsid()      # run by hand (tests): become our own group leader

    # No-op handlers (not SIG_IGN: an ignored signal is inherited across exec and would leave the backend
    # unkillable by TERM). Handlers are reset to default in children by exec.
    for s in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(s, lambda *_: None)

    kq = select.kqueue()
    ev = [select.kevent(0, select.KQ_FILTER_READ, select.KQ_EV_ADD)]                          # pipe EOF
    ev.append(select.kevent(app_pid, select.KQ_FILTER_PROC, select.KQ_EV_ADD | select.KQ_EV_ONESHOT,
                            select.KQ_NOTE_EXIT))                                           # app exit
    for s in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        ev.append(select.kevent(s, select.KQ_FILTER_SIGNAL, select.KQ_EV_ADD))
    try:
        kq.control(ev, 0, 0)
    except OSError:
        sys.exit(f"guardian: app pid {app_pid} already gone")      # NOTE_EXIT can't attach to a dead pid
    # Close the race between "app spawned us" and "kqueue attached": if the app died in between we were reparented.
    if os.getppid() != app_pid:
        sys.exit("guardian: app already gone")

    # Build the child environment, then drop the secret from our own: from here on a crash dump or a child of ours
    # that inherited os.environ (we have none) could not leak it.
    child_env = build_child_env(os.environ)
    os.environ.pop("SENTINEL_APP_SECRET", None)

    os.umask(0o077)      # everything the backend and its children create is 0600/0700
    child = subprocess.Popen(cmd, stdin=subprocess.DEVNULL, env=child_env, close_fds=True)
    reason = "running"
    try:
        kq.control([select.kevent(child.pid, select.KQ_FILTER_PROC, select.KQ_EV_ADD | select.KQ_EV_ONESHOT,
                                  select.KQ_NOTE_EXIT)], 0, 0)
    except OSError:
        reason = "backend-exit"      # exited before we could watch it
    while reason == "running":
        for e in kq.control(None, 8, None):
            if e.filter == select.KQ_FILTER_READ:
                if not os.read(0, 4096):                    # b"" == EOF == every write end closed
                    reason = "pipe-eof"
                    break
            elif e.filter == select.KQ_FILTER_PROC:
                reason = "backend-exit" if e.ident == child.pid else "app-exit"
                break
            elif e.filter == select.KQ_FILTER_SIGNAL:
                reason = "signal"
                break
        if child.poll() is not None and reason == "running":
            reason = "backend-exit"
    print(f"guardian: {reason}; tearing down group {pgid}", file=sys.stderr, flush=True)

    if child.poll() is None:
        try:
            os.killpg(pgid, signal.SIGTERM)     # backend shuts go2rtc down itself; we ignore it via the no-op handler
        except ProcessLookupError:
            pass
        end = time.time() + grace
        while child.poll() is None and time.time() < end:
            time.sleep(0.05)
    # Sweep: anything still in the group (go2rtc after a backend SIGKILL, relays, ffmpeg) dies now. This also
    # kills us, which is intended: the supervisor treats guardian exit as "backend gone".
    os.killpg(pgid, signal.SIGKILL)


if __name__ == "__main__":
    main()
