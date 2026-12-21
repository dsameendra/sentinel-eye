"""Checks for the ffmpeg/ffprobe path hook (docs/mac/SPEC.md H-1, AC-001) without a recorder or a real ffmpeg.

SENTINEL_FFMPEG / SENTINEL_FFPROBE name absolute executables (the Mac app bundles its own). New module app/binpath.py
exposes FFMPEG and FFPROBE. Unset, every call site spawns the bare names "ffmpeg"/"ffprobe" exactly as before
(resolved from PATH); set, every call site in hwaccel, hikrelay (3), thumbnails, timebase and export (probe) uses the
given path as argv[0] and the rest of argv is unchanged. A relative, missing or non-executable value makes
`import binpath` exit with "SENTINEL_FFMPEG must be an absolute path to an executable", without echoing the path.
go2rtc.render_config gains an `ffmpeg:` / `bin:` block only when SENTINEL_FFMPEG is set. A static scan of app/ fails
if any module spawns a literal "ffmpeg"/"ffprobe" outside binpath.py.

   .venv/bin/python3 tools/test_binpath.py

Each call site runs in a child interpreter (this file with --child) so the environment is read at a fresh import,
against fake executables that log themselves; subprocess.Popen is wrapped to record the literal argv. Scratch data
dir only; nothing touches data/.
"""
import ast
import json
import os
import re
import shutil
import stat
import subprocess
import sys
import tempfile
from pathlib import Path

PASS = []


def check(name, ok, extra=""):
    PASS.append(bool(ok))
    print(("PASS " if ok else "FAIL ") + name + (f"  [{extra}]" if extra else ""))


HERE = Path(__file__).resolve()
ROOT = HERE.parent.parent
APP = ROOT / "app"
MSG = "SENTINEL_FFMPEG must be an absolute path to an executable"

# ---- golden for the unset case, taken from the code on main before the hook (a string literal on purpose)
GOLDEN_CONFIG = '''api:
  listen: "127.0.0.1:1984"
rtsp:
  listen: "127.0.0.1:8554"
webrtc:
  listen: ":8555"
  ice_servers: []
log:
  level: info

streams:
  c1_sub: "rtsp://u:p@192.0.2.10:554/Streaming/Channels/102"
  c1_main: "rtsp://u:p@192.0.2.10:554/Streaming/Channels/101"
  c1_main_h264: "ffmpeg:rtsp://u:p@192.0.2.10:554/Streaming/Channels/101#video=h264"
preload:
  c1_sub: video
'''
GOLDEN_WORKS_CPU = [
    "ffmpeg", "-v", "error", "-hide_banner", "-f", "lavfi", "-i", "testsrc2=size=640x360:rate=10", "-frames:v", "5",
    "-c:v", "libx264", "-preset", "veryfast", "-tune", "zerolatency", "-b:v", "5M", "-f", "null", "-"]
GOLDEN_PUSH_COPY_HEAD = ["ffmpeg", "-v", "error"]


