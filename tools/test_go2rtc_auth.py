"""Checks for go2rtc secret-set config rendering, unix socket hygiene, RTSP port
verification, internal stream names, and LAN classification (U-15).

Spec: docs/mac/SPEC.md SEC-b items 2, 4, 5; AC-012, AC-013, AC-031, AC-032,
AC-033, AC-034, AC-035, AC-036, AC-039.

Interface this test fixes (beyond what SPEC names directly):
  - appsecret.internal_stream_name(public_name: str) -> str
        32-char lowercase hex HMAC-SHA256(key=secret.encode("ascii"),
            msg=b"sentinel-eye/go2rtc-stream/v1\x00" + public_name.encode("utf-8"))[:32]
        Raises when appsecret.enabled() is False.
  - go2rtc.lan_state(bind: str | None, interfaces: Iterable[str]) -> bool
        True iff bind is a valid RFC 1918 IPv4 literal present in interfaces.
        Never raises on invalid input.
  - go2rtc.local_ipv4_interfaces() -> set[str]
        Returns IPv4 addresses on local interfaces (monkeypatchable in tests).
  - go2rtc.FORBIDDEN_PORTS (optional; test checks against its own literal copy)
  - go2rtc.Go2rtc._spawn(config_path) (secret-set): creates a fresh 0700 socket
        dir under tempfile.gettempdir(), refuses before spawn if socket path > 103
        bytes (no path logged), rejects symlink / foreign-owned dirs, spawns child
        with umask=0o077 (or preexec_fn setting umask 0o077), removes previous
        socket dir on restart, and verifies the RTSP listener pid after spawn
        (killing and respawning on a new port up to 5 attempts if squatted).

Pure Python, scratch dirs only; never touches data/ or a real go2rtc binary.

   .venv/bin/python3 tools/test_go2rtc_auth.py
"""
import contextlib
import hashlib
import hmac
import importlib
import io
import json
import logging
import os
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import types
from pathlib import Path
from unittest import mock

import yaml

HERE = Path(__file__).resolve()
ROOT = HERE.parent.parent
APP = ROOT / "app"
STREAM_VECTOR_FILE = HERE.parent / "vectors" / "go2rtc_streams.json"
CRED_VECTOR_FILE = HERE.parent / "vectors" / "go2rtc_creds.json"

STREAM_LABEL = "sentinel-eye/go2rtc-stream/v1"
HEX32_RE = re.compile(r"^[0-9a-f]{32}$")
LOOPBACK_PORT_RE = re.compile(r"^127\.0\.0\.1:(\d+)$")

FORBIDDEN_PORTS = {
    8007, 1984, 8554, 8555, 8081, 1990, 1994, 8654, 8656, 8664, 8665, 18007, 18555,
}
EXPECTED_ALLOW_PATHS = ["/api/streams", "/api/ws"]

TEST_SECRET_1 = "AQgPFh0kKzI5QEdOVVxjanF4f4aNlJuiqbC3vsXM09o"
TEST_SECRET_2 = "Bg0UGyIpMDc-RUxTWmFob3Z9hIuSmaCnrrW8w8rR2N8"

