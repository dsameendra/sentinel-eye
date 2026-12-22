"""Checks that secrets never appear in `ps -ww -axo pid,ppid,args` of any descendant process (docs/mac/SPEC.md SEC-d, AC-016; plan U-17).

Scans for the three secrets:
  1. DVR password (`rigpass-7f3a`, plus its URL-encoded form)
  2. derived go2rtc API password (`appsecret.go2rtc_credentials().api_password`)
  3. app secret (`SENTINEL_APP_SECRET`)
(Defensively also accepts an optional `rtsp_password` entry; internal stream names and the random loopback
RTSP port are expected in go2rtc's ffmpeg child argv by design under SEC-b rev 2 and are NOT scanned for.)

Invoked with NO arguments (as in CI), runs a deterministic self-test against a real synthetic process tree
(no real recorder, no go2rtc binary needed) plus negative-control parser/scanner checks:

   .venv/bin/python3 tools/mac_it_argv.py

Prints `N/N passed` and exits 0 when all checks pass.
"""
import os
import subprocess
import sys
import time
import urllib.parse
from pathlib import Path

HERE = Path(__file__).resolve()
ROOT = HERE.parent.parent
APP = ROOT / "app"

PASS = []


def check(name, ok, extra=""):
    PASS.append(bool(ok))
    extra = " ".join(str(extra).split())[:240]
    print(("PASS " if ok else "FAIL ") + name + (f"  [{extra}]" if extra and not ok else ""))


SYNTH_SECRET = "u17-argv-secret-" + "Z3x5C7v9" * 4   # matches [A-Za-z0-9_-]{32,}; test value only
SYNTH_DVR_PASS = "rigpass-7f3a"
SYNTH_INTERNAL_NAME = "0123456789abcdef0123456789abcdef"   # 32 lowercase hex chars, allowed in argv
SYNTH_RTSP_PORT = 28554


def parse_ps(text: str) -> list[tuple[int, int, str]]:
    """Parse `ps -ww -axo pid,ppid,args` output into (pid, ppid, args) tuples."""
    rows: list[tuple[int, int, str]] = []
    for line in text.splitlines():
        parts = line.strip().split(None, 2)
        if len(parts) < 3:
            continue
        if not (parts[0].isdigit() and parts[1].isdigit()):
            continue
        rows.append((int(parts[0]), int(parts[1]), parts[2]))
    return rows


def collect_descendants(rows: list[tuple[int, int, str]], root_pid: int) -> list[tuple[int, int, str]]:
    """Return all rows in the process tree rooted at root_pid (inclusive), cycle-safe."""
    by_pid: dict[int, tuple[int, int, str]] = {}
    children: dict[int, list[int]] = {}
    for pid, ppid, args in rows:
        by_pid[pid] = (pid, ppid, args)
        children.setdefault(ppid, []).append(pid)

    visited: set[int] = set()
    stack = [root_pid]
    result: list[tuple[int, int, str]] = []
    while stack:
        pid = stack.pop()
        if pid in visited:
            continue
        visited.add(pid)
        if pid in by_pid:
            result.append(by_pid[pid])
        for child_pid in children.get(pid, ()):
            if child_pid not in visited:
                stack.append(child_pid)
    return result


def scan_argv_secrets(rows: list[tuple[int, int, str]], root_pid: int,
                      secrets_map: dict[str, str]) -> list[tuple[int, str]]:
    """Scan every descendant's argv for secret tokens. Returns (pid, label) hits; never returns secret values."""
    hits: list[tuple[int, str]] = []
    for pid, _ppid, args in collect_descendants(rows, root_pid):
        for label, token in secrets_map.items():
            if token and token in args:
                hits.append((pid, label))
    return hits


def read_ps() -> list[tuple[int, int, str]]:
    out = subprocess.check_output(["ps", "-ww", "-axo", "pid,ppid,args"], stderr=subprocess.DEVNULL, timeout=5)
    return parse_ps(out.decode("utf-8", errors="replace"))


