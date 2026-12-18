"""macOS integration checks for the shared test harness (docs/mac/PLAN.md U-02, M-026): the rig lock helper, the rig's
parametrised ports, tools/fetch_go2rtc.sh, and `bash -n` of the three scripts. macOS only (BSD tools, the macOS go2rtc).

   .venv/bin/python3 tools/mac_it_rig_harness.py

Scratch directories under /private/tmp only; never data/, never the real recorder. Interface pinned here:
  tools/rig_lock.sh acquire|release|status; lock = directory $SENTINEL_RIG_LOCK holding a file `pid` with the pid of the
    CALLER ($PPID, because the script itself exits at once). acquire: 0 when taken, 75 when a live pid holds it, a lock
    whose pid is dead is taken over. status: 0 while held by a live pid, non-zero otherwise. release: removes the lock.
  tools/test_rig.sh with RIG_DRY_RUN=1 start: prints the resolved dir and ports (all of RIG_APP_PORT 8081,
    RIG_CAM_API_PORT 1990, RIG_CAM_RTSP_PORT 8654, RIG_CAM_WEBRTC_PORT 8656, app go2rtc 1994/8664/8665 by default)
    and starts nothing.
  tools/fetch_go2rtc.sh: env GO2RTC_URL (default: the v1.9.14 release zip), GO2RTC_SHA256 (default: the run.sh pin),
    GO2RTC_DEST (default bin/); on a hash mismatch exits non-zero and leaves no go2rtc file in GO2RTC_DEST.
Every run ends with an "N/N passed" line (the macOS CI loop relies on it).
"""
import hashlib
import os
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
import zipfile
from pathlib import Path

PASS = []
SKIPPED = []


def check(name, ok):
    print(("PASS " if ok else "FAIL ") + name)
    PASS.append(bool(ok))


def finish():
    if SKIPPED:
        print("skipped: " + "; ".join(SKIPPED))
    print(f"{sum(PASS)}/{len(PASS)} passed")
    sys.exit(0 if PASS and all(PASS) else 1)


if sys.platform != "darwin":
    print("SKIP: macOS only")
    print("0/0 passed")
    sys.exit(0)

ROOT = Path(__file__).resolve().parent.parent
T = ROOT / "tools"
SCRIPTS = ["test_rig.sh", "rig_lock.sh", "fetch_go2rtc.sh"]
PIN = "919b78adc759d6b3883d1e1b2ac915ac0985bb903ff1897b4d228527bd64690c"
scratch = Path(tempfile.mkdtemp(prefix="righarness-", dir="/private/tmp/claude-501"
                                if Path("/private/tmp/claude-501").is_dir() else "/private/tmp"))


def sh(*args, env=None, timeout=60):
    e = dict(os.environ)
    e.update(env or {})
    return subprocess.run(list(map(str, args)), capture_output=True, text=True, env=e, cwd=str(ROOT), timeout=timeout)


