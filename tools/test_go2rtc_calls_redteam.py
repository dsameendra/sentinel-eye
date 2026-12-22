"""Companion red-team regression tests for backend go2rtc unix socket calls and /ws signalling filter (U-16).

Covers U-16 red-team audit findings:
  - M1: _is_allowed_ice_candidate rejects embedded CR/LF/NUL, trailing tokens/raddr/rport,
        invalid component (not 1/2), non-integer or out-of-range priority (uint32),
        and invalid port (outside 1..65535).
  - M2: _is_allowed_ice_candidate .local mDNS hostname validation (reject multi-label,
        empty labels, NUL bytes, trailing dot, attacker suffix; accept single-label
        RFC 6762 / UUIDv4 .local hostname).
  - M3: _strip_sdp_candidates strips leading-whitespace a=candidate: lines and
        a=remote-candidates: lines while preserving v=0, media lines,
        a=end-of-candidates, and line endings.
  - L6: _parse_ws_client_message rejects NUL bytes in value.
  - L7: _UnixHTTPConnection.connect() explicitly closes the created socket on failure.

Pure Python, scratch SENTINEL_DATA dirs only; never touches data/ or real go2rtc.

   .venv/bin/python3 tools/test_go2rtc_calls_redteam.py
"""
import json
import os
import socket
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve()
ROOT = HERE.parent.parent
APP = ROOT / "app"

PEER_LAN_IP = "192.168.1.50"

PASS = []


def check(name: str, ok: bool, extra: str = ""):
    PASS.append(bool(ok))
    extra = " ".join(str(extra).split())[:260]
    print(("PASS " if ok else "FAIL ") + name + (f"  [{extra}]" if extra and not ok else ""))


def test_m1_ice_candidate_strict(server):
    fn = server._is_allowed_ice_candidate

    # Positive controls
    valid_cases = [
        ("M1 valid host UDP component 1", f"candidate:1 1 UDP 2122260223 {PEER_LAN_IP} 54321 typ host"),
        ("M1 valid host UDP component 2", f"candidate:1 2 UDP 2122260223 {PEER_LAN_IP} 54321 typ host"),
        ("M1 valid priority min (0)", f"candidate:1 1 UDP 0 {PEER_LAN_IP} 54321 typ host"),
        ("M1 valid priority max (uint32)", f"candidate:1 1 UDP 4294967295 {PEER_LAN_IP} 54321 typ host"),
        ("M1 valid port min (1)", f"candidate:1 1 UDP 2122260223 {PEER_LAN_IP} 1 typ host"),
        ("M1 valid port max (65535)", f"candidate:1 1 UDP 2122260223 {PEER_LAN_IP} 65535 typ host"),
    ]
    for label, cand in valid_cases:
        got = fn(cand, PEER_LAN_IP)
        check(label, got is True, f"cand={cand!r} got={got!r}")

    # Negative controls: control chars, trailing tokens, bad component/priority/port
    reject_cases = [
        (
            "M1 reject embedded CRLF",
            f"candidate:1 1 UDP 2122260223 {PEER_LAN_IP} 54321 typ host\r\na=candidate:2 1 UDP 1 127.0.0.1 8007 typ host",
        ),
        (
            "M1 reject embedded CR",
            f"candidate:1 1 UDP 2122260223 {PEER_LAN_IP} 54321 typ host\ra=candidate:2 1 UDP 1 127.0.0.1 8007 typ host",
        ),
        (
            "M1 reject embedded LF",
            f"candidate:1 1 UDP 2122260223 {PEER_LAN_IP} 54321 typ host\na=candidate:2 1 UDP 1 127.0.0.1 8007 typ host",
        ),
        (
            "M1 reject embedded NUL",
            f"candidate:1 1 UDP 2122260223 {PEER_LAN_IP} 54321 typ host\x00evil",
        ),
        (
            "M1 reject trailing typ srflx raddr/rport",
            f"candidate:1 1 UDP 2122260223 {PEER_LAN_IP} 54321 typ host typ srflx raddr 127.0.0.1 rport 8007",
        ),
        (
            "M1 reject trailing raddr/rport",
            f"candidate:1 1 UDP 2122260223 {PEER_LAN_IP} 54321 typ host raddr 127.0.0.1 rport 8007",
        ),
        (
            "M1 reject unexpected trailing token",
            f"candidate:1 1 UDP 2122260223 {PEER_LAN_IP} 54321 typ host extra",
        ),
        ("M1 reject component 0", f"candidate:1 0 UDP 2122260223 {PEER_LAN_IP} 54321 typ host"),
        ("M1 reject component 3", f"candidate:1 3 UDP 2122260223 {PEER_LAN_IP} 54321 typ host"),
        ("M1 reject component non-int", f"candidate:1 x UDP 2122260223 {PEER_LAN_IP} 54321 typ host"),
        ("M1 reject priority negative", f"candidate:1 1 UDP -1 {PEER_LAN_IP} 54321 typ host"),
        ("M1 reject priority > uint32", f"candidate:1 1 UDP 4294967296 {PEER_LAN_IP} 54321 typ host"),
        ("M1 reject priority non-int", f"candidate:1 1 UDP high {PEER_LAN_IP} 54321 typ host"),
        ("M1 reject priority float", f"candidate:1 1 UDP 1.5 {PEER_LAN_IP} 54321 typ host"),
        ("M1 reject port 0", f"candidate:1 1 UDP 2122260223 {PEER_LAN_IP} 0 typ host"),
        ("M1 reject port negative", f"candidate:1 1 UDP 2122260223 {PEER_LAN_IP} -1 typ host"),
        ("M1 reject port 65536", f"candidate:1 1 UDP 2122260223 {PEER_LAN_IP} 65536 typ host"),
        ("M1 reject port non-int", f"candidate:1 1 UDP 2122260223 {PEER_LAN_IP} abc typ host"),
    ]
    for label, cand in reject_cases:
        got = fn(cand, PEER_LAN_IP)
        check(label, got is False, f"cand={cand!r} got={got!r}")