# ====================================================================== child: one call site per process
def child(site):
    sys.path.insert(0, str(APP))
    rec = []
    orig_init = subprocess.Popen.__init__

    def init(self, args, *a, **k):
        cmd = [str(x) for x in args] if isinstance(args, (list, tuple)) else [str(args)]
        if os.path.basename(cmd[0]) in ("ffmpeg", "ffprobe"):   # not the interpreter's own helpers (platform -> file)
            rec.append(cmd)
        orig_init(self, args, *a, **k)
    subprocess.Popen.__init__ = init
    extra = {}

    import hwaccel
    hwaccel._current = ("cpu", None)   # never detect(): that would spawn ffmpeg on its own
    import hikrelay as h

    class FakeClient:
        codec = "h264"
        sdp = ""

        def __init__(self, *a, **k):
            pass

        def open(self):
            return self

        def close(self):
            pass

        def packets(self):
            yield b"pkt"

    class FakeDp:
        saw_ext = False

        def __init__(self, *a, **k):
            pass

        def feed(self, p):
            return [(0, b"\x65nal")]

    class FakeGate:
        def __init__(self, *a, **k):
            pass

        def feed(self, nal):
            return [nal]

    if site == "hwaccel":
        extra["works"] = hwaccel.works("cpu")
    elif site == "push_cmd":
        extra["copy"] = [str(x) for x in h.ffmpeg_push_cmd("h264", 25, "rtsp://127.0.0.1/o", False)]
        extra["transcode"] = [str(x) for x in h.ffmpeg_push_cmd("hevc", 25, "rtsp://127.0.0.1/o", True)]
    elif site == "relay_probe":
        h.RtspClient, h.Depacketizer, h.make_aes = FakeClient, FakeDp, lambda k: None
        h.collect = lambda client, dp, secs, want, **k: ([b"\x65nal"], [0, 3600])
        h.measure_fps = lambda stamps: 25
        h.is_param_nal = lambda codec, nal: False
        conn = dict(host="192.0.2.1", port=554, http_port=80, user="u", pw="p", encrypted=False, key="")
        extra["probe"] = h.probe(conn, "/x", seconds=1)
    elif site == "timebase":
        import timebase
        timebase.h.RtspClient, timebase.h.Depacketizer = FakeClient, FakeDp
        timebase.h.StartGate, timebase.h.make_aes = FakeGate, lambda k: None
        conn = dict(host="192.0.2.1", port=554, user="u", pw="p", encrypted=False, key="")
        timebase._decode_frames(conn, "/x", seconds=1)
    elif site == "thumbnails":
        import datetime
        import coverage
        import db
        import playback_session as psess
        import thumbnails
        frame = psess.Frame(0, True, b"\x00\x00\x00\x01\x65x", {"time_source": "rtp", "codec": "h264"}, False)

        class FakeReader:
            def __init__(self, *a, **k):
                import queue
                self.q = queue.Queue()
                self.q.put(frame)

            def start(self):
                pass

            def stop(self):
                pass
        psess.PlaybackReader = FakeReader
        psess.calibration_for_time = lambda ch, t: 0.0
        coverage.not_recorded = lambda *a, **k: False
        db.write = lambda *a, **k: None
        h.conn_of = lambda s: {}
        h.playback_path = lambda ch, o: "/x"
        ev = dict(id="evt1", channel="c1", start_utc="2026-01-01T00:00:00+00:00", end_utc="2026-01-01T00:00:04+00:00")
        try:
            thumbnails._generate(ev, {}, "", 0)
        except Exception as e:   # the fake ffmpeg writes no JPEG; only the spawn matters here
            extra["error"] = type(e).__name__
    elif site == "export":
        import export
        extra["dims"] = list(export._probe_dimensions(b"\x00\x00\x00\x01\x65x", "h264"))
    elif site == "config":
        import go2rtc
        from settings import Channel, Connection, Settings
        s = Settings(connection=Connection(host="192.0.2.10", username="u", password="p"),
                     channels=[Channel(id="c1", channel=1)])
        extra["config"] = go2rtc.render_config(s)
    elif site == "values":
        import binpath
        extra["ffmpeg"], extra["ffprobe"] = binpath.FFMPEG, binpath.FFPROBE
        extra["types"] = [type(binpath.FFMPEG).__name__, type(binpath.FFPROBE).__name__]
    print("RESULT:" + json.dumps({"argv": rec, **extra}))


# ====================================================================== parent helpers
def fake(path, logfile, out=""):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(f'#!/bin/sh\necho "$0" >> "{logfile}"\n' + (f"echo '{out}'\n" if out else "exit 0\n"))
    path.chmod(0o755)


def run_child(site, env_extra, scratch, pathdir):
    env = {k: v for k, v in os.environ.items()
           if not k.startswith("SENTINEL_") and k not in ("FFMPEG", "FFPROBE")}
    env.update(SENTINEL_DATA=str(scratch / "data"), HIKRELAY_FFLOG="error",
               PATH=str(pathdir) + os.pathsep + env.get("PATH", ""), PYTHONDONTWRITEBYTECODE="1")
    env.update(env_extra)
    r = subprocess.run([sys.executable, str(HERE), "--child", site], capture_output=True, text=True, env=env,
                       timeout=120, cwd=str(ROOT))
    line = [l for l in r.stdout.splitlines() if l.startswith("RESULT:")]
    if r.returncode != 0 or not line:
        return None, (r.stdout + r.stderr)[-600:]
    return json.loads(line[0][7:]), ""


def norm(argv):
    return [re.sub(r"tmp[A-Za-z0-9_]{6,10}", "TMP", a) for a in argv]


def read_log(p):
    return p.read_text().split() if p.exists() else []


def static_violations(source, fname="<src>"):
    """Literal "ffmpeg"/"ffprobe" (or "ffmpeg -v ..." shell text) anywhere as a string constant."""
    bad = []
    for n in ast.walk(ast.parse(source)):
        if isinstance(n, ast.Constant) and isinstance(n.value, str) and re.fullmatch(r"(ffmpeg|ffprobe)(\s.*)?", n.value, re.S):
            bad.append(f"{fname}:{n.lineno}")
    return bad


def imports_binpath(source):
    for n in ast.walk(ast.parse(source)):
        if isinstance(n, ast.Import) and any(a.name == "binpath" for a in n.names):
            return True
        if isinstance(n, ast.ImportFrom) and n.module == "binpath":
            return True
    return False


