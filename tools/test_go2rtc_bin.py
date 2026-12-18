"""Checks for the go2rtc path hook (docs/mac/SPEC.md H-2, AC-002) without a recorder or a real go2rtc.

SENTINEL_GO2RTC names an absolute executable (the Mac app bundles its own go2rtc). Unset (or the empty string), the
module keeps today's `go2rtc.BIN == ROOT / "bin" / "go2rtc"` and every spawn runs it. Set, `go2rtc.BIN == Path(value)`
and `Go2rtc._spawn` (the only spawn site: start, restart and the watchdog all go through it) runs it with
`-config <data>/go2rtc.yaml`. The same rule as app/binpath.py (U-04) decides what is valid: an absolute path to an
existing executable regular file with no whitespace in it (go2rtc splits exec strings on whitespace). Anything else makes
`import go2rtc` exit with "SENTINEL_GO2RTC must be an absolute path to an executable" and without echoing the value.

   .venv/bin/python3 tools/test_go2rtc_bin.py

Each case runs in a child interpreter (this file with --child) so the environment is read at a fresh import.
Popen is replaced by a recorder, so nothing is launched. Scratch data dir only; nothing touches data/.
"""
import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

PASS = []


def check(name, ok, extra=""):
    PASS.append(bool(ok))
    extra = " ".join(str(extra).split())[:160]
    print(("PASS " if ok else "FAIL ") + name + (f"  [{extra}]" if extra and not ok else ""))


HERE = Path(__file__).resolve()
ROOT = HERE.parent.parent
APP = ROOT / "app"
MSG = "SENTINEL_GO2RTC must be an absolute path to an executable"


def child(site):
    sys.path.insert(0, str(APP))
    import go2rtc
    out = {"bin": str(go2rtc.BIN), "bin_type": type(go2rtc.BIN).__name__}
    if site == "spawn":
        calls = []

        class FakeProc:
            def poll(self):
                return None

            def terminate(self):
                pass

            def wait(self, *a):
                pass

        def fake_popen(args, *a, **k):
            calls.append([str(x) for x in args])
            return FakeProc()
        go2rtc.subprocess.Popen = fake_popen
        from settings import Settings
        g = go2rtc.Go2rtc(lambda: Settings())
        g.up = lambda: True
        g._spawn()
        out["argv"] = calls
        out["config"] = str(go2rtc.CONFIG)
        out["data"] = str(go2rtc.DATA)
    print("RESULT:" + json.dumps(out))


def run_child(site, env_extra, scratch):
    env = {k: v for k, v in os.environ.items() if not k.startswith("SENTINEL_")}
    env.update(SENTINEL_DATA=str(scratch / "data"), PYTHONDONTWRITEBYTECODE="1")
    env.update(env_extra)
    r = subprocess.run([sys.executable, str(HERE), "--child", site], capture_output=True, text=True, env=env,
                       timeout=120, cwd=str(ROOT))
    line = [l for l in r.stdout.splitlines() if l.startswith("RESULT:")]
    res = json.loads(line[0][7:]) if r.returncode == 0 and line else None
    return res, r.returncode, r.stdout + r.stderr


def mk_exec(path, mode=0o755):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("#!/bin/sh\nexit 0\n")
    path.chmod(mode)
    return path


