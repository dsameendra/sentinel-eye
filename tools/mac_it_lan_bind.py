"""LAN bind audit with lsof (U-98; docs/mac/SPEC.md SEC-a2 "LAN bind", AC-027, AC-028 pid equality). macOS-only by rule 3
(needs BSD lsof output); the portable bind/reuse checks are in tools/test_serve.py.

Launches serve.py through launch.py in a scratch bundle (scratch SENTINEL_DATA, fake go2rtc, high port), then:
  LAN off : the only listener on P is 127.0.0.1:P, and its pid is the pid we spawned (launch.py execs, no child process)
  LAN on  : exactly two listeners on P, 127.0.0.1:P and <LAN address>:P; no *:P, 0.0.0.0:P or [::]:P
  guardian: the same two cases started as the supervisor does (guardian.py ... -- python launch.py script serve.py ...):
            the listener is the guardian's child, not the guardian
  both    : a second binder with SO_REUSEPORT is refused on every listener address (E1)
MANUAL_TEST items (not here): a phone reaching LAN-IP:P, and the cross-uid bind attempt from the clean account.

   .venv/bin/python3 tools/mac_it_lan_bind.py
"""
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import test_serve as S  # noqa: E402  (helpers: build_bundle, env_for, free_port, lan_candidate, bind_probe, answers_http)
import test_hello_binding as B  # noqa: E402

PASS = []


def check(name, ok, extra=""):
    PASS.append(bool(ok))
    print(("PASS " if ok else "FAIL ") + name + ((f"  [{extra}]" if extra else "") if not ok else ""), flush=True)


def listeners(port):
    """[(pid, 'addr:port')] of every TCP LISTEN socket on `port`, any address, from lsof (all users visible to us)."""
    out = subprocess.run(["/usr/sbin/lsof", "-nP", f"-iTCP:{port}", "-sTCP:LISTEN", "-Fpn"], capture_output=True, text=True).stdout
    res, pid = [], None
    for ln in out.splitlines():
        if ln.startswith("p"):
            pid = int(ln[1:])
        elif ln.startswith("n"):
            res.append((pid, ln[1:]))
    return res


def ppid_of(pid):
    out = subprocess.run(["/bin/ps", "-o", "ppid=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
    return int(out) if out.isdigit() else None


def run(args, expect, data, res, secret, via_guardian=False):
    """Direct launch (`launch.py script serve.py`), or under the guardian exactly as the supervisor does (U-19/U-24):
    `launch.py script guardian.py APP_PID GRACE -- python -I -B launch.py script serve.py ...` with a stdin pipe we hold."""
    P = args[1]
    serve_cmd = [S.PY, "-I", "-B", str(res / "launch.py"), "script", "serve.py", *args]
    if via_guardian:
        cmd = [S.PY, "-I", "-B", str(res / "launch.py"), "script", "guardian.py", str(os.getpid()), "8", "--", *serve_cmd]
    else:
        cmd = serve_cmd
    proc = subprocess.Popen(cmd, env=S.env_for(data, secret=secret), cwd=str(data), stdin=subprocess.PIPE if via_guardian else None,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    try:
        import time
        t0 = time.time()
        while time.time() - t0 < 60 and not S.answers_http("127.0.0.1", int(P)):
            if proc.poll() is not None:
                break
            time.sleep(0.3)
        ls = listeners(P)
        names = sorted(n for _, n in ls)
        check("%s: listeners on P are exactly %s" % (expect["label"], expect["names"]), names == sorted(expect["names"]), names)
        check("%s: no wildcard listener (*:P, 0.0.0.0:P, [::]:P)" % expect["label"],
              not any(n.startswith(("*:", "0.0.0.0:", "[::]:")) for n in names), names)
        if via_guardian:
            check("%s: every listener's pid is the guardian's child (ppid == guardian pid) and not the guardian itself (AC-028)" % expect["label"],
                  bool(ls) and all(pid != proc.pid and ppid_of(pid) == proc.pid for pid, _ in ls), (ls, proc.pid))
        else:
            check("%s: every listener's pid is the pid we spawned (launch.py execs; AC-028)" % expect["label"],
                  bool(ls) and all(pid == proc.pid for pid, _ in ls), (ls, proc.pid))
        for addr in expect["addrs"]:
            err = S.bind_probe(addr, int(P), reuseport=True)
            check("%s: a SO_REUSEPORT binder on %s:P is refused" % (expect["label"], addr), err is not None, err)
    finally:
        if via_guardian and proc.stdin:
            proc.stdin.close()          # pipe EOF: the guardian tears the group down
        proc.terminate()
        try:
            proc.wait(15)
        except subprocess.TimeoutExpired:
            proc.kill()


def main():
    if sys.platform != "darwin":
        print("mac_it_lan_bind.py needs macOS lsof")
        sys.exit(0)
    scratch = Path(tempfile.mkdtemp(prefix="u98-lan-", dir="/private/tmp/claude-501" if os.path.isdir("/private/tmp/claude-501") else None)).resolve()
    data = scratch / "data"
    data.mkdir()
    res = S.build_bundle(scratch / "bundle")
    shutil.copy(S.RES_SRC / "guardian.py", res / "guardian.py")
    check("serve.py exists in the bundle sources", (res / "serve.py").is_file())
    if (res / "serve.py").is_file():
        secret = B.b64u(os.urandom(32))
        P = str(S.free_port())
        run(["--port", P, "--bind", "127.0.0.1"], {"label": "LAN off", "names": ["127.0.0.1:" + P], "addrs": ["127.0.0.1"]}, data, res, secret)
        P = str(S.free_port())
        run(["--port", P, "--bind", "127.0.0.1"], {"label": "LAN off under the guardian", "names": ["127.0.0.1:" + P], "addrs": ["127.0.0.1"]},
            data, res, secret, via_guardian=True)
        lan = S.lan_candidate()
        if lan:
            P = str(S.free_port())
            run(["--port", P, "--bind", "127.0.0.1", "--bind", lan],
                {"label": "LAN on under the guardian", "names": ["127.0.0.1:" + P, lan + ":" + P], "addrs": ["127.0.0.1", lan]},
                data, res, secret, via_guardian=True)
        if lan:
            P = str(S.free_port())
            run(["--port", P, "--bind", "127.0.0.1", "--bind", lan],
                {"label": "LAN on", "names": ["127.0.0.1:" + P, lan + ":" + P], "addrs": ["127.0.0.1", lan]}, data, res, secret)
        else:
            print("SKIP LAN on (no second local IPv4 address)")
    shutil.rmtree(scratch, ignore_errors=True)
    print(f"{sum(PASS)}/{len(PASS)} passed")
    sys.exit(0 if all(PASS) else 1)


if __name__ == "__main__":
    main()