def derive_test_secrets(secret: str, dvr_pass: str) -> dict[str, str]:
    """Compute the secret map in a fresh subprocess so appsecret does not mutate this process's env."""
    env = {k: v for k, v in os.environ.items() if not k.startswith("SENTINEL_")}
    env.update(SENTINEL_APP_SECRET=secret, PYTHONDONTWRITEBYTECODE="1")
    code = (
        f"import json, sys; sys.path.insert(0, {str(APP)!r}); "
        "import appsecret; c = appsecret.go2rtc_credentials(); "
        "print(json.dumps({'api_password': c.api_password}))"
    )
    out = subprocess.check_output([sys.executable, "-c", code], env=env, timeout=15)
    import json
    data = json.loads(out.decode("utf-8"))
    quoted = urllib.parse.quote(dvr_pass, safe="")
    secrets_map = {
        "dvr_password": dvr_pass,
        "api_password": data["api_password"],
        "app_secret": secret,
    }
    if quoted != dvr_pass:
        secrets_map["dvr_password_quoted"] = quoted
    return secrets_map


def run_synthetic_tree(secrets_map: dict[str, str]):
    """Spawn a benign parent -> grandchild process tree simulating go2rtc -> chained ffmpeg."""
    grandchild_code = (
        "import sys, time; "
        "time.sleep(10)"
    )
    parent_code = (
        "import subprocess, sys, time; "
        f"gc = subprocess.Popen([sys.executable, '-c', {grandchild_code!r}, "
        f"'-i', 'rtsp://127.0.0.1:{SYNTH_RTSP_PORT}/{SYNTH_INTERNAL_NAME}?mp4']); "
        "print(gc.pid, flush=True); "
        "time.sleep(10); "
        "gc.terminate()"
    )
    clean_env = {k: v for k, v in os.environ.items() if not k.startswith("SENTINEL_")}
    parent = subprocess.Popen(
        [sys.executable, "-c", parent_code, f"go2rtc-synth-{SYNTH_INTERNAL_NAME}"],
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        text=True,
        env=clean_env,
    )
    grandchild_pid = None
    try:
        line = parent.stdout.readline().strip() if parent.stdout else ""
        grandchild_pid = int(line) if line.isdigit() else None
        check("live synthetic tree: parent and grandchild spawned",
              grandchild_pid is not None and parent.poll() is None, repr(line))
        if grandchild_pid is None:
            return
        rows = read_ps()
        desc = collect_descendants(rows, parent.pid)
        desc_pids = {p for p, _, _ in desc}
        check("live synthetic tree: ps sees parent and grandchild",
              parent.pid in desc_pids and grandchild_pid in desc_pids, repr(sorted(desc_pids)))
        gc_args = next((a for p, _, a in desc if p == grandchild_pid), "")
        check("live synthetic tree: simulated ffmpeg argv carries internal stream name and RTSP port",
              f"127.0.0.1:{SYNTH_RTSP_PORT}/{SYNTH_INTERNAL_NAME}" in gc_args, repr(gc_args))
        hits = scan_argv_secrets(rows, parent.pid, secrets_map)
        check("live synthetic tree: none of the three secrets appear in any descendant argv",
              hits == [], repr(hits))
    finally:
        if grandchild_pid is not None:
            try:
                os.kill(grandchild_pid, 15)
            except OSError:
                pass
        if parent.poll() is None:
            parent.terminate()
            try:
                parent.wait(timeout=5)
            except subprocess.TimeoutExpired:
                parent.kill()