POST_U100_GOLDEN = '''api:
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

PASS = []


def check(name, ok, extra=""):
    PASS.append(bool(ok))
    extra = " ".join(str(extra).split())[:240]
    print(("PASS " if ok else "FAIL ") + name + (f"  [{extra}]" if extra and not ok else ""))


def derive_stream(secret: str, public_name: str) -> str:
    msg = STREAM_LABEL.encode("utf-8") + b"\x00" + public_name.encode("utf-8")
    return hmac.new(secret.encode("ascii"), msg, hashlib.sha256).hexdigest()[:32]


def run_child(mode: str, env_extra: dict, scratch: Path):
    env = {k: v for k, v in os.environ.items() if not k.startswith("SENTINEL_")}
    env.update(SENTINEL_DATA=str(scratch / "data"), PYTHONDONTWRITEBYTECODE="1")
    env.update(env_extra)
    r = subprocess.run(
        [sys.executable, str(HERE), "--child", mode],
        capture_output=True, text=True, env=env, timeout=60, cwd=str(ROOT),
    )
    lines = [l for l in r.stdout.splitlines() if l.startswith("RESULT:")]
    res = json.loads(lines[0][7:]) if r.returncode == 0 and lines else None
    return res, r.returncode, r.stdout + r.stderr


def make_settings():
    from settings import Channel, Connection, Settings
    return Settings(
        connection=Connection(host="192.0.2.10", username="u", password="p"),
        channels=[Channel(id="c1", channel=1)],
    )


def child_main(mode: str):
    sys.path.insert(0, str(APP))
    import hwaccel
    hwaccel._current = ("cpu", None)  # never detect(): avoids spawning ffmpeg

    if mode == "unset":
        import go2rtc
        s = make_settings()
        print("RESULT:" + json.dumps({"config": go2rtc.render_config(s)}))
        return

    if mode == "secret_lan_off":
        import appsecret
        import go2rtc
        s = make_settings()
        cfg1 = go2rtc.render_config(s)
        cfg2 = go2rtc.render_config(s)
        creds = appsecret.go2rtc_credentials()
        names = {p: appsecret.internal_stream_name(p) for p in ("c1_sub", "c1_main", "c1_main_h264")}
        print("RESULT:" + json.dumps({
            "cfg1": cfg1,
            "cfg2": cfg2,
            "api_password": creds.api_password,
            "names": names,
        }))
        return

    if mode == "secret_lan_on":
        import appsecret
        import go2rtc
        go2rtc.local_ipv4_interfaces = lambda: {"127.0.0.1", "192.168.1.159"}
        s = make_settings()
        cfg = go2rtc.render_config(s)
        print("RESULT:" + json.dumps({"cfg": cfg}))
        return

    if mode == "secret_lan_missing_iface":
        import go2rtc
        go2rtc.local_ipv4_interfaces = lambda: {"127.0.0.1"}
        s = make_settings()
        cfg = go2rtc.render_config(s)
        print("RESULT:" + json.dumps({"cfg": cfg}))
        return

    if mode == "secret_lan_wildcard":
        import go2rtc
        go2rtc.local_ipv4_interfaces = lambda: {"127.0.0.1", "0.0.0.0", "192.168.1.159"}
        s = make_settings()
        cfg = go2rtc.render_config(s)
        print("RESULT:" + json.dumps({"cfg": cfg}))
        return

    sys.stderr.write(f"unknown child mode: {mode}\n")
    sys.exit(2)


class FakeProc:
    def __init__(self, pid: int):
        self.pid = pid
        self.returncode = None
        self.killed = False
        self.terminated = False

    def poll(self):
        return self.returncode

    def terminate(self):
        self.terminated = True
        self.returncode = -15

    def kill(self):
        self.killed = True
        self.returncode = -9

    def wait(self, timeout=None):
        if self.returncode is None:
            self.returncode = 0
        return self.returncode


class LogCapture:
    def __init__(self):
        self.buf = io.StringIO()
        self.handler = logging.StreamHandler(self.buf)
        self.handler.setLevel(0)
        self.out = io.StringIO()
        self.err = io.StringIO()
        self.stack = contextlib.ExitStack()

    def __enter__(self):
        root = logging.getLogger()
        self._old_level = root.level
        root.setLevel(0)
        root.addHandler(self.handler)
        self.stack.enter_context(contextlib.redirect_stdout(self.out))
        self.stack.enter_context(contextlib.redirect_stderr(self.err))
        return self

    def __exit__(self, *exc):
        self.stack.close()
        root = logging.getLogger()
        root.removeHandler(self.handler)
        root.setLevel(self._old_level)
        return False

    def text(self):
        return self.buf.getvalue() + self.out.getvalue() + self.err.getvalue()


def load_appsecret(value):
    if str(APP) not in sys.path:
        sys.path.insert(0, str(APP))
    sys.modules.pop("appsecret", None)
    if value is None:
        os.environ.pop("SENTINEL_APP_SECRET", None)
    else:
        os.environ["SENTINEL_APP_SECRET"] = value
    return importlib.import_module("appsecret")


# ---------------------------------------------------------------------------
# 1. AC-012 / AC-035: internal_stream_name + vector file
# ---------------------------------------------------------------------------
def test_stream_names():
    vec = json.loads(STREAM_VECTOR_FILE.read_text())
    check("vectors: go2rtc_streams.json metadata matches spec",
          vec.get("algorithm") == "HMAC-SHA256"
          and vec.get("label") == STREAM_LABEL
          and vec.get("name_length") == 32
          and len(vec.get("vectors", [])) >= 2)

    indep_ok = True
    for entry in vec["vectors"]:
        secret = entry["secret"]
        for pub, expected in entry["streams"].items():
            if expected != derive_stream(secret, pub):
                indep_ok = False
    check("vectors: every entry matches independent HMAC-SHA256", indep_ok)

    # Unset secret raises
    m_unset = load_appsecret(None)
    has_fn = hasattr(m_unset, "internal_stream_name")
    check("AC-012: appsecret.internal_stream_name exists", has_fn)
    if not has_fn:
        return

    try:
        m_unset.internal_stream_name("c1_sub")
        raised = False
    except Exception:
        raised = True
    check("AC-012: internal_stream_name raises when secret unset", raised)

    # Set secrets: match vectors, format, distinctness, no public name leak
    results_by_secret = {}
    for entry in vec["vectors"]:
        secret = entry["secret"]
        m = load_appsecret(secret)
        got = {}
        for pub, expected in entry["streams"].items():
            val = m.internal_stream_name(pub)
            got[pub] = val
            check(f"AC-012: vector {entry['name']}/{pub} matches", val == expected, f"got={val!r} want={expected!r}")
            check(f"AC-035: {entry['name']}/{pub} is 32 lowercase hex", bool(HEX32_RE.match(val)), repr(val))
            leaked = any(tok in val for tok in (pub, "c1", "_sub", "_main", "sub", "main", "h264"))
            check(f"AC-035: {entry['name']}/{pub} contains no public name text", not leaked, repr(val))
        check(f"AC-035: {entry['name']} names differ across streams", len(set(got.values())) == len(got))
        results_by_secret[secret] = got

    s1, s2 = vec["vectors"][0]["secret"], vec["vectors"][1]["secret"]
    check("AC-035: names differ across different secrets",
          all(results_by_secret[s1][p] != results_by_secret[s2][p] for p in results_by_secret[s1]))


# ---------------------------------------------------------------------------
# 2. AC-013: secret unset equals post-U-100 golden
# ---------------------------------------------------------------------------
def test_render_unset(scratch: Path):
    res, rc, out = run_child("unset", {}, scratch)
    check("AC-013 unset: child import/render ok", res is not None, f"rc={rc} {out[-300:]}")
    if not res:
        return
    cfg = res["config"]
    check("AC-013 unset: exact post-U-100 golden", cfg == POST_U100_GOLDEN, repr(cfg[:200]))
    doc = yaml.safe_load(cfg)
    api = doc.get("api", {})
    for forbidden in ("unix_listen", "username", "password", "local_auth", "allow_paths"):
        check(f"AC-013 unset: api has no {forbidden}", forbidden not in api, repr(api))
    check("AC-013 unset: public stream names preserved",
          list(doc.get("streams", {}).keys()) == ["c1_sub", "c1_main", "c1_main_h264"])


# ---------------------------------------------------------------------------
# 3. AC-013 / AC-031: secret set, LAN off
# ---------------------------------------------------------------------------
def test_render_secret_lan_off(scratch: Path):
    env = {
        "SENTINEL_APP_SECRET": TEST_SECRET_1,
        "SENTINEL_WEBRTC_BIND": "127.0.0.1",
        "SENTINEL_WEBRTC_PORT": "18555",
    }
    res, rc, out = run_child("secret_lan_off", env, scratch)
    check("AC-013 set (LAN off): child import/render ok", res is not None, f"rc={rc} {out[-300:]}")
    if not res:
        return
    doc1 = yaml.safe_load(res["cfg1"])
    doc2 = yaml.safe_load(res["cfg2"])
    check("AC-013 set: parsed YAML is dict", isinstance(doc1, dict) and isinstance(doc2, dict))
    if not isinstance(doc1, dict) or not isinstance(doc2, dict):
        return

    api = doc1.get("api", {})
    check("AC-013 set: api.listen == ''", api.get("listen") == "", repr(api.get("listen")))
    unix_listen = api.get("unix_listen", "")
    check("AC-013 set: api.unix_listen is absolute str <= 103 bytes",
          isinstance(unix_listen, str) and os.path.isabs(unix_listen) and 0 < len(unix_listen.encode("utf-8")) <= 103,
          repr(unix_listen))
    if isinstance(unix_listen, str) and unix_listen:
        sock_dir = Path(unix_listen).parent
        if sock_dir.exists():
            st = os.lstat(sock_dir)
            check("AC-013 set: unix_listen parent dir is 0700 and not symlink",
                  stat.S_ISDIR(st.st_mode) and not stat.S_ISLNK(st.st_mode) and stat.S_IMODE(st.st_mode) == 0o700,
                  oct(stat.S_IMODE(st.st_mode)))
        else:
            check("AC-013 set: unix_listen parent dir exists", False, str(sock_dir))

    check("AC-013 set: api.username == 'sentinel'", api.get("username") == "sentinel", repr(api.get("username")))
    check("AC-013 set: api.password == creds.api_password",
          api.get("password") == res["api_password"], "password mismatch")
    check("AC-013 set: api.local_auth is True", api.get("local_auth") is True, repr(api.get("local_auth")))
    check("AC-013 set: api.allow_paths == ['/api/streams', '/api/ws']",
          api.get("allow_paths") == EXPECTED_ALLOW_PATHS, repr(api.get("allow_paths")))

    rtsp1 = doc1.get("rtsp", {})
    rtsp2 = doc2.get("rtsp", {})
    check("AC-013 set: rtsp has no username/password",
          "username" not in rtsp1 and "password" not in rtsp1, repr(rtsp1))
    m1 = LOOPBACK_PORT_RE.match(str(rtsp1.get("listen", "")))
    m2 = LOOPBACK_PORT_RE.match(str(rtsp2.get("listen", "")))
    check("AC-013 set: rtsp.listen is 127.0.0.1:<port>", bool(m1) and bool(m2), f"{rtsp1!r} / {rtsp2!r}")
    if m1 and m2:
        p1, p2 = int(m1.group(1)), int(m2.group(1))
        check("AC-013 set: rtsp port differs on two renders", p1 != p2, f"{p1} == {p2}")
        check("AC-013 set: rtsp ports not in forbidden list",
              p1 not in FORBIDDEN_PORTS and p2 not in FORBIDDEN_PORTS, f"{p1}, {p2}")

    streams = doc1.get("streams", {})
    expected_map = res["names"]
    expected_internal = set(expected_map.values())
    check("AC-013 set: every stream key is 32 lowercase hex",
          len(streams) == 3 and all(HEX32_RE.match(k) for k in streams), repr(list(streams.keys())))
    check("AC-013 set: stream keys equal internal_stream_name(pub)",
          set(streams.keys()) == expected_internal, repr(list(streams.keys())))
    check("AC-013 set: no stream key contains c1, _sub, or _main",
          not any(bad in k for k in streams for bad in ("c1", "_sub", "_main")), repr(list(streams.keys())))

    preload = doc1.get("preload", {})
    check("AC-013 set: preload keys equal [internal_stream_name('c1_sub')]",
          list(preload.keys()) == [expected_map["c1_sub"]], repr(preload))

    webrtc = doc1.get("webrtc", {})
    check("AC-031 set: webrtc.ice_servers == []", webrtc.get("ice_servers") == [], repr(webrtc.get("ice_servers")))
    check("AC-013 LAN off: webrtc.listen == '127.0.0.1:18555'",
          webrtc.get("listen") == "127.0.0.1:18555", repr(webrtc.get("listen")))
    check("AC-013 LAN off: webrtc.candidates == ['127.0.0.1:18555']",
          webrtc.get("candidates") == ["127.0.0.1:18555"], repr(webrtc.get("candidates")))
    check("AC-013 LAN off: webrtc.filters loopback lo0",
          webrtc.get("filters") == {"networks": ["udp4", "tcp4"], "interfaces": ["lo0"]},
          repr(webrtc.get("filters")))


# ---------------------------------------------------------------------------
# 4. AC-013 / AC-036: secret set, LAN on & fail-closed
# ---------------------------------------------------------------------------
def test_render_secret_lan_on(scratch: Path):
    env_lan = {
        "SENTINEL_APP_SECRET": TEST_SECRET_1,
        "SENTINEL_WEBRTC_BIND": "192.168.1.159",
        "SENTINEL_WEBRTC_PORT": "18555",
    }
    res, rc, out = run_child("secret_lan_on", env_lan, scratch)
    check("AC-036 LAN on: child import/render ok", res is not None, f"rc={rc} {out[-300:]}")
    if res:
        webrtc = yaml.safe_load(res["cfg"]).get("webrtc", {})
        check("AC-036 LAN on: webrtc.ice_servers == []", webrtc.get("ice_servers") == [], repr(webrtc.get("ice_servers")))
        check("AC-036 LAN on: webrtc.listen == '192.168.1.159:18555'",
              webrtc.get("listen") == "192.168.1.159:18555", repr(webrtc.get("listen")))
        check("AC-036 LAN on: webrtc.candidates == ['192.168.1.159:18555']",
              webrtc.get("candidates") == ["192.168.1.159:18555"], repr(webrtc.get("candidates")))
        check("AC-036 LAN on: webrtc.filters limited to LAN ip",
              webrtc.get("filters") == {"networks": ["udp4", "tcp4"], "ips": ["192.168.1.159"]},
              repr(webrtc.get("filters")))

    # Fail-closed when bind is not on any local interface
    res2, rc2, out2 = run_child("secret_lan_missing_iface", env_lan, scratch)
    check("AC-036 missing iface: child ok", res2 is not None, f"rc={rc2} {out2[-300:]}")
    if res2:
        webrtc2 = yaml.safe_load(res2["cfg"]).get("webrtc", {})
        check("AC-036 missing iface: fails closed to loopback candidates",
              webrtc2.get("candidates") == ["127.0.0.1:18555"]
              and webrtc2.get("filters") == {"networks": ["udp4", "tcp4"], "interfaces": ["lo0"]},
              repr(webrtc2))

    # Fail-closed when bind is 0.0.0.0
    env_wc = {
        "SENTINEL_APP_SECRET": TEST_SECRET_1,
        "SENTINEL_WEBRTC_BIND": "0.0.0.0",
        "SENTINEL_WEBRTC_PORT": "18555",
    }
    res3, rc3, out3 = run_child("secret_lan_wildcard", env_wc, scratch)
    check("AC-036 0.0.0.0: child ok", res3 is not None, f"rc={rc3} {out3[-300:]}")
    if res3:
        webrtc3 = yaml.safe_load(res3["cfg"]).get("webrtc", {})
        check("AC-036 0.0.0.0: fails closed to loopback candidates",
              webrtc3.get("candidates") == ["127.0.0.1:18555"]
              and webrtc3.get("filters") == {"networks": ["udp4", "tcp4"], "interfaces": ["lo0"]},
              repr(webrtc3))


# ---------------------------------------------------------------------------
# 5. AC-039: lan_state(bind, interfaces) truth table
# ---------------------------------------------------------------------------
def test_lan_state():
    sys.path.insert(0, str(APP))
    os.environ.pop("SENTINEL_APP_SECRET", None)
    import go2rtc
    fn = getattr(go2rtc, "lan_state", None)
    check("AC-039: go2rtc.lan_state exists", callable(fn))
    if not callable(fn):
        return

    rfc1918 = ["10.1.2.3", "172.16.0.5", "172.31.255.1", "192.168.1.159"]
    not_rfc1918 = [
        "172.15.0.1", "172.32.0.1", "100.64.0.1", "100.101.102.103",
        "169.254.1.1", "203.0.113.7", "8.8.8.8",
    ]
    all_ifaces = set(rfc1918 + not_rfc1918 + ["127.0.0.1", "0.0.0.0"])

    check("AC-039: 127.0.0.1 is off", fn("127.0.0.1", all_ifaces) is False)
    check("AC-039: 0.0.0.0 is off", fn("0.0.0.0", all_ifaces) is False)
    check("AC-039: empty / None is off", fn("", all_ifaces) is False and fn(None, all_ifaces) is False)

    for ip in rfc1918:
        check(f"AC-039: {ip} on when in interfaces", fn(ip, {ip, "127.0.0.1"}) is True)
        check(f"AC-039: {ip} off when not in interfaces", fn(ip, {"127.0.0.1"}) is False)

    for ip in not_rfc1918:
        check(f"AC-039: {ip} off even when in interfaces", fn(ip, all_ifaces) is False)

    for bad in ("not-an-ip", "::1", "256.1.1.1", "192.168.1.1/24", " 192.168.1.1", "localhost", "10.0.0.1:8007"):
        try:
            r = fn(bad, all_ifaces)
            ok = r is False
        except Exception as exc:
            ok = False
            r = repr(exc)
        check(f"AC-039: invalid {bad!r} returns False without raising", ok, repr(r))


# ---------------------------------------------------------------------------
# 6. AC-032: static scan of app/*.py for go2rtc API paths
# ---------------------------------------------------------------------------
def test_allow_paths_scan():
    # Patterns that indicate outbound HTTP/WS calls to go2rtc
    call_re = re.compile(
        r"(urlopen\(|websockets\.connect\(|websockets\.unix_connect\(|http\.client|127\.0\.0\.1:|_get\()"
    )
    path_re = re.compile(r"/api/[A-Za-z0-9_./-]+")
    # Ignore non-go2rtc local references (e.g. ISAPI recorder paths, server loopback probes)
    found = set()
    for py in sorted(APP.glob("*.py")):
        text = py.read_text(encoding="utf-8", errors="replace")
        for line in text.splitlines():
            stripped = line.strip()
            if stripped.startswith("#"):
                continue
            if not call_re.search(line):
                continue
            # Only consider lines that talk to go2rtc (or unix_connect)
            is_go2rtc = (
                "unix_connect" in line
                or "go2rtc" in line.lower()
                or "API_URL" in line
                or "API_PORT" in line
                or "api_port" in line
                or "/api/streams" in line
                or "/api/ws" in line
                or (py.name == "go2rtc.py" and "_get(" in line)
            )
            if not is_go2rtc:
                continue
            for m in path_re.findall(line):
                found.add(m.rstrip("?\"')"))

    # Also check go2rtc.py's declared allow_paths if available
    expected = {"/api/streams", "/api/ws"}
    check("AC-032: scanned go2rtc API paths equal {'/api/streams', '/api/ws'}",
          found == expected, f"found={sorted(found)}")


# ---------------------------------------------------------------------------
# 7. AC-033: unix socket hygiene
# ---------------------------------------------------------------------------
def test_socket_hygiene(scratch: Path):
    sys.modules.pop("go2rtc", None)
    sys.modules.pop("appsecret", None)
    os.environ["SENTINEL_APP_SECRET"] = TEST_SECRET_1
    os.environ["SENTINEL_DATA"] = str(scratch / "data")
    sys.path.insert(0, str(APP))
    import hwaccel
    hwaccel._current = ("cpu", None)
    import go2rtc

    # Verify socket-path length refusal with fake 100-char gettempdir()
    long_tmp = "/tmp/" + "a" * 95
    assert len(long_tmp) == 100
    spawn_calls = []

    def fake_popen(*args, **kwargs):
        spawn_calls.append((args, kwargs))
        return FakeProc(12345)

    fake_bin = scratch / "fake-go2rtc"
    fake_bin.write_text("#!/bin/sh\nexit 0\n")
    fake_bin.chmod(0o755)
    g = go2rtc.Go2rtc(lambda: make_settings())
    g.bin = str(fake_bin)
    with LogCapture() as cap, \
         mock.patch.object(tempfile, "gettempdir", return_value=long_tmp), \
         mock.patch.object(subprocess, "Popen", side_effect=fake_popen):
        try:
            g.sync(make_settings())
        except Exception:
            pass
    check("AC-033: 100-char TMPDIR refuses before spawn (no Popen call)",
          len(spawn_calls) == 0, f"spawns={len(spawn_calls)}")
    check("AC-033: 100-char TMPDIR leaves proc None / up() False",
          getattr(g, "proc", None) is None and not g.up())
    check("AC-033: 100-char TMPDIR path is not logged",
          long_tmp not in cap.text(), repr(cap.text()[:200]))

    # Child spawned with umask=0o077 (or preexec_fn setting umask(0o077))
    short_tmp = scratch / "t"
    short_tmp.mkdir(exist_ok=True)
    spawn_calls.clear()
    with mock.patch.object(tempfile, "gettempdir", return_value=str(short_tmp)), \
         mock.patch.object(subprocess, "Popen", side_effect=fake_popen), \
         mock.patch.object(go2rtc, "Go2rtc", go2rtc.Go2rtc):
        g2 = go2rtc.Go2rtc(lambda: make_settings())
        g2.bin = str(fake_bin)
        if hasattr(g2, "_spawn"):
            try:
                g2._spawn()
            except Exception:
                pass
    if spawn_calls:
        kw = spawn_calls[0][1]
        has_umask_arg = kw.get("umask") == 0o077
        has_preexec = False
        if callable(kw.get("preexec_fn")):
            old_u = os.umask(0o000)
            try:
                kw["preexec_fn"]()
                new_u = os.umask(old_u)
                has_preexec = (new_u == 0o077)
            finally:
                os.umask(old_u)
        check("AC-033: child spawned with umask 0o077", has_umask_arg or has_preexec, repr(list(kw.keys())))
    else:
        check("AC-033: child spawned with umask 0o077", False, "no spawn call recorded")

    # Symlink / foreign-owned socket dir refused/replaced
    helper = getattr(go2rtc, "_make_socket_dir", None) or getattr(go2rtc, "make_socket_dir", None)
    check("AC-033: socket dir helper or spawn exists", callable(helper) or hasattr(go2rtc.Go2rtc, "_spawn"))
    if callable(helper):
        target = scratch / "evil_target"
        target.mkdir(exist_ok=True)
        link = short_tmp / "pre_link"
        if link.exists() or link.is_symlink():
            link.unlink()
        link.symlink_to(target)
        # Replacing/refusing a symlink dir
        real_lstat = os.lstat

        def fake_foreign_lstat(path, *a, **kw):
            st = real_lstat(path, *a, **kw)
            fake = types.SimpleNamespace(
                st_mode=st.st_mode,
                st_uid=os.getuid() + 1,
                st_ino=st.st_ino,
                st_dev=st.st_dev,
            )
            return fake

        try:
            with mock.patch.object(os, "lstat", side_effect=fake_foreign_lstat):
                helper(str(link))
            foreign_refused = False
        except Exception:
            foreign_refused = True
        check("AC-033: foreign-owned socket dir is refused", foreign_refused)

    # Restart creates a new dir and removes the previous one
    dirs_seen = []
    if hasattr(g2, "_socket_dir"):
        prev = g2._socket_dir
        if prev:
            dirs_seen.append(Path(prev))
        with mock.patch.object(tempfile, "gettempdir", return_value=str(short_tmp)), \
             mock.patch.object(subprocess, "Popen", side_effect=fake_popen):
            try:
                g2._spawn()
            except Exception:
                pass
        curr = g2._socket_dir
        if curr:
            dirs_seen.append(Path(curr))
    if len(dirs_seen) == 2:
        check("AC-033: restart creates a new socket dir", dirs_seen[0] != dirs_seen[1], f"{dirs_seen}")
        check("AC-033: restart removes previous socket dir", not dirs_seen[0].exists(), f"{dirs_seen[0]}")
    else:
        check("AC-033: restart creates a new dir and removes previous", False, f"dirs_seen={dirs_seen}")


# ---------------------------------------------------------------------------
# 8. AC-034: squatted RTSP port triggers kill & respawn up to 5 attempts
# ---------------------------------------------------------------------------
def test_squatted_rtsp_port(scratch: Path):
    sys.modules.pop("go2rtc", None)
    sys.modules.pop("appsecret", None)
    os.environ["SENTINEL_APP_SECRET"] = TEST_SECRET_1
    os.environ["SENTINEL_DATA"] = str(scratch / "data")
    sys.path.insert(0, str(APP))
    import hwaccel
    hwaccel._current = ("cpu", None)
    import go2rtc

    attempts = []

    def fake_popen(*args, **kwargs):
        proc = FakeProc(pid=5000 + len(attempts))
        attempts.append(proc)
        return proc

    def fake_check_output(cmd, *args, **kwargs):
        # Simulate lsof reporting another pid (9999) owning the RTSP port
        if cmd and "lsof" in str(cmd[0]):
            return b"p9999\n"
        return b""

    fake_bin = scratch / "fake-go2rtc"
    fake_bin.write_text("#!/bin/sh\nexit 0\n")
    fake_bin.chmod(0o755)
    g = go2rtc.Go2rtc(lambda: make_settings())
    g.bin = str(fake_bin)
    has_verify = hasattr(g, "_verify_rtsp_listener") or hasattr(go2rtc, "_listener_pids")
    check("AC-034: RTSP listener verification present", has_verify)

    with mock.patch.object(subprocess, "Popen", side_effect=fake_popen), \
         mock.patch.object(subprocess, "check_output", side_effect=fake_check_output), \
         mock.patch.object(g, "up", return_value=True):
        if hasattr(g, "_spawn_verified"):
            g._spawn_verified(make_settings())
        elif hasattr(g, "_spawn"):
            g._spawn()

    check("AC-034: squatted RTSP port retries exactly 5 attempts",
          len(attempts) == 5, f"attempts={len(attempts)}")
    check("AC-034: all squatted go2rtc procs killed/terminated",
          bool(attempts) and all(p.killed or p.terminated for p in attempts),
          f"killed={[p.killed or p.terminated for p in attempts]}")
    check("AC-034: after 5 failed attempts proc is None",
          getattr(g, "proc", None) is None, repr(getattr(g, "proc", None)))


def main():
    scratch = Path(tempfile.mkdtemp(prefix="go2rtc-auth-",
                                    dir="/private/tmp" if Path("/private/tmp").is_dir() else None))
    (scratch / "data").mkdir()

    try:
        test_stream_names()
        test_render_unset(scratch)
        test_render_secret_lan_off(scratch)
        test_render_secret_lan_on(scratch)
        test_lan_state()
        test_allow_paths_scan()
        test_socket_hygiene(scratch)
        test_squatted_rtsp_port(scratch)
    finally:
        os.environ.pop("SENTINEL_APP_SECRET", None)
        shutil.rmtree(scratch, ignore_errors=True)

    ok = PASS and all(PASS)
    print(f"{sum(PASS)}/{len(PASS)} passed")
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    if len(sys.argv) >= 3 and sys.argv[1] == "--child":
        child_main(sys.argv[2])
    else:
        main()
