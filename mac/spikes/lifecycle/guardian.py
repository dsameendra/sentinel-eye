"""Orphan guard for the Sentinel Eye macOS spike.

The app spawns this as the leader of a fresh process group (POSIX_SPAWN_SETPGROUP, so pgid == our pid),
with stdin = the read end of a pipe whose only write end the app holds. We then run the real backend as our
child (same process group, so go2rtc, its exec: relays and every ffmpeg inherit the group) and wait on a
kqueue for ANY of: pipe EOF, the app pid exiting, a TERM/INT/HUP, or the backend exiting. In every case the
whole group is torn down (TERM, grace, then KILL), so nothing outlives the app, even after SIGKILL of the app.

Usage: guardian.py APP_PID GRACE_SECONDS -- CMD [ARGS...]
"""
import os, select, signal, subprocess, sys, time


def main():
    app_pid, grace = int(sys.argv[1]), float(sys.argv[2])
    cmd = sys.argv[sys.argv.index("--") + 1:]
    pgid = os.getpid()
    if os.getpgrp() != pgid:
        os.setsid()      # run by hand (tests): become our own group leader

    # No-op handlers (not SIG_IGN: an ignored signal is inherited across exec and would leave the backend
    # unkillable by TERM). Handlers are reset to default in children by exec.
    for s in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(s, lambda *_: None)

    kq = select.kqueue()
    ev = []
    ev.append(select.kevent(0, select.KQ_FILTER_READ, select.KQ_EV_ADD))                      # pipe EOF
    ev.append(select.kevent(app_pid, select.KQ_FILTER_PROC, select.KQ_EV_ADD | select.KQ_EV_ONESHOT,
                            select.KQ_NOTE_EXIT))                                           # app exit
    for s in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        ev.append(select.kevent(s, select.KQ_FILTER_SIGNAL, select.KQ_EV_ADD))
    try:
        kq.control(ev, 0, 0)
    except OSError:
        sys.exit(f"guardian: app pid {app_pid} already gone")      # NOTE_EXIT can't attach to a dead pid
    # Close the race between "app spawned us" and "kqueue attached": if the app died in between we are
    # reparented (ppid changes) or kill(0) fails.
    if os.getppid() != app_pid:
        sys.exit("guardian: app already gone")

    child = subprocess.Popen(cmd, stdin=subprocess.DEVNULL, close_fds=True)
    kq.control([select.kevent(child.pid, select.KQ_FILTER_PROC, select.KQ_EV_ADD | select.KQ_EV_ONESHOT,
                              select.KQ_NOTE_EXIT)], 0, 0)
    reason = "running"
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
