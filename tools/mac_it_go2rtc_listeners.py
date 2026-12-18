"""macOS integration check for the go2rtc hooks and the allowed listener set (docs/mac/PLAN.md U-05, SPEC H-2, H-6, AC-110).

   .venv/bin/python3 tools/mac_it_go2rtc_listeners.py

Starts the scratch rig (tools/test_rig.sh, behind tools/rig_lock.sh, ports 18901-18907, RIG_DIR under /private/tmp) and
audits the listening sockets of the APP's process tree with lsof. The rig's fake camera (its own go2rtc) is another
tree and is not audited. Never the real recorder, never data/, never the default ports 8007/1984/8554/8555.

Phase 1 (LAN off): SENTINEL_WEBRTC_BIND=127.0.0.1 and SENTINEL_GO2RTC=<wrapper that logs and execs the real go2rtc>.
  The wrapper must have been run (H-2), and the full set of listeners of the app tree must equal the allowed set,
  measured against go2rtc 1.9.14 on macOS (AC-110, pinned here as ALLOWED_LOOPBACK):
    uvicorn  TCP 127.0.0.1:<app>
    go2rtc   TCP 127.0.0.1:<api>, TCP 127.0.0.1:<rtsp>, TCP 127.0.0.1:<webrtc>, UDP 127.0.0.1:<webrtc>
  Nothing else: go2rtc 1.9.14 opens no SRTP, no mDNS and no other port with this config; no wildcard, no LAN address, no
  listener of hikrelay.py or ffmpeg. Without the hook go2rtc listens on `*:<webrtc>` (TCP) and on each LAN interface
  address (UDP), which is what this phase fails on today.
Phase 2 (LAN on): SENTINEL_WEBRTC_BIND=0.0.0.0. API and RTSP stay on 127.0.0.1; WebRTC TCP is on a wildcard address.
  The measured WebRTC UDP addresses are printed (they are per interface and machine dependent) but not pinned.
The measured sets are printed as JSON lines ("MEASURED ...") and the run ends with an "N/N passed" line.
"""
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

PASS = []


def check(name, ok, extra=""):
    PASS.append(bool(ok))
    extra = " ".join(str(extra).split())[:300]
    print(("PASS " if ok else "FAIL ") + name + (f"  [{extra}]" if extra and not ok else ""))


def finish():
    print(f"{sum(PASS)}/{len(PASS)} passed")
    sys.exit(0 if PASS and all(PASS) else 1)


if sys.platform != "darwin":
    print("SKIP: macOS only")
    print("0/0 passed")
    sys.exit(0)

ROOT = Path(__file__).resolve().parent.parent
RIG_DIR = "/private/tmp/sentinel-rig-u05"
P = dict(APP=18907, CAM_API=18901, CAM_RTSP=18902, CAM_WEBRTC=18903, API=18904, RTSP=18905, WEBRTC=18906)
RIG_ENV = dict(RIG_DIR=RIG_DIR, RIG_APP_PORT=str(P["APP"]), RIG_CAM_API_PORT=str(P["CAM_API"]),
               RIG_CAM_RTSP_PORT=str(P["CAM_RTSP"]), RIG_CAM_WEBRTC_PORT=str(P["CAM_WEBRTC"]),
               RIG_GO2RTC_API_PORT=str(P["API"]), RIG_GO2RTC_RTSP_PORT=str(P["RTSP"]),
               RIG_GO2RTC_WEBRTC_PORT=str(P["WEBRTC"]))
LOOP = "127.0.0.1"
# AC-110, LAN off, measured on go2rtc 1.9.14 (darwin/arm64): (process, protocol, address, port role)
ALLOWED_LOOPBACK = sorted([("uvicorn", "tcp", LOOP, "app"), ("go2rtc", "tcp", LOOP, "api"), ("go2rtc", "tcp", LOOP, "rtsp"),
                           ("go2rtc", "tcp", LOOP, "webrtc"), ("go2rtc", "udp", LOOP, "webrtc")])
ROLE = {v: k.lower() for k, v in P.items()}