def test_m2_mdns_local_hostname(server):
    fn = server._is_allowed_ice_candidate

    accept_cases = [
        ("M2 accept single-label RFC 6762 hostname", "candidate:1 1 UDP 2122260223 abc-123.local 54321 typ host"),
        (
            "M2 accept UUIDv4 .local hostname",
            "candidate:2 1 UDP 2122260223 550e8400-e29b-41d4-a716-446655440000.local 54321 typ host",
        ),
    ]
    for label, cand in accept_cases:
        got = fn(cand, PEER_LAN_IP)
        check(label, got is True, f"cand={cand!r} got={got!r}")

    reject_cases = [
        ("M2 reject multi-label 127.0.0.1.local", "candidate:3 1 UDP 2122260223 127.0.0.1.local 54321 typ host"),
        ("M2 reject ..local", "candidate:4 1 UDP 2122260223 ..local 54321 typ host"),
        ("M2 reject NUL in label a\\x00b.local", "candidate:5 1 UDP 2122260223 a\x00b.local 54321 typ host"),
        ("M2 reject trailing dot host.local.", "candidate:6 1 UDP 2122260223 host.local. 54321 typ host"),
        ("M2 reject evil.local.attacker.com", "candidate:7 1 UDP 2122260223 evil.local.attacker.com 54321 typ host"),
        ("M2 reject empty label .local", "candidate:8 1 UDP 2122260223 .local 54321 typ host"),
        ("M2 reject multi-label sub.host.local", "candidate:9 1 UDP 2122260223 sub.host.local 54321 typ host"),
    ]
    for label, cand in reject_cases:
        got = fn(cand, PEER_LAN_IP)
        check(label, got is False, f"cand={cand!r} got={got!r}")


def test_m3_strip_sdp_candidates(server):
    fn = server._strip_sdp_candidates

    # CRLF SDP with leading-space, leading-tab, normal candidate, and remote-candidates
    lines_crlf = [
        "v=0",
        "o=- 123456 2 IN IP4 127.0.0.1",
        "s=-",
        "t=0 0",
        "m=video 9 UDP/TLS/RTP/SAVPF 96",
        "a=candidate:0 1 UDP 2122260223 192.168.1.50 54320 typ host",
        " a=candidate:1 1 UDP 2122260223 192.168.1.50 54321 typ host",
        "\ta=candidate:2 1 UDP 2122260223 192.168.1.50 54322 typ host",
        "a=remote-candidates:1 192.168.1.99 54323",
        " a=remote-candidates:2 127.0.0.1 8007",
        "a=end-of-candidates",
        "a=rtpmap:96 H264/90000",
        "",
    ]
    expected_crlf = "\r\n".join([
        "v=0",
        "o=- 123456 2 IN IP4 127.0.0.1",
        "s=-",
        "t=0 0",
        "m=video 9 UDP/TLS/RTP/SAVPF 96",
        "a=end-of-candidates",
        "a=rtpmap:96 H264/90000",
        "",
    ])
    raw_crlf = "\r\n".join(lines_crlf)
    got_crlf = fn(raw_crlf)
    check(
        "M3 CRLF strips leading-ws candidate & remote-candidates, preserves structure & CRLF",
        got_crlf == expected_crlf,
        f"got={got_crlf!r} expected={expected_crlf!r}",
    )

    # LF SDP preserved
    lines_lf = [
        "v=0",
        "m=video 9 UDP/TLS/RTP/SAVPF 96",
        " a=candidate:1 1 UDP 1 192.168.1.50 54321 typ host",
        "\ta=candidate:2 1 UDP 1 192.168.1.50 54322 typ host",
        "a=remote-candidates:1 127.0.0.1 8007",
        "a=end-of-candidates",
        "",
    ]
    expected_lf = "\n".join([
        "v=0",
        "m=video 9 UDP/TLS/RTP/SAVPF 96",
        "a=end-of-candidates",
        "",
    ])
    raw_lf = "\n".join(lines_lf)
    got_lf = fn(raw_lf)
    check(
        "M3 LF strips leading-ws candidate & remote-candidates, preserves structure & LF",
        got_lf == expected_lf,
        f"got={got_lf!r} expected={expected_lf!r}",
    )