# ====================================================================== main
SITES = {   # site -> expected tool names spawned via Popen, in order
    "hwaccel": ["ffmpeg"], "relay_probe": ["ffprobe", "ffmpeg"], "timebase": ["ffmpeg"],
    "thumbnails": ["ffmpeg"], "export": ["ffprobe"],
}


def main():
    scratch = Path(tempfile.mkdtemp(prefix="se-binpath-"))
    try:
        pathdir, bundle = scratch / "onpath", scratch / "bundle" / "bin"
        plog, blog = scratch / "path.log", scratch / "bundle.log"
        fake(pathdir / "ffmpeg", plog)
        fake(pathdir / "ffprobe", plog, "{}")
        fake(bundle / "ffmpeg", blog)
        fake(bundle / "ffprobe", blog, "{}")
        ff, fp = str(bundle / "ffmpeg"), str(bundle / "ffprobe")
        setenv = {"SENTINEL_FFMPEG": ff, "SENTINEL_FFPROBE": fp}

        # ---- static scan of app/
        files = sorted(p for p in APP.rglob("*.py") if p.name != "binpath.py")
        found = []
        for p in files:
            found += static_violations(p.read_text(), str(p.relative_to(ROOT)))
        check("static: no literal \"ffmpeg\"/\"ffprobe\" spawn outside binpath.py", not found, ", ".join(found))
        check("static scanner flags a bare list argv", bool(static_violations('subprocess.run(["ffmpeg", "-i", x])')))
        check("static scanner flags a bare ffprobe in a tuple", bool(static_violations('Popen(("ffprobe", "-v"))')))
        check("static scanner flags a shell string", bool(static_violations('os.system("ffmpeg -i a b")')))
        check("static scanner allows binpath use and go2rtc ffmpeg: sources",
              not static_violations('run([binpath.FFMPEG, "-v"]); f"ffmpeg:{u}#video=h264"; x = "ffmpeg:rtsp://a"'))
        for mod in ("hwaccel", "hikrelay", "thumbnails", "timebase", "export", "go2rtc"):
            check(f"static: app/{mod}.py imports binpath", imports_binpath((APP / f"{mod}.py").read_text()))

        # ---- unset: today's behaviour, bare names resolved from PATH
        unset = {}
        for site, tools in SITES.items():
            res, err = run_child(site, {}, scratch, pathdir)
            unset[site] = res
            argv0 = [a[0] for a in res["argv"]] if res else None
            check(f"unset/{site}: argv[0] is the bare name(s) {tools}", argv0 == tools, err or argv0)
        before = len(read_log(plog))
        check("unset: the bare names ran the executables found on PATH", before == 6, before)
        res, err = run_child("hwaccel", {}, scratch, pathdir)
        check("unset/hwaccel: full argv byte-for-byte as before", res and res["argv"] == [GOLDEN_WORKS_CPU],
              err or (res and res["argv"]))
        res, err = run_child("push_cmd", {}, scratch, pathdir)
        unset["push_cmd"] = res
        check("unset/hikrelay.ffmpeg_push_cmd: argv[0] 'ffmpeg', head as before (copy and transcode)",
              res and res["copy"][:3] == GOLDEN_PUSH_COPY_HEAD and res["transcode"][:3] == GOLDEN_PUSH_COPY_HEAD
              and all(isinstance(a, str) for a in res["copy"]), err or (res and res["copy"][:3]))
        res, err = run_child("values", {}, scratch, pathdir)
        check("unset: binpath.FFMPEG == 'ffmpeg' and FFPROBE == 'ffprobe' (plain str)",
              res and res["ffmpeg"] == "ffmpeg" and res["ffprobe"] == "ffprobe" and res["types"] == ["str", "str"],
              err or res)
        res, err = run_child("config", {}, scratch, pathdir)
        check("unset: render_config equals the golden from main (no ffmpeg: block)", res and res["config"] == GOLDEN_CONFIG,
              err or (res and res["config"][:80]))
        unset_config = res["config"] if res else ""

        # ---- set: every call site executes the given path as argv[0]
        for log in (plog, blog):
            log.write_text("")
        for site, tools in SITES.items():
            res, err = run_child(site, setenv, scratch, pathdir)
            want = [ff if t == "ffmpeg" else fp for t in tools]
            argv0 = [a[0] for a in res["argv"]] if res else None
            check(f"set/{site}: argv[0] is the configured path(s)", argv0 == want, err or argv0)
            if res and unset.get(site):
                same = [norm(a[1:]) for a in res["argv"]] == [norm(a[1:]) for a in unset[site]["argv"]]
                check(f"set/{site}: rest of argv identical to unset", same)
        ran = read_log(blog)
        check("set: the configured fake executables really ran", ran.count(ff) >= 4 and ran.count(fp) >= 2, ran)
        check("set: nothing was resolved from PATH", read_log(plog) == [], read_log(plog))
        res, err = run_child("push_cmd", setenv, scratch, pathdir)
        check("set/hikrelay.ffmpeg_push_cmd: argv[0] configured, rest unchanged (copy and transcode)",
              res and res["copy"][0] == ff and res["transcode"][0] == ff and unset.get("push_cmd")
              and res["copy"][1:] == unset["push_cmd"]["copy"][1:]
              and res["transcode"][1:] == unset["push_cmd"]["transcode"][1:], err or (res and res["copy"][:2]))
        res, err = run_child("values", setenv, scratch, pathdir)
        check("set: binpath.FFMPEG / FFPROBE equal the given paths",
              res and str(res["ffmpeg"]) == ff and str(res["ffprobe"]) == fp, err or res)
        res, err = run_child("values", {"SENTINEL_FFMPEG": ff}, scratch, pathdir)
        check("only FFMPEG set: FFPROBE stays 'ffprobe'", res and str(res["ffmpeg"]) == ff and res["ffprobe"] == "ffprobe",
              err or res)
        res, err = run_child("values", {"SENTINEL_FFPROBE": fp}, scratch, pathdir)
        check("only FFPROBE set: FFMPEG stays 'ffmpeg'", res and res["ffmpeg"] == "ffmpeg" and str(res["ffprobe"]) == fp,
              err or res)

        # ---- go2rtc config
        res, err = run_child("config", setenv, scratch, pathdir)
        cfg = res["config"] if res else ""
        block = f'ffmpeg:\n  bin: "{ff}"\n'
        check("set: render_config has the ffmpeg: / bin: block", block in cfg, err or cfg[:120])
        check("set: render_config otherwise equals the unset golden", cfg.replace(block, "", 1) == unset_config)
        res, err = run_child("config", {"SENTINEL_FFPROBE": fp}, scratch, pathdir)
        check("only FFPROBE set: render_config has no ffmpeg: block", res and res["config"] == GOLDEN_CONFIG, err)

        # ---- invalid values: import binpath exits with the message, never echoing the path
        notexec = scratch / "plain"
        notexec.write_text("#!/bin/sh\n")
        notexec.chmod(0o644)
        adir = scratch / "adir"
        adir.mkdir()
        cases = {"relative": "relbin/ffmpeg-qx7", "bare name": "ffmpeg-qx7z", "missing": str(scratch / "nope" / "ffmpeg-secretname"),
                 "not executable": str(notexec), "directory": str(adir)}
        for var in ("SENTINEL_FFMPEG", "SENTINEL_FFPROBE"):
            for label, val in cases.items():
                env = {k: v for k, v in os.environ.items() if not k.startswith("SENTINEL_")}
                env.update(SENTINEL_DATA=str(scratch / "data"), PYTHONDONTWRITEBYTECODE="1", **{var: val})
                r = subprocess.run([sys.executable, "-c", "import sys; sys.path.insert(0, 'app'); import binpath"],
                                   capture_output=True, text=True, env=env, cwd=str(ROOT), timeout=60)
                out = r.stdout + r.stderr
                check(f"invalid {var} ({label}): import exits non-zero",
                      r.returncode != 0 and "ModuleNotFoundError" not in out, r.returncode)
                check(f"invalid {var} ({label}): says it must be an absolute path to an executable",
                      "must be an absolute path to an executable" in out, out[-200:])
                check(f"invalid {var} ({label}): the supplied value is not echoed",
                      val not in out and Path(val).name not in out, "value echoed")
        env = {k: v for k, v in os.environ.items() if not k.startswith("SENTINEL_")}
        env.update(SENTINEL_DATA=str(scratch / "data"), PYTHONDONTWRITEBYTECODE="1", SENTINEL_FFMPEG=cases["relative"])
        r = subprocess.run([sys.executable, "-c", "import sys; sys.path.insert(0, 'app'); import binpath"],
                           capture_output=True, text=True, env=env, cwd=str(ROOT), timeout=60)
        check(f"invalid SENTINEL_FFMPEG: exact message '{MSG}'", MSG in (r.stdout + r.stderr), (r.stdout + r.stderr)[-200:])
    finally:
        shutil.rmtree(scratch, ignore_errors=True)

    print(f"\n{sum(PASS)}/{len(PASS)} passed")
    sys.exit(0 if all(PASS) else 1)


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "--child":
        child(sys.argv[2])
    else:
        main()