def sh(*a, env=None, timeout=90):
    e = dict(os.environ)
    e.update(env or {})
    return subprocess.run([str(x) for x in a], capture_output=True, text=True, env=e, cwd=str(ROOT), timeout=timeout)


def descendants(root):
    out = sh("ps", "-A", "-o", "pid=,ppid=").stdout.split()
    pp = {int(out[i]): int(out[i + 1]) for i in range(0, len(out) - 1, 2)}
    res = []
    for pid in pp:
        x, seen = pid, 0
        while x in pp and seen < 50:
            if pp[x] == root:
                res.append(pid)
                break
            x, seen = pp[x], seen + 1
    return res


def comm(pid):
    return sh("ps", "-ww", "-p", pid, "-o", "command=").stdout.strip()


def kind_of(cmd):
    first = cmd.split(" ")[0]
    if "go2rtc" in os.path.basename(first) or "go2rtc" in cmd.split(" -config")[0]:
        return "go2rtc"
    if "hikrelay" in cmd:
        return "hikrelay"
    if "ffmpeg" in cmd or "ffprobe" in cmd:
        return "ffmpeg"
    if "uvicorn" in cmd or "server:app" in cmd:
        return "uvicorn"
    return "other"


def listeners(pids):
    """(process kind, proto, address, port) for every listening TCP socket and every bound, unconnected UDP socket."""
    r = sh("lsof", "-nP", "-a", "-p", ",".join(map(str, pids)), "-iTCP", "-iUDP", "-Fpfn" + "PT")
    recs, cur_pid, rec = [], None, None
    for ln in r.stdout.splitlines():
        t, v = ln[:1], ln[1:]
        if t == "p":
            cur_pid, rec = int(v), None
        elif t == "f":   # lsof emits n (name) before T (state) within a file record, so collect first
            rec = {"pid": cur_pid, "state": None}
            recs.append(rec)
        elif rec is not None and t == "P":
            rec["proto"] = v.lower()
        elif rec is not None and t == "n":
            rec["name"] = v
        elif rec is not None and t == "T" and v.startswith("ST="):
            rec["state"] = v[3:]
    kinds, out = {}, []
    for rec in recs:
        name = rec.get("name", "")
        if not name or "->" in name or (rec.get("proto") == "tcp" and rec["state"] != "LISTEN"):
            continue
        kinds.setdefault(rec["pid"], kind_of(comm(rec["pid"])))
        addr, _, port = name.rpartition(":")
        out.append((kinds[rec["pid"]], rec["proto"], addr.strip("[]"), int(port)))
    return sorted(set(out))


def as_roles(ls):
    return sorted((k, pr, a, ROLE.get(p, f"port{p}")) for k, pr, a, p in ls)


def rig_start(extra_env):
    env = dict(RIG_ENV, **extra_env)
    sh(ROOT / "tools" / "test_rig.sh", "stop", env=env)
    r = sh(ROOT / "tools" / "test_rig.sh", "start", env=env, timeout=120)
    return r.returncode == 0, (r.stdout + r.stderr)[-300:], env


def app_tree():
    pidfile = Path(RIG_DIR) / "app.pid"
    pid = int(pidfile.read_text().split()[0])
    return pid, [pid] + descendants(pid)


def wait_go2rtc(root_pid, secs=30):
    end = time.time() + secs
    while time.time() < end:
        tree = [root_pid] + descendants(root_pid)
        if any(kind_of(comm(p)) == "go2rtc" for p in tree):
            ls = listeners(tree)
            if any(k == "go2rtc" and pr == "udp" for k, pr, a, p in ls) or time.time() + secs - end > 8:
                return tree
        time.sleep(0.5)
    return [root_pid] + descendants(root_pid)