try:
    # --- syntax and presence
    for n in SCRIPTS:
        p = T / n
        check(f"tools/{n} exists", p.is_file())
        if p.is_file():
            check(f"bash -n tools/{n}", sh("bash", "-n", p).returncode == 0)
    check("tools/rig_env.sh exists", (T / "rig_env.sh").is_file())

    # --- rig_lock.sh
    lock = scratch / "lock"
    env = {"SENTINEL_RIG_LOCK": str(lock)}
    lk = T / "rig_lock.sh"
    if not lk.is_file():
        check("rig_lock.sh missing: lock checks cannot run", False)
    else:
        procs = [subprocess.Popen([str(lk), "acquire"], env={**os.environ, **env}, stdout=subprocess.PIPE,
                                  stderr=subprocess.PIPE, cwd=str(ROOT)) for _ in range(2)]
        codes = sorted(p.wait(30) for p in procs)
        for p in procs:
            p.stdout.close(); p.stderr.close()
        check("two concurrent acquire: exactly one exits 0 and one exits 75", codes == [0, 75])
        pidf = lock / "pid"
        check("lock is a directory holding pid = the caller's pid",
              lock.is_dir() and pidf.is_file() and pidf.read_text().strip() == str(os.getpid()))
        check("status exits 0 while held", sh(lk, "status", env=env).returncode == 0)
        check("acquire while held exits 75", sh(lk, "acquire", env=env).returncode == 75)
        check("release removes the lock", sh(lk, "release", env=env).returncode == 0 and not lock.exists())
        check("status is non-zero when free", sh(lk, "status", env=env).returncode != 0)
        check("release of a free lock does not crash (0)", sh(lk, "release", env=env).returncode == 0)
        # dead pid takeover
        dead = subprocess.Popen(["/usr/bin/true"])
        dead.wait()
        lock.mkdir()
        (lock / "pid").write_text(str(dead.pid) + "\n")
        check("status is non-zero for a dead pid", sh(lk, "status", env=env).returncode != 0)
        r = sh(lk, "acquire", env=env)
        check("acquire takes over a lock whose pid is dead", r.returncode == 0)
        check("takeover records the new caller pid", (lock / "pid").is_file()
              and (lock / "pid").read_text().strip() == str(os.getpid()))
        sh(lk, "release", env=env)
        # a live holder that is not us (a sleeping child)
        holder = subprocess.Popen(["/bin/sleep", "30"])
        lock.mkdir()
        (lock / "pid").write_text(str(holder.pid) + "\n")
        check("a live foreign pid keeps the lock (75)", sh(lk, "acquire", env=env).returncode == 75)
        holder.kill(); holder.wait()
        check("after the holder dies the lock is taken over", sh(lk, "acquire", env=env).returncode == 0)
        sh(lk, "release", env=env)
        check("scratch lock dir left no stale lock", not lock.exists())

    # --- test_rig.sh dry run: defaults identical to today, overrides honoured, nothing started
    rig = T / "test_rig.sh"
    # Guard: a script that does not know RIG_DRY_RUN would really start (and rm -rf /tmp/sentinel-rig), so never run it.
    if rig.is_file() and "RIG_DRY_RUN" not in rig.read_text():
        check("tools/test_rig.sh supports RIG_DRY_RUN (not run: it would start a real rig)", False)
    elif rig.is_file():
        r = sh(rig, "start", env={"RIG_DRY_RUN": "1"})
        out = r.stdout + r.stderr
        check("RIG_DRY_RUN=1 start exits 0", r.returncode == 0)
        for port in ("8081", "1990", "8654", "8656", "1994", "8664", "8665"):
            check(f"default dry run prints today's port {port}", port in out)
        check("default dry run prints today's rig dir /tmp/sentinel-rig", r.returncode == 0 and "/tmp/sentinel-rig" in out)
        custom = {"RIG_DIR": str(scratch / "dry"), "RIG_APP_PORT": "18081", "RIG_CAM_API_PORT": "11990",
                  "RIG_CAM_RTSP_PORT": "18654", "RIG_CAM_WEBRTC_PORT": "18656", "RIG_DRY_RUN": "1"}
        r = sh(rig, "start", env=custom)
        out = r.stdout + r.stderr
        check("custom dry run prints every custom port and dir",
              r.returncode == 0 and all(v in out for v in custom.values() if v != "1"))
        check("custom dry run no longer prints the default app port 8081", r.returncode == 0 and "8081" not in out.replace("18081", ""))
        check("dry run created no rig dir", r.returncode == 0 and not (scratch / "dry" / "data").exists())
    else:
        check("tools/test_rig.sh exists", False)

    # --- custom-port start/stop (needs go2rtc, the venv and ffmpeg for the fake camera)
    have = (ROOT / "bin/go2rtc").exists() and (ROOT / ".venv/bin/uvicorn").exists() and shutil.which("ffmpeg")
    if not have:
        SKIPPED.append("custom-port start/stop (needs bin/go2rtc, .venv, ffmpeg)")
    else:
        ports = {"RIG_APP_PORT": 18081, "RIG_CAM_API_PORT": 11990, "RIG_CAM_RTSP_PORT": 18654,
                 "RIG_CAM_WEBRTC_PORT": 18656}
        renv = {"RIG_DIR": str(scratch / "rig"), **{k: str(v) for k, v in ports.items()}}
        before = sh("pgrep", "-f", str(scratch / "rig")).stdout.split()
        r = sh(rig, "start", env=renv, timeout=120)
        check("test_rig.sh start with custom ports exits 0", r.returncode == 0)
        up = False
        for _ in range(20):
            if socket.socket().connect_ex(("127.0.0.1", 18081)) == 0:
                up = True
                break
            time.sleep(0.5)
        check("app answers on the custom port 18081", up)
        check("default app port untouched by the custom rig (not the rig's)",
              "8081" not in sh("pgrep", "-fl", str(scratch / "rig")).stdout.replace("18081", ""))
        r = sh(rig, "stop", env=renv, timeout=60)
        time.sleep(1.5)
        check("stop exits 0", r.returncode == 0)
        left = sh("pgrep", "-f", str(scratch / "rig")).stdout.split()
        check("nothing left running after stop (no process mentions the scratch rig dir)", not left)
        check("custom app port is closed after stop", socket.socket().connect_ex(("127.0.0.1", 18081)) != 0)

    # --- fetch_go2rtc.sh: corrupted expected hash -> non-zero and no binary (offline: file:// URL)
    fg = T / "fetch_go2rtc.sh"
    if fg.is_file():
        text = fg.read_text()
        check("fetch_go2rtc.sh pins v1.9.14 go2rtc_mac_arm64.zip", "1.9.14" in text and "go2rtc_mac_arm64" in text)
        check("fetch_go2rtc.sh carries the run.sh SHA-256 pin", PIN in text)
        fakedir = scratch / "fake"
        fakedir.mkdir()
        z = fakedir / "go2rtc_mac_arm64.zip"
        with zipfile.ZipFile(z, "w") as zf:
            zf.writestr("go2rtc", "#!/bin/sh\necho fake go2rtc\n")
        good = hashlib.sha256(z.read_bytes()).hexdigest()
        bad = ("0" if good[0] != "0" else "1") + good[1:]
        for label, h, want_ok in (("corrupted", bad, False), ("matching", good, True)):
            dest = scratch / f"dest-{label}"
            dest.mkdir()
            r = sh(fg, env={"GO2RTC_URL": f"file://{z}", "GO2RTC_SHA256": h, "GO2RTC_DEST": str(dest)})
            present = (dest / "go2rtc").exists()
            if want_ok:
                check("matching hash: exits 0 and installs an executable go2rtc",
                      r.returncode == 0 and present and os.access(dest / "go2rtc", os.X_OK))
            else:
                check("corrupted expected hash: exits non-zero", r.returncode != 0)
                check("corrupted expected hash: leaves no go2rtc binary", not present)
                check("corrupted expected hash: leaves nothing at all in the destination (no temp zip)",
                      not any(dest.iterdir()))
                check("corrupted expected hash: says why on stderr", bool(r.stderr.strip())
                      and any(w in r.stderr.lower() for w in ("sha", "hash", "checksum", "mismatch")))
        # an existing good binary must survive a failed refresh? only: a failed run never creates one
        dest = scratch / "dest-missing-url"
        dest.mkdir()
        r = sh(fg, env={"GO2RTC_URL": f"file://{fakedir}/nope.zip", "GO2RTC_SHA256": good, "GO2RTC_DEST": str(dest)})
        check("unreachable URL: exits non-zero and leaves no binary", r.returncode != 0 and not (dest / "go2rtc").exists())
    else:
        check("tools/fetch_go2rtc.sh exists", False)
finally:
    shutil.rmtree(scratch, ignore_errors=True)

finish()
