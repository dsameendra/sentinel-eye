#!/usr/bin/env python3
"""Loopback/LAN listener audit for Sentinel Eye macOS (U-24, AC-110).

Inspects active listening sockets via `lsof -nP -i` for a given set of PIDs (or
an app PID and its descendant tree) and validates them against
`tools/vectors/listeners.json`.

Usage:
  python3 tools/mac_it_loopback_audit.py --lan off --app-pid <PID>
  python3 tools/mac_it_loopback_audit.py --lan on --pids <PID> [<PID> ...] [--lan-ip 192.168.1.50]
"""
import argparse
import ipaddress
import json
import os
import re
import subprocess
import sys

VECTORS_PATH = os.path.join(os.path.dirname(os.path.abspath(__file__)), "vectors", "listeners.json")
LOOPBACK_HOSTS = {"127.0.0.1", "::1", "localhost"}
WILDCARD_HOSTS = {"*", "0.0.0.0", "::", "[::]"}


def load_vectors(path=VECTORS_PATH):
    if not os.path.isfile(path):
        raise FileNotFoundError(f"vectors file missing: {path}")
    with open(path, "r", encoding="utf-8") as fh:
        data = json.load(fh)
    if not isinstance(data, dict):
        raise ValueError(f"vectors file must be a JSON object: {path}")
    return data


def descendant_pids(root_pid):
    """Collect root_pid and all descendant PIDs via pgrep -P."""
    seen = set()
    stack = [int(root_pid)]
    while stack:
        pid = stack.pop()
        if pid in seen:
            continue
        seen.add(pid)
        proc = subprocess.run(
            ["pgrep", "-P", str(pid)],
            capture_output=True,
            text=True,
            check=False,
        )
        # pgrep exits 1 when a process has no children; >1 or stderr indicates failure.
        if proc.returncode not in (0, 1):
            detail = (proc.stderr or "").strip()
            raise RuntimeError(f"pgrep -P {pid} failed (rc={proc.returncode}): {detail}")
        for line in proc.stdout.splitlines():
            line = line.strip()
            if line.isdigit():
                stack.append(int(line))
    return sorted(seen)


def list_listeners(pids):
    """Return list of (command, proto, host, port) for sockets in LISTEN or UDP state."""
    if not pids:
        return []
    pid_arg = ",".join(str(p) for p in pids)
    proc = subprocess.run(
        ["lsof", "-nP", "-a", "-p", pid_arg, "-i"],
        capture_output=True,
        text=True,
        check=False,
    )
    # lsof exits 1 when no matching files/sockets exist; stderr may also contain permission/usage errors.
    if proc.returncode not in (0, 1):
        detail = (proc.stderr or "").strip()
        raise RuntimeError(f"lsof failed (rc={proc.returncode}): {detail}")
    if proc.returncode == 1 and proc.stderr.strip():
        raise RuntimeError(f"lsof error: {proc.stderr.strip()}")
    results = []
    for line in proc.stdout.splitlines()[1:]:
        parts = line.split()
        if len(parts) < 9:
            continue
        cmd = parts[0]
        proto = parts[7].lower()
        name = parts[8]
        state = parts[9] if len(parts) > 9 else ""
        if proto == "tcp" and state != "(LISTEN)":
            continue
        if proto == "udp" and "->" in name:
            continue
        host, port = split_host_port(name)
        if host is not None and port is not None:
            results.append((cmd, proto, host, port))
    return results


def split_host_port(endpoint):
    # Matches [::1]:1234, 127.0.0.1:8007, *:18555
    m = re.match(r"^\[([^\]]+)\]:(\d+|\*)$", endpoint)
    if m:
        return m.group(1), m.group(2)
    m = re.match(r"^([^:]+):(\d+|\*)$", endpoint)
    if m:
        return m.group(1), m.group(2)
    return None, None


def is_loopback(host):
    if host in LOOPBACK_HOSTS:
        return True
    try:
        return ipaddress.ip_address(host).is_loopback
    except ValueError:
        return False


def _matches_process(observed_cmd, expected_proc):
    obs = observed_cmd.lower()
    exp = expected_proc.lower()
    if obs == exp or obs.startswith(exp):
        return True
    # serve.py / uvicorn runs under Python binary name.
    if exp == "uvicorn" and obs.startswith("python"):
        return True
    return False