def test_l6_parse_ws_client_message_null(server):
    fn = server._parse_ws_client_message

    # Positive control
    try:
        t, v = fn(json.dumps({"type": "mse", "value": "avc1"}))
        check("L6 positive control valid mse", t == "mse" and v == "avc1", f"got={(t, v)!r}")
    except Exception as exc:
        check("L6 positive control valid mse", False, f"unexpected {type(exc).__name__}: {exc}")

    # NUL byte in value must be rejected
    bad_payloads = [
        ("L6 reject NUL in mse value", '{"type":"mse","value":"avc1\\u0000evil"}'),
        ("L6 reject NUL in candidate value", '{"type":"webrtc/candidate","value":"candidate:1 1 UDP 1 192.168.1.50 5000 typ host\\u0000x"}'),
    ]
    for label, raw in bad_payloads:
        rejected = False
        detail = ""
        try:
            res = fn(raw)
            detail = f"accepted as {res!r}"
        except ValueError:
            rejected = True
        except Exception as exc:
            detail = f"raised {type(exc).__name__}: {exc}"
        check(label, rejected, detail)


def test_l7_unix_http_connection_closes_socket_on_error(g2mod):
    created = []
    real_socket_cls = socket.socket

    class TrackingSocket:
        def __init__(self, *args, **kwargs):
            self._sock = real_socket_cls(*args, **kwargs)
            self.closed = 0
            self.connect_called = False
            created.append(self)

        def settimeout(self, timeout):
            return self._sock.settimeout(timeout)

        def connect(self, address):
            self.connect_called = True
            return self._sock.connect(address)

        def close(self):
            self.closed += 1
            return self._sock.close()

        def __getattr__(self, name):
            return getattr(self._sock, name)

    orig_socket = g2mod.socket.socket
    g2mod.socket.socket = TrackingSocket
    try:
        with tempfile.TemporaryDirectory(prefix="se-u16-l7-") as td:
            missing_sock = str(Path(td) / "does-not-exist.sock")
            conn = g2mod._UnixHTTPConnection(missing_sock, timeout=1)
            raised = False
            exc_info = ""
            try:
                conn.connect()
            except OSError as exc:
                raised = True
                exc_info = f"{type(exc).__name__}: {exc}"

            check("L7 connect() propagates OSError for missing socket", raised, exc_info)
            check("L7 connect() created a socket and called connect()", len(created) == 1 and created[0].connect_called, repr(len(created)))
            check(
                "L7 connect() explicitly calls close() on created socket when connect() fails",
                len(created) == 1 and created[0].closed >= 1,
                f"created={len(created)} closed={created[0].closed if created else None}",
            )
            # Ensure fd is not leaked by this test run itself if connect() failed to close it
            for ts in created:
                if ts.closed == 0:
                    ts._sock.close()
    finally:
        g2mod.socket.socket = orig_socket


def main():
    print("=== U-16 go2rtc calls red-team regression suite ===")
    with tempfile.TemporaryDirectory(prefix="se-u16-rt-") as td:
        os.environ["SENTINEL_DATA"] = str(Path(td) / "data")
        sys.path.insert(0, str(APP))
        import go2rtc as g2mod
        import server

        test_m1_ice_candidate_strict(server)
        test_m2_mdns_local_hostname(server)
        test_m3_strip_sdp_candidates(server)
        test_l6_parse_ws_client_message_null(server)
        test_l7_unix_http_connection_closes_socket_on_error(g2mod)

    n = sum(PASS)
    total = len(PASS)
    print(f"=== result: {n}/{total} passed; overall={'PASS' if n == total else 'FAIL'} ===")
    sys.exit(0 if n == total else 1)


if __name__ == "__main__":
    main()
