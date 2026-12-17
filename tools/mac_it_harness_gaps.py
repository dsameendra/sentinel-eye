"""macOS integration checks for shell-script behaviour of the U-02 harness that the first test files did not pin (found by the
mutation run). macOS only (rule 3).

   .venv/bin/python3 tools/mac_it_harness_gaps.py

tools/rig_lock.sh: a lock that changes hands during a stale takeover is not stolen and leaves no `<lock>.takeover` behind; a
lock whose pid file is empty at first but names a live pid 0.3 s later is not stolen (75); a pre-existing `<lock>.takeover`
guard plus a dead-pid lock -> 75 "could not acquire"; an unknown subcommand -> exit 2.
tools/fetch_go2rtc.sh: after a SHA-256 mismatch no `fetch-go2rtc.*` temp dir is left in TMPDIR and nothing is installed; a good
archive installs and also leaves no temp dir; the default URL is the v1.9.14 release zip and the default pin equals run.sh's.
tools/test_rig.sh: RIG_DRY_RUN=1 start with a custom RIG_DIR creates and deletes nothing.
Scratch dirs only; curl is replaced by a logging shim where the default URL is probed. Ends with "N/N passed".
"""
import hashlib
import os
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import zipfile
from pathlib import Path

PASS = []


def check(name, ok):
    print(("PASS " if ok else "FAIL ") + name)
    PASS.append(bool(ok))


def finish():
    print(f"{sum(PASS)}/{len(PASS)} passed")
    sys.exit(0 if PASS and all(PASS) else 1)


if sys.platform != "darwin":
    print("SKIP: macOS only")
    print("0/0 passed")
    sys.exit(0)

ROOT = Path(__file__).resolve().parent.parent
T = ROOT / "tools"
base = Path("/private/tmp/claude-501") if Path("/private/tmp/claude-501").is_dir() else Path("/private/tmp")
scratch = Path(tempfile.mkdtemp(prefix="harnessgaps-", dir=str(base)))
procs = []


def run(argv, env=None, cwd=None, timeout=60):
    e = dict(os.environ)
    e.update(env or {})
    return subprocess.run(list(map(str, argv)), capture_output=True, text=True, env=e, cwd=str(cwd or scratch), timeout=timeout)