LAN_WEBRTC_PORT = "18555"


def _classify_role(cmd, proto, port, expected_entries):
    # Match role by process + protocol (+ fixed LAN WebRTC port for go2rtc TCP).
    if cmd.lower().startswith("python"):
        return "app"
    if proto == "udp":
        return "webrtc"
    if _matches_process(cmd, "go2rtc") and proto == "tcp" and str(port) == LAN_WEBRTC_PORT:
        return "webrtc"
    # For other go2rtc TCP listeners, caller may bind api/rtsp/webrtc on separate ports.
    candidates = [e[3] for e in expected_entries if _matches_process(cmd, e[0]) and e[1].lower() == proto]
    return candidates[0] if candidates else None


def audit(listeners, lan_mode, lan_ip=None, vectors=None, allow_empty=False):
    """Validate observed (cmd, proto, host, port) tuples for lan_mode ('off' or 'on').

    Returns (violations, checks_total).
    """
    violations = []
    checks = 0
    vectors = vectors or {}

    if not listeners:
        checks += 1
        if not allow_empty:
            violations.append("no listening sockets observed (pass --allow-empty if expected)")
        return violations, checks

    expected_entries = vectors.get("lan_off") or []
    if lan_mode == "off":
        checks += 1
        if not expected_entries:
            violations.append("vectors/listeners.json missing non-empty 'lan_off' list")
            return violations, checks

        for cmd, proto, host, port in listeners:
            checks += 1
            if host in WILDCARD_HOSTS:
                violations.append(f"wildcard listener with LAN off: {cmd} {proto} {host}:{port}")
                continue
            if not is_loopback(host):
                violations.append(f"non-loopback listener with LAN off: {cmd} {proto} {host}:{port}")
                continue

            matched = any(
                _matches_process(cmd, entry[0]) and entry[1].lower() == proto and entry[2] == host
                for entry in expected_entries
            )
            if not matched:
                violations.append(
                    f"listener not in vectors/listeners.json lan_off (cmd/proto/host): {cmd} {proto} {host}:{port}"
                )
    else:
        for cmd, proto, host, port in listeners:
            checks += 1
            if host in WILDCARD_HOSTS:
                violations.append(
                    f"wildcard listener with LAN on (AC-110 forbids wildcards): {cmd} {proto} {host}:{port}"
                )
                continue

            role = _classify_role(cmd, proto, port, expected_entries)
            if role is None:
                violations.append(f"unexpected listener process/protocol with LAN on: {cmd} {proto} {host}:{port}")
                continue

            if is_loopback(host):
                continue
            if lan_ip and host == lan_ip and role in ("app", "webrtc"):
                continue
            violations.append(
                f"unexpected non-loopback listener with LAN on (role={role}): {cmd} {proto} {host}:{port}"
            )

    return violations, checks


