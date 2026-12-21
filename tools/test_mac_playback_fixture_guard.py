"""U-03 / AC-433: `tools/mac_playback_fixture.py --data-dir X` must never adopt a directory that is not its own.

   .venv/bin/python3 tools/test_mac_playback_fixture_guard.py

Rule (orchestrator decision on the red-team report): refuse (exit non-zero, no READY on stdout) when X exists, is
non-empty and has no `.sentinel-fixture` marker file; refuse BEFORE creating or changing anything (the check runs
before makedirs); a directory holding settings.json is refused. An empty existing directory, or one with the marker,
is accepted. Scratch dirs only, never the repo `data/`.
"""
import os
import signal
import subprocess
import sys
import tempfile
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
FIXTURE = os.path.join(ROOT, "tools", "mac_playback_fixture.py")
FAILED = []


def check(name, ok, extra=""):
    print(("PASS " if ok else "FAIL ") + name + (f"  [{extra}]" if extra and not ok else ""), flush=True)
    if not ok:
        FAILED.append(name)


def snapshot(d):
    out = {}
    for dp, _, fs in os.walk(d):
        for f in fs:
            p = os.path.join(dp, f)
            out[os.path.relpath(p, d)] = open(p, "rb").read()
    return out


def run(data_dir, wait=25):
    """Start the fixture; return (exit code or None if still running, stdout text). Stops it if it is up."""
    p = subprocess.Popen([sys.executable, FIXTURE, "--mode", "no-accounts", "--data-dir", data_dir],
                         stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, cwd=ROOT)
    out, code, end = "", None, time.time() + wait
    import select
    fd = p.stdout.fileno()   # raw reads: a buffered readline would strand READY behind select()
    while time.time() < end:
        code = p.poll()
        if select.select([fd], [], [], 0.2)[0]:
            d = os.read(fd, 4096)
            if not d:
                code = p.wait()
                break
            out += d.decode()
            if "READY" in out:
                code = None
                break
        elif code is not None:
            break
    if p.poll() is None:
        p.send_signal(signal.SIGTERM)
        try:
            p.wait(5)
        except subprocess.TimeoutExpired:
            p.kill()
        code = None
    return code, out


with tempfile.TemporaryDirectory(prefix="se-guard-") as tmp:
    foreign = os.path.join(tmp, "foreign")
    os.makedirs(foreign)
    open(os.path.join(foreign, "notes.txt"), "w").write("keep me")
    before = snapshot(foreign)
    code, out = run(foreign)
    check("a non-empty directory without the marker is refused (non-zero exit)", code not in (None, 0), f"code={code}")
    check("no READY is printed for it", "READY" not in out, out)
    check("it is left exactly as it was (nothing created, nothing changed)", snapshot(foreign) == before and
          sorted(os.listdir(foreign)) == ["notes.txt"], str(os.listdir(foreign)))

    real = os.path.join(tmp, "realdata")
    os.makedirs(real)
    open(os.path.join(real, "settings.json"), "w").write('{"connection": "x"}')
    before = snapshot(real)
    code, out = run(real)
    check("a directory containing settings.json is refused", code not in (None, 0) and "READY" not in out, f"code={code} out={out}")
    check("settings.json is untouched and nothing was added", snapshot(real) == before and
          sorted(os.listdir(real)) == ["settings.json"], str(os.listdir(real)))

    empty = os.path.join(tmp, "empty")
    os.makedirs(empty)
    code, out = run(empty)
    check("an empty existing directory is accepted (READY printed)", "READY" in out, out)

    marked = os.path.join(tmp, "marked")
    os.makedirs(marked)
    open(os.path.join(marked, ".sentinel-fixture"), "w").write("")
    open(os.path.join(marked, "leftover.txt"), "w").write("from an earlier run")
    code, out = run(marked)
    check("a non-empty directory with the .sentinel-fixture marker is accepted", "READY" in out, out)

print()
print("FAILED: " + ", ".join(FAILED) if FAILED else "all passed")
sys.exit(1 if FAILED else 0)