def main():
    scratch = Path(tempfile.mkdtemp(prefix="u05it-", dir="/private/tmp"))
    lock = sh(ROOT / "tools" / "rig_lock.sh", "acquire")
    # rig_lock records its CALLER's pid, which is this python process
    check("rig lock acquired (the rig is free)", lock.returncode == 0, lock.stderr)
    if lock.returncode != 0:
        finish()
    real = ROOT / "bin" / "go2rtc"
    check("bin/go2rtc exists (run tools/fetch_go2rtc.sh)", real.is_file())
    if not real.is_file():
        sh(ROOT / "tools" / "rig_lock.sh", "release")
        finish()
    try:
        # ------------------------------------------------------------------ phase 1: LAN off
        wrapper = scratch / "go2rtc-wrapper"
        log = scratch / "wrapper.log"
        wrapper.write_text(f'#!/bin/sh\necho "$0 $@" >> "{log}"\nexec "{real}" "$@"\n')
        wrapper.chmod(0o755)
        ok, msg, _ = rig_start({"SENTINEL_WEBRTC_BIND": LOOP, "SENTINEL_GO2RTC": str(wrapper)})
        check("phase 1: rig starts with the loopback bind and the wrapper as go2rtc", ok, msg)
        if ok:
            root, _ = app_tree()
            tree = wait_go2rtc(root)
            check("phase 1 (H-2): the wrapper ran with -config", log.is_file() and "-config" in log.read_text())
            kinds = {kind_of(comm(p)) for p in tree}
            check("phase 1: the app tree has a go2rtc and no relay or ffmpeg", "go2rtc" in kinds and not kinds & {"hikrelay", "ffmpeg"},
                  str(kinds))
            ls = listeners(tree)
            got = as_roles(ls)
            print("MEASURED lan_off " + json.dumps(got))
            check("phase 1 (AC-110): listener set equals the allowed set", got == ALLOWED_LOOPBACK,
                  f"got={got} want={ALLOWED_LOOPBACK}")
            check("phase 1: no wildcard listener", not [x for x in ls if x[2] in ("*", "0.0.0.0", "::", "")], str(ls))
            check("phase 1: no listener off loopback", all(x[2] in (LOOP, "::1") for x in ls), str(ls))
            check("phase 1: go2rtc listens on WebRTC over both TCP and UDP",
                  {x[1] for x in ls if x[0] == "go2rtc" and x[3] == P["WEBRTC"]} == {"tcp", "udp"}, str(ls))
            check("phase 1: go2rtc API and RTSP are TCP only on loopback",
                  sorted((x[1], x[2]) for x in ls if x[0] == "go2rtc" and x[3] in (P["API"], P["RTSP"]))
                  == [("tcp", LOOP), ("tcp", LOOP)], str(ls))
        sh(ROOT / "tools" / "test_rig.sh", "stop", env=RIG_ENV)

        # ------------------------------------------------------------------ phase 2: LAN on
        ok, msg, _ = rig_start({"SENTINEL_WEBRTC_BIND": "0.0.0.0"})
        check("phase 2: rig starts with the all-interfaces bind", ok, msg)
        if ok:
            root, _ = app_tree()
            tree = wait_go2rtc(root)
            ls = listeners(tree)
            got = as_roles(ls)
            print("MEASURED lan_on " + json.dumps(got))
            g = [x for x in ls if x[0] == "go2rtc"]
            check("phase 2: API and RTSP stay on loopback",
                  sorted((x[2]) for x in g if x[3] in (P["API"], P["RTSP"])) == [LOOP, LOOP], str(g))
            check("phase 2: WebRTC TCP is on a wildcard address",
                  any(x[1] == "tcp" and x[3] == P["WEBRTC"] and x[2] in ("*", "0.0.0.0", "::") for x in g), str(g))
            check("phase 2: WebRTC UDP is bound", any(x[1] == "udp" and x[3] == P["WEBRTC"] for x in g), str(g))
            check("phase 2: uvicorn stays on loopback", [x for x in ls if x[0] == "uvicorn"] == [("uvicorn", "tcp", LOOP, P["APP"])],
                  str(ls))
    finally:
        sh(ROOT / "tools" / "test_rig.sh", "stop", env=RIG_ENV)
        shutil.rmtree(RIG_DIR, ignore_errors=True)
        shutil.rmtree(scratch, ignore_errors=True)
        sh(ROOT / "tools" / "rig_lock.sh", "release")
    finish()


main()