def self_test():
    """Deterministic self-test executed when invoked with no CLI arguments (CI)."""
    passed = 0
    total = 0

    def check(name, condition):
        nonlocal passed, total
        total += 1
        if condition:
            passed += 1
            print(f"PASS  {name}")
        else:
            print(f"FAIL  {name}", file=sys.stderr)

    # 1. load_vectors() loads tools/vectors/listeners.json and fails closed on missing file.
    vectors = load_vectors(VECTORS_PATH)
    check("load_vectors loads lan_off", isinstance(vectors.get("lan_off"), list) and len(vectors["lan_off"]) > 0)
    missing_raised = False
    try:
        load_vectors(os.path.join(os.path.dirname(VECTORS_PATH), "__does_not_exist__.json"))
    except FileNotFoundError:
        missing_raised = True
    check("load_vectors fails closed on missing file", missing_raised)

    # 2. Valid --lan off loopback listeners accepted.
    lan_off_ok = [
        ("go2rtc", "tcp", "127.0.0.1", "1984"),
        ("go2rtc", "tcp", "127.0.0.1", "8554"),
        ("go2rtc", "tcp", "127.0.0.1", "8555"),
        ("go2rtc", "udp", "127.0.0.1", "8555"),
        ("python3.14", "tcp", "127.0.0.1", "49200"),
    ]
    v, _ = audit(lan_off_ok, "off", vectors=vectors)
    check("lan off accepts valid loopback listeners", v == [])

    # 3. --lan off rejects wildcard, non-loopback, unexpected process, and zero listeners.
    v_wild, _ = audit([("go2rtc", "tcp", "0.0.0.0", "8555")], "off", vectors=vectors)
    check("lan off rejects 0.0.0.0 wildcard", len(v_wild) == 1)
    v_star, _ = audit([("go2rtc", "tcp", "*", "8555")], "off", vectors=vectors)
    check("lan off rejects * wildcard", len(v_star) == 1)
    v_proc, _ = audit([("rogue", "tcp", "127.0.0.1", "49200")], "off", vectors=vectors)
    check("lan off rejects unexpected process name", len(v_proc) == 1)
    v_empty, _ = audit([], "off", vectors=vectors)
    check("lan off rejects zero listeners", len(v_empty) == 1)
    v_empty_allowed, _ = audit([], "off", vectors=vectors, allow_empty=True)
    check("lan off allows zero listeners with allow_empty=True", v_empty_allowed == [])

    # 4. --lan on accepts 127.0.0.1 + configured lan_ip and rejects wrong host / wildcard.
    lan_ip = "192.168.1.50"
    lan_on_ok = [
        ("go2rtc", "tcp", "127.0.0.1", "1984"),
        ("go2rtc", "tcp", "127.0.0.1", "8554"),
        ("go2rtc", "tcp", lan_ip, "18555"),
        ("go2rtc", "udp", lan_ip, "18555"),
        ("python3.14", "tcp", "127.0.0.1", "18007"),
        ("python3.14", "tcp", lan_ip, "18007"),
    ]
    v_on_ok, _ = audit(lan_on_ok, "on", lan_ip=lan_ip, vectors=vectors)
    check("lan on accepts 127.0.0.1 and configured lan_ip", v_on_ok == [])
    v_on_wrong, _ = audit([("python3.14", "tcp", "10.0.0.9", "18007")], "on", lan_ip=lan_ip, vectors=vectors)
    check("lan on rejects unexpected non-loopback host", len(v_on_wrong) == 1)
    v_on_wild, _ = audit([("go2rtc", "tcp", "*", "18555")], "on", lan_ip=lan_ip, vectors=vectors)
    check("lan on rejects * wildcard", len(v_on_wild) == 1)

    print(f"{passed}/{total} passed")
    return 0 if passed == total else 1


def main(argv=None):
    effective_argv = sys.argv[1:] if argv is None else list(argv)
    if not effective_argv:
        return self_test()

    ap = argparse.ArgumentParser(description="Audit listening sockets for loopback/LAN policy (AC-110).")
    ap.add_argument("--lan", choices=("off", "on"), required=True, help="Expected LAN mode")
    ap.add_argument("--app-pid", type=int, help="Root app PID (descendants included)")
    ap.add_argument("--pids", type=int, nargs="*", default=[], help="Explicit PIDs to audit")
    ap.add_argument("--lan-ip", default=None, help="Allowed LAN interface IP when --lan on")
    ap.add_argument("--vectors", default=VECTORS_PATH, help="Path to listeners.json")
    ap.add_argument("--allow-empty", action="store_true", help="Do not fail when zero listeners are observed")
    args = ap.parse_args(effective_argv)

    try:
        vectors = load_vectors(args.vectors)
        pids = list(args.pids)
        if args.app_pid is not None:
            pids.extend(descendant_pids(args.app_pid))
        pids = sorted(set(pids))
        if not pids:
            print("mac_it_loopback_audit: no PIDs provided (--app-pid or --pids)", file=sys.stderr)
            return 2

        listeners = list_listeners(pids)
    except (OSError, ValueError, RuntimeError) as exc:
        print(f"FAIL {exc}", file=sys.stderr)
        return 1

    for cmd, proto, host, port in listeners:
        print(f"LISTENER {cmd} {proto} {host}:{port}")

    violations, checks = audit(
        listeners,
        args.lan,
        lan_ip=args.lan_ip,
        vectors=vectors,
        allow_empty=args.allow_empty,
    )
    passed = max(0, checks - len(violations))
    if violations:
        for v in violations:
            print(f"FAIL {v}", file=sys.stderr)
        print(f"{passed}/{checks} passed")
        return 1

    print(f"{passed}/{checks} passed (lan={args.lan}, listeners={len(listeners)})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