try:
    # ------------------------------------------------------------ rig_lock.sh
    lk = T / "rig_lock.sh"
    lock = scratch / "lock"
    take = Path(str(lock) + ".takeover")
    lenv = {"SENTINEL_RIG_LOCK": str(lock)}
    dead = subprocess.Popen(["/usr/bin/true"])
    dead.wait()
    live = subprocess.Popen(["/bin/sleep", "120"])
    procs.append(live)

    r = run([lk, "bogus"], env=lenv)
    check("rig_lock.sh bogus exits 2 with a usage message", r.returncode == 2 and "usage" in r.stderr.lower())
    check("rig_lock.sh with no argument exits 2", run([lk], env=lenv).returncode == 2)

    # a live lock appears (replaces the dead pid) while A is paused after reading the dead pid
    lock.mkdir()
    (lock / "pid").write_text(f"{dead.pid}\n")
    a = subprocess.Popen([str(lk), "acquire"], env={**os.environ, **lenv, "RIG_LOCK_TEST_PAUSE_AFTER_STALE_READ": "2"},
                         stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, cwd=str(scratch))
    time.sleep(0.8)
    (lock / "pid").write_text(f"{live.pid}\n")
    out, err = a.communicate(timeout=30)
    check("a lock that changed hands during the pause is not stolen: acquire exits 75", a.returncode == 75)
    check("the live holder's lock is intact (pid unchanged)", lock.is_dir() and (lock / "pid").read_text().strip() == str(live.pid))
    check("the lost race leaves no <lock>.takeover guard behind", not take.exists())
    check("the lost race says so", "busy" in err or "changed hands" in err)
    check("no <lock>.stale.* directory is left behind", not list(scratch.glob("lock.stale.*")))
    shutil.rmtree(lock)

    # empty pid file first, a live pid 0.3 s later: not stolen
    lock.mkdir()
    threading.Timer(0.3, lambda: (lock / "pid").write_text(f"{live.pid}\n")).start()
    r = run([lk, "acquire"], env=lenv)
    check("a lock with an empty pid that names a live pid 0.3 s later -> acquire exits 75", r.returncode == 75)
    check("that lock still names the live pid", (lock / "pid").is_file() and (lock / "pid").read_text().strip() == str(live.pid))
    shutil.rmtree(lock)

    # a stuck takeover guard blocks the takeover: could not acquire
    lock.mkdir()
    (lock / "pid").write_text(f"{dead.pid}\n")
    take.mkdir()
    t0 = time.time()
    r = run([lk, "acquire"], env=lenv)
    check("a pre-existing <lock>.takeover and a dead-pid lock -> acquire exits 75", r.returncode == 75)
    check('...with the message "could not acquire"', "could not acquire" in r.stderr)
    check("...and the dead lock was not taken over", (lock / "pid").read_text().strip() == str(dead.pid))
    check("...after a bounded wait (not instantly, not forever)", 0.5 < time.time() - t0 < 30)
    shutil.rmtree(lock)
    shutil.rmtree(take)

    # ------------------------------------------------------------ fetch_go2rtc.sh
    fg = T / "fetch_go2rtc.sh"
    ftmp = scratch / "ftmp"
    ftmp.mkdir()
    dest = scratch / "dest"
    zsrc = scratch / "src"
    zsrc.mkdir()
    zp = zsrc / "go2rtc.zip"
    with zipfile.ZipFile(zp, "w") as z:
        z.writestr("go2rtc", "#!/bin/sh\necho fake\n")
    good = hashlib.sha256(zp.read_bytes()).hexdigest()
    r = run([fg], env={"GO2RTC_URL": f"file://{zp}", "GO2RTC_SHA256": "0" * 64, "GO2RTC_DEST": str(dest), "TMPDIR": str(ftmp)})
    check("a SHA-256 mismatch exits non-zero with a message", r.returncode != 0 and "mismatch" in r.stderr.lower())
    check("a SHA-256 mismatch leaves no fetch-go2rtc.* temp dir in TMPDIR", not list(ftmp.glob("fetch-go2rtc.*")))
    check("a SHA-256 mismatch installs nothing", not (dest / "go2rtc").exists())
    r = run([fg], env={"GO2RTC_URL": f"file://{zp}", "GO2RTC_SHA256": good, "GO2RTC_DEST": str(dest), "TMPDIR": str(ftmp)})
    check("a matching archive installs an executable go2rtc", r.returncode == 0 and os.access(dest / "go2rtc", os.X_OK))
    check("a successful fetch leaves no temp dir either", not list(ftmp.glob("fetch-go2rtc.*")))

    # the defaults, observed through a curl shim that records the URL and writes a dummy file
    shim = scratch / "shim"
    shim.mkdir()
    curl = shim / "curl"
    curl.write_text('#!/bin/bash\necho "$@" > "$SHIM_LOG"\nout=""\nwhile [ $# -gt 0 ]; do [ "$1" = "-o" ] && out="$2"; shift; done\n'
                    '[ -n "$out" ] && echo dummy > "$out"\nexit 0\n')
    curl.chmod(0o755)
    slog = scratch / "curl.log"
    r = run([fg], env={"PATH": f"{shim}:{os.environ['PATH']}", "SHIM_LOG": str(slog), "GO2RTC_DEST": str(scratch / "d2"),
                       "TMPDIR": str(ftmp), "GO2RTC_URL": "", "GO2RTC_SHA256": ""})
    # an empty variable falls back to the default (${VAR:-default})
    logged = slog.read_text() if slog.is_file() else ""
    check("the default URL is the v1.9.14 go2rtc_mac_arm64.zip release asset",
          "github.com/AlexxIT/go2rtc/releases/download/v1.9.14/go2rtc_mac_arm64.zip" in logged)
    run_sh = (ROOT / "run.sh").read_text()
    m = re.search(r'^GO2RTC_VERSION="?([^"\s]+)"?', run_sh, re.M)
    check("the default URL's version equals run.sh's GO2RTC_VERSION", bool(m) and f"/download/{m.group(1)}/" in logged)
    pin = re.search(r"go2rtc_mac_arm64\.zip\)\s+echo ([0-9a-f]{64})", run_sh)
    got = re.search(r"expected ([0-9a-f]{64})", r.stderr)
    check("the default SHA-256 pin equals run.sh's pin for go2rtc_mac_arm64.zip", bool(pin) and bool(got) and pin.group(1) == got.group(1))
    check("the default (dummy) download is rejected, nothing installed", r.returncode != 0 and not (scratch / "d2" / "go2rtc").exists())

    # ------------------------------------------------------------ test_rig.sh dry run creates and deletes nothing
    rig = T / "test_rig.sh"
    if "RIG_DRY_RUN" not in rig.read_text():
        check("tools/test_rig.sh supports RIG_DRY_RUN", False)
    else:
        env = {"RIG_DRY_RUN": "1", "RIG_APP_PORT": "18981", "RIG_CAM_API_PORT": "18982", "RIG_CAM_RTSP_PORT": "18983",
               "RIG_CAM_WEBRTC_PORT": "18984"}
        fresh = scratch / "freshrig"
        r = run([rig, "start"], env={**env, "RIG_DIR": str(fresh)})
        check("dry run with a custom RIG_DIR exits 0", r.returncode == 0)
        check("dry run does not create a RIG_DIR that does not exist", not fresh.exists())
        marked = scratch / "markedrig"
        marked.mkdir()
        (marked / ".sentinel-rig").write_text("")
        (marked / "keep.txt").write_text("keep")
        before = sorted(p.name for p in marked.iterdir())
        r = run([rig, "start"], env={**env, "RIG_DIR": str(marked)})
        check("dry run leaves an existing marked RIG_DIR as it was", r.returncode == 0
              and sorted(p.name for p in marked.iterdir()) == before and (marked / "keep.txt").read_text() == "keep")
        check("dry run prints the custom directory and ports", str(marked) in r.stdout + r.stderr and "18981" in r.stdout + r.stderr)
finally:
    for p in procs:
        try:
            p.kill()
            p.wait(5)
        except Exception:
            pass
    shutil.rmtree(scratch, ignore_errors=True)
finish()