def main():
    scratch = Path(tempfile.mkdtemp(prefix="go2rtcbin-", dir="/private/tmp" if Path("/private/tmp").is_dir() else None))
    (scratch / "data").mkdir()
    fake = mk_exec(scratch / "fake" / "go2rtc-fake")
    default = str(ROOT / "bin" / "go2rtc")

    # ---- unset and empty: today's behaviour byte for byte
    for label, env in (("unset", {}), ("empty string", {"SENTINEL_GO2RTC": ""})):
        res, rc, out = run_child("spawn", env, scratch)
        check(f"{label}: import ok", res is not None, out[-300:])
        if not res:
            continue
        check(f"{label}: BIN is ROOT/bin/go2rtc", res["bin"] == default and res["bin_type"] in ("PosixPath", "Path"), res["bin"])
        check(f"{label}: spawn argv is [ROOT/bin/go2rtc, -config, <data>/go2rtc.yaml]",
              res["argv"] == [[default, "-config", res["config"]]], str(res["argv"]))

    # ---- set to an absolute executable: used for the spawn
    res, rc, out = run_child("spawn", {"SENTINEL_GO2RTC": str(fake)}, scratch)
    check("set: import ok", res is not None, out[-300:])
    if res:
        check("set: BIN equals the given path", res["bin"] == str(fake), res["bin"])
        check("set: BIN is a Path", res["bin_type"] in ("PosixPath", "Path"), res["bin_type"])
        check("set: spawn runs exactly [fake, -config, <data>/go2rtc.yaml]",
              res["argv"] == [[str(fake), "-config", res["config"]]], str(res["argv"]))
        check("set: config file lives under the scratch data dir", res["config"] == str(scratch / "data" / "go2rtc.yaml"),
              res["config"])

    # a symlink is used as given (the Mac supervisor passes a space-free symlink), not resolved
    link = scratch / "link" / "go2rtc"
    link.parent.mkdir()
    link.symlink_to(fake)
    res, rc, out = run_child("spawn", {"SENTINEL_GO2RTC": str(link)}, scratch)
    check("symlink: used as given, not resolved", bool(res) and res["bin"] == str(link) and
          res["argv"][0][0] == str(link), str(res and res["argv"]))

    # every spawn: restart goes through _spawn too, so the same executable is used again
    # (static check: go2rtc.py names the binary through BIN only, and no other module spawns go2rtc itself)
    src = (APP / "go2rtc.py").read_text()
    check("go2rtc.py spawns only through BIN", src.count("subprocess.Popen(") == 1 and "[str(BIN)," in src)
    others = [p.name for p in APP.glob("*.py") if p.name != "go2rtc.py" and
              ('"bin" / "go2rtc"' in p.read_text() or "bin/go2rtc" in p.read_text())]
    check("no other module hard-codes bin/go2rtc", not others, str(others))

    # ---- invalid values: exit with the message, value not echoed
    bad = {}
    bad["relative path"] = "bin/go2rtc"
    bad["bare name"] = "go2rtc"
    bad["missing file"] = str(scratch / "nope" / "go2rtc")
    bad["directory"] = str(scratch / "fake")
    bad["not executable"] = str(mk_exec(scratch / "noexec" / "go2rtc-noexec-marker", 0o644))
    bad["space in path"] = str(mk_exec(scratch / "sp ace" / "go2rtc-space-marker"))
    bad["tab in path"] = str(mk_exec(scratch / "tab\there" / "go2rtc-tab-marker"))
    bad["newline in path"] = str(mk_exec(scratch / "new\nline" / "go2rtc-nl-marker"))
    bad["no-break space in path"] = str(mk_exec(scratch / "nb\u00a0sp" / "go2rtc-nbsp-marker"))
    bad["whitespace only"] = " "
    bad["trailing space"] = str(fake) + " "
    for label, val in bad.items():
        res, rc, out = run_child("spawn", {"SENTINEL_GO2RTC": val}, scratch)
        check(f"invalid ({label}): import exits non-zero", res is None and rc != 0, f"rc={rc}")
        check(f"invalid ({label}): message names the variable and the rule", MSG in out, out[-200:])
        probe = val.strip() or None
        if label in ("relative path", "bare name"):
            probe = val
        # echo check on the distinctive part of the value (the directory or file name), not on the generic words
        marks = [m for m in ("go2rtc-noexec-marker", "go2rtc-space-marker", "go2rtc-tab-marker", "go2rtc-nl-marker",
                             "go2rtc-nbsp-marker", str(scratch), "bin/go2rtc") if m in val]
        if label == "bare name":
            marks = []
        check(f"invalid ({label}): value is not echoed", bool(marks) and not any(m in out for m in marks) or
              (not marks and "Traceback" not in out), f"marks={marks}")
        check(f"invalid ({label}): a clean exit message, not a traceback", "Traceback" not in out, out[-200:])

    ok = all(PASS)
    print(f"{sum(PASS)}/{len(PASS)} passed")
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    if len(sys.argv) > 2 and sys.argv[1] == "--child":
        child(sys.argv[2])
    else:
        main()