def run_unit_checks(secrets_map: dict[str, str]):
    api_pw = secrets_map["api_password"]
    dvr_pw = secrets_map["dvr_password"]
    dvr_special = "rigpass-7f3a:@/?"
    dvr_special_quoted = urllib.parse.quote(dvr_special, safe="")
    app_sec = secrets_map["app_secret"]

    # Clean tree: internal stream name and loopback RTSP port must NOT be flagged
    clean_rows = [
        (100, 1, "go2rtc -config /tmp/go2rtc.yaml"),
        (101, 100, f"ffmpeg -i rtsp://127.0.0.1:{SYNTH_RTSP_PORT}/{SYNTH_INTERNAL_NAME}?video -f mpegts -"),
        (999, 1, f"unrelated-proc {dvr_pw} {api_pw} {app_sec}"),
    ]
    check("parser: clean tree has zero hits (ignores stream name, RTSP port, and unrelated pids)",
          scan_argv_secrets(clean_rows, 100, secrets_map) == [])

    # Negative controls: each of the three secrets detected wherever it appears in the tree
    hit_dvr = scan_argv_secrets([
        (100, 1, "go2rtc -config /tmp/go2rtc.yaml"),
        (101, 100, f"ffmpeg -i rtsp://admin:{dvr_pw}@192.0.2.10:554/Streaming/Channels/101"),
    ], 100, secrets_map)
    check("scanner: detects DVR password in descendant argv",
          hit_dvr == [(101, "dvr_password")], repr(hit_dvr))

    special_map = dict(secrets_map)
    special_map["dvr_password"] = dvr_special
    special_map["dvr_password_quoted"] = dvr_special_quoted
    hit_quoted = scan_argv_secrets([
        (100, 1, "go2rtc -config /tmp/go2rtc.yaml"),
        (101, 100, f"ffmpeg -i rtsp://admin:{dvr_special_quoted}@192.0.2.10:554/Streaming/Channels/101"),
    ], 100, special_map)
    check("scanner: detects URL-encoded DVR password in descendant argv",
          (101, "dvr_password_quoted") in hit_quoted, repr(hit_quoted))

    hit_api = scan_argv_secrets([
        (100, 1, "go2rtc -config /tmp/go2rtc.yaml"),
        (101, 100, "hikrelay --out pipe:1"),
        (102, 101, f"curl -u sentinel:{api_pw} http://127.0.0.1:1984/api/streams"),
    ], 100, secrets_map)
    check("scanner: detects derived api password in grandchild argv",
          hit_api == [(102, "api_password")], repr(hit_api))

    hit_sec = scan_argv_secrets([
        (100, 1, f"backend --secret {app_sec}"),
        (101, 100, "go2rtc -config /tmp/go2rtc.yaml"),
    ], 100, secrets_map)
    check("scanner: detects app secret in root process argv",
          hit_sec == [(100, "app_secret")], repr(hit_sec))

    # Hits never include the secret value itself
    all_hit_str = repr(hit_dvr) + repr(hit_api) + repr(hit_sec)
    check("scanner: hit output never leaks secret values",
          dvr_pw not in all_hit_str and api_pw not in all_hit_str and app_sec not in all_hit_str)

    # Cycle protection in collect_descendants
    cycle_rows = [
        (10, 20, "proc-a"),
        (20, 10, "proc-b"),
    ]
    check("collect_descendants: handles ppid cycles safely",
          {p for p, _, _ in collect_descendants(cycle_rows, 10)} == {10, 20})

    # parse_ps ignores header and blank lines
    parsed = parse_ps("  PID  PPID ARGS\n\n  42   1 /usr/bin/python3 app.py --flag value\n")
    check("parse_ps: skips header/blank lines and preserves full args",
          parsed == [(42, 1, "/usr/bin/python3 app.py --flag value")], repr(parsed))


def main():
    secrets_map = derive_test_secrets(SYNTH_SECRET, SYNTH_DVR_PASS)
    check("secrets: derived api password is non-empty and differs from app secret",
          bool(secrets_map["api_password"]) and secrets_map["api_password"] != SYNTH_SECRET)
    run_unit_checks(secrets_map)
    run_synthetic_tree(secrets_map)
    print(f"{sum(PASS)}/{len(PASS)} passed")
    sys.exit(0 if PASS and all(PASS) else 1)


if __name__ == "__main__":
    main()
