"""Checks for app/appsecret.py: the loopback app secret and the go2rtc credential derivation (U-11).

Spec: docs/mac/SPEC.md SEC-a (backend start-up, comparison, logging), SEC-b item 1, AC-007, AC-012, D-18.
Scratch data dir only, never data/.  Expected values are computed here with hmac/hashlib, never by
importing appsecret, and are also checked against the shared vector tools/vectors/go2rtc_creds.json
(the Swift tests read the same file).

Interface this test fixes (SPEC names only enabled(); the rest is the test author's choice, see report):
    appsecret.enabled() -> bool                        exactly True/False
    appsecret.matches(value) -> bool                   constant-time; str (ASCII), bytes or anything else
    appsecret.go2rtc_credentials() -> object with .api_user .api_password .rtsp_user .rtsp_password
                                                       (raises Exception when the secret is unset)
The key is the ASCII bytes of the secret string as carried in the variable (not base64-decoded).

   .venv/bin/python3 tools/test_app_secret.py
"""
import base64
import contextlib
import hashlib
import hmac
import importlib
import io
import json
import logging
import os
import subprocess
import sys
import tempfile
import warnings
from pathlib import Path

sys.path.insert(0, "app")

VAR = "SENTINEL_APP_SECRET"
API_LABEL = "sentinel-eye/go2rtc-api/v1"
RTSP_LABEL = "sentinel-eye/go2rtc-rtsp/v1"
VECTOR_FILE = Path(__file__).resolve().parent / "vectors" / "go2rtc_creds.json"
B64URL = set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")

PASS = []


def check(name, ok, extra=""):
    PASS.append(bool(ok))
    print(("PASS " if ok else "FAIL ") + name + (f"  [{extra}]" if extra else ""))


def derive(secret, label):
    """Independent implementation of SEC-b item 1 (not imported from appsecret)."""
    mac = hmac.new(secret.encode("ascii"), label.encode("utf-8"), hashlib.sha256).digest()
    return base64.urlsafe_b64encode(mac).decode("ascii").rstrip("=")[0:43]


def b64url(raw):
    return base64.urlsafe_b64encode(raw).decode().rstrip("=")


SECRET = b64url(bytes((i * 7 + 1) % 256 for i in range(32)))      # 43 chars
OTHER = b64url(bytes((i * 11 + 5) % 256 for i in range(32)))      # a different valid 43 chars
SECRET32 = "Zm9vYmFyYmF6cXV4MTIzNDU2Nzg5MGFiY2Q"[:32]               # exactly 32 chars
SECRET31 = SECRET32[:31]
SECRET64 = (SECRET + OTHER)[:64]
assert len(SECRET) == 43 and len(OTHER) == 43 and len(SECRET32) == 32 and len(SECRET31) == 31


class Captured:
    """Everything the module may emit while loaded and used: stdout, stderr, logging, warnings."""

    def __init__(self):
        self.out, self.err = io.StringIO(), io.StringIO()
        self.log = io.StringIO()
        self.handler = logging.StreamHandler(self.log)
        self.handler.setLevel(0)
        self.warn = None
        self.stack = contextlib.ExitStack()
        self._root_level = None

    def __enter__(self):
        root = logging.getLogger()
        self._root_level = root.level
        root.setLevel(0)
        root.addHandler(self.handler)
        self.stack.enter_context(contextlib.redirect_stdout(self.out))
        self.stack.enter_context(contextlib.redirect_stderr(self.err))
        self.warn = self.stack.enter_context(warnings.catch_warnings(record=True))
        warnings.simplefilter("always")
        return self

    def __exit__(self, *exc):
        self.stack.close()
        root = logging.getLogger()
        root.removeHandler(self.handler)
        root.setLevel(self._root_level)
        return False

    def text(self):
        w = "\n".join(str(x.message) for x in (self.warn or []))
        return self.out.getvalue() + self.err.getvalue() + self.log.getvalue() + w


class Spy:
    """Records hmac.compare_digest calls; installed before the module is imported so that both
    `import hmac` and `from hmac import compare_digest` are observed."""

    def __init__(self):
        self.real = hmac.compare_digest  # captured before any patching
        self.calls = []

    def __call__(self, a, b):
        self.calls.append((a, b))
        return self.real(a, b)


def load(value):
    """Import a fresh appsecret with the variable set to `value` (None = unset)."""
    sys.modules.pop("appsecret", None)
    if value is None:
        os.environ.pop(VAR, None)
    else:
        os.environ[VAR] = value
    return importlib.import_module("appsecret")


@contextlib.contextmanager
def patched_compare(fn):
    """hmac.compare_digest replaced for the whole block (module import and every call)."""
    real = hmac.compare_digest
    hmac.compare_digest = fn
    try:
        yield
    finally:
        hmac.compare_digest = real


def load_exit(value):
    """Import expecting a fatal exit.  Returns (SystemExit or None, captured text)."""
    with Captured() as cap:
        try:
            load(value)
        except SystemExit as e:
            return e, cap.text()
        except BaseException as e:  # noqa: BLE001  (wrong failure kind is reported by the caller)
            return e, cap.text()
    return None, cap.text()


def flips(s):
    """Every single-character substitution of s (alphabet-preserving)."""
    for i, c in enumerate(s):
        yield s[:i] + ("B" if c != "B" else "C") + s[i + 1:]


def main():
    scratch = tempfile.TemporaryDirectory()
    os.environ["SENTINEL_DATA"] = scratch.name
    before_env = dict(os.environ)
    os.environ.pop(VAR, None)

    # ---- shared vector file is itself correct (independent recomputation) -------------------
    vec = json.loads(VECTOR_FILE.read_text())
    check("vector: labels, user and length are the SPEC strings",
          vec["api_label"] == API_LABEL and vec["rtsp_label"] == RTSP_LABEL
          and vec["user"] == "sentinel" and vec["password_length"] == 43
          and vec["algorithm"] == "HMAC-SHA256")
    check("vector: at least three vectors, secrets are 43 chars",
          len(vec["vectors"]) >= 3 and all(len(v["secret"]) == 43 for v in vec["vectors"]))
    ok = True
    for v in vec["vectors"]:
        ok &= v["api_password"] == derive(v["secret"], API_LABEL)
        ok &= v["rtsp_password"] == derive(v["secret"], RTSP_LABEL)
        ok &= v["api_user"] == "sentinel" and v["rtsp_user"] == "sentinel"
        ok &= v["api_password"] != v["rtsp_password"] and len(v["api_password"]) == 43
    check("vector: every entry equals the independent HMAC computation", ok)
    check("vector: both url-safe characters '-' and '_' are exercised",
          any("-" in v["api_password"] for v in vec["vectors"])
          and any("_" in v["api_password"] for v in vec["vectors"])
          and any("-" in v["rtsp_password"] for v in vec["vectors"])
          and any("_" in v["rtsp_password"] for v in vec["vectors"]))

    # ---- module present ---------------------------------------------------------------------
    try:
        m = load(None)
    except ModuleNotFoundError as e:
        check("appsecret module is importable (app/appsecret.py exists)", False, repr(e))
        print("FAIL: %d/%d" % (sum(PASS), len(PASS)))
        sys.exit(1)
    check("appsecret module is importable (app/appsecret.py exists)", True)

    # ---- unset: disabled, no side effects ---------------------------------------------------
    snap = dict(os.environ)
    with Captured() as cap:
        m = load(None)
        r_enabled = m.enabled()
        r_vals = [m.matches(x) for x in (None, "", b"", SECRET, SECRET.encode(), "x", 0)]
        try:
            m.go2rtc_credentials()
            cred_raised = False
        except Exception:
            cred_raised = True
    check("unset: enabled() is exactly False", r_enabled is False)
    check("unset: matches() is exactly False for None, empty (str and bytes), real-looking and odd values",
          all(x is False for x in r_vals), repr(r_vals))
    check("unset: go2rtc_credentials() raises instead of deriving from nothing", cred_raised)
    check("unset: no output, no logging, no warnings", cap.text() == "", repr(cap.text()))
    check("unset: os.environ untouched", dict(os.environ) == snap)
    check("unset: scratch data dir untouched", list(Path(scratch.name).iterdir()) == [])

    # ---- set: enabled, popped from the environment, read once --------------------------------
    with Captured() as cap:
        m = load(SECRET)
        after_env = dict(os.environ)
        child = subprocess.run(["/usr/bin/env"], capture_output=True, text=True)
        child_py = subprocess.run([sys.executable, "-c", "import os,sys;sys.stdout.write(repr(dict(os.environ)))"],
                                  capture_output=True, text=True)
        enabled_now = m.enabled()
    check("set: enabled() is exactly True", enabled_now is True)
    check("set: variable is popped from os.environ at import (before any call)", VAR not in after_env)
    check("set: only that variable was removed from os.environ",
          {k: v for k, v in after_env.items()} == {k: v for k, v in snap.items() if k != VAR})
    check("set: `env` child does not list the variable or the value",
          VAR not in child.stdout and SECRET not in child.stdout and child.returncode == 0)
    check("set: python child does not inherit the variable or the value",
          VAR not in child_py.stdout and SECRET not in child_py.stdout and child_py.returncode == 0)
    check("set: import emits nothing", cap.text() == "", repr(cap.text()))

    # read once: later environment changes neither enable, change, nor re-add anything
    os.environ[VAR] = OTHER
    check("read once: a new value put in the environment later is not adopted",
          m.matches(OTHER) is False and m.matches(SECRET) is True)
    creds = m.go2rtc_credentials()
    check("read once: derived credentials still come from the original secret",
          creds.api_password == derive(SECRET, API_LABEL))
    os.environ.pop(VAR, None)
    check("read once: removing the variable later does not disable", m.enabled() is True and m.matches(SECRET) is True)
    m_unset = load(None)
    os.environ[VAR] = SECRET
    check("read once: setting the variable after an unset import does not enable",
          m_unset.enabled() is False and m_unset.matches(SECRET) is False)
    os.environ.pop(VAR, None)

    # ---- length check (boundary 32) ---------------------------------------------------------
    for label, val, accepted in (("31 chars", SECRET31, False), ("empty", "", False), ("1 char", "A", False),
                                 ("32 chars", SECRET32, True), ("43 chars", SECRET, True),
                                 ("64 chars", SECRET64, True)):
        e, text = load_exit(val)
        if accepted:
            check(f"length: {label} is accepted", e is None, repr(e))
            check(f"length: {label} leaves os.environ without the variable", VAR not in os.environ)
        else:
            check(f"length: {label} exits at import with SystemExit",
                  isinstance(e, SystemExit) and e.code not in (0, None), repr(e))
            check(f"length: {label} exit message and output never contain the value",
                  (len(val) < 8 or (val not in text and val not in str(getattr(e, "code", ""))
                                    and val not in repr(e))), repr(text))
            check(f"length: {label} still pops the variable (a rejected secret is not left in the environment)",
                  VAR not in os.environ)
    m32 = load(SECRET32)
    check("length: 32-char secret enabled and matches itself only",
          m32.enabled() is True and m32.matches(SECRET32) is True and m32.matches(SECRET32[:-1]) is False)
    m64 = load(SECRET64)
    check("length: 64-char secret enabled and its full value matches",
          m64.enabled() is True and m64.matches(SECRET64) is True and m64.matches(SECRET64[:43]) is False)
    check("length: 32 and 64 char secrets derive from the ASCII bytes of the string",
          m32.go2rtc_credentials().api_password == derive(SECRET32, API_LABEL)
          and m64.go2rtc_credentials().rtsp_password == derive(SECRET64, RTSP_LABEL))

    # ---- matches(): behaviour ---------------------------------------------------------------
    m = load(SECRET)
    check("matches: str equal", m.matches(SECRET) is True)
    check("matches: bytes equal (ASCII bytes of the secret)", m.matches(SECRET.encode("ascii")) is True)
    check("matches: other valid secret, str and bytes", m.matches(OTHER) is False and m.matches(OTHER.encode()) is False)
    check("matches: single-character change at every position is rejected (str)",
          all(m.matches(c) is False for c in flips(SECRET)))
    check("matches: single-byte change at every position is rejected (bytes)",
          all(m.matches(c.encode()) is False for c in flips(SECRET)))
    check("matches: prefix, extension, doubled, reversed, padded, case-changed are rejected",
          all(m.matches(x) is False for x in (SECRET[:-1], SECRET[1:], SECRET[:1], SECRET + "A", "A" + SECRET,
                                               SECRET + SECRET, SECRET[::-1], SECRET + " ", " " + SECRET,
                                               SECRET + "\x00", SECRET + "\n", SECRET + "=", SECRET.swapcase(),
                                               SECRET.encode() + b"\x00", SECRET.lower(), SECRET.upper())))
    check("matches: None, empty str, empty bytes are non-matches",
          m.matches(None) is False and m.matches("") is False and m.matches(b"") is False)
    check("matches: non-ASCII str (43 chars, and one whose UTF-8 form is longer) is a non-match, never an error",
          m.matches("é" * 43) is False and m.matches(SECRET[:42] + "é") is False
          and m.matches("Α" * 22) is False)
    check("matches: non-ASCII bytes are a non-match",
          m.matches(b"\xff" * 43) is False and m.matches(SECRET.encode()[:42] + b"\xe9") is False)
    check("matches: values of other types (int, list of the right value, tuple, dict, object, bool) are non-matches",
          all(m.matches(x) is False for x in (0, 1, True, False, [SECRET], (SECRET,), {SECRET: 1}, object(), 4.3,
                                                bytearray(b""))))
    check("matches: a bytearray or memoryview of the right value is still never an error",
          m.matches(bytearray(SECRET.encode())) in (True, False) and m.matches(memoryview(SECRET.encode())) in (True, False))
    check("matches: repeated calls are stable", [m.matches(SECRET) for _ in range(3)] == [True] * 3
          and [m.matches(OTHER) for _ in range(3)] == [False] * 3)

    # constant-time: hmac.compare_digest is the comparison, applied to bytes
    spy = Spy()
    with patched_compare(spy):
        m = load(SECRET)
        spy.calls.clear()
        r1 = m.matches(SECRET)
        calls_ok = list(spy.calls)
        spy.calls.clear()
        r2 = m.matches(next(flips(SECRET)))
        calls_wrong = list(spy.calls)
        spy.calls.clear()
        r3 = m.matches(OTHER.encode())
        calls_bytes = list(spy.calls)
    check("constant-time: a correct candidate goes through hmac.compare_digest with bytes operands",
          r1 is True and len(calls_ok) >= 1 and all(isinstance(a, bytes) and isinstance(b, bytes) for a, b in calls_ok),
          repr(len(calls_ok)))
    check("constant-time: the compared operands are the secret bytes and the candidate bytes",
          any(a == SECRET.encode() and b == SECRET.encode() for a, b in calls_ok))
    check("constant-time: a same-length wrong str candidate also goes through compare_digest",
          r2 is False and len(calls_wrong) >= 1
          and all(isinstance(a, bytes) and isinstance(b, bytes) for a, b in calls_wrong))
    check("constant-time: a wrong bytes candidate is compared against the secret bytes",
          r3 is False and any(SECRET.encode() in (a, b) and OTHER.encode() in (a, b) for a, b in calls_bytes))

    def lie_true(a, b):
        return True

    def lie_false(a, b):
        return False

    with patched_compare(lie_true):
        m_t = load(SECRET)
        r_true = m_t.matches(next(flips(SECRET)))
    check("constant-time: the verdict is the compare_digest result (a stub returning True is honoured)", r_true is True)
    with patched_compare(lie_false):
        m_f = load(SECRET)
        r_false = m_f.matches(SECRET)
    check("constant-time: the verdict is the compare_digest result (a stub returning False is honoured)",
          r_false is False)
    with patched_compare(lie_true):
        m_u = load(None)
        r_unset = [m_u.matches(x) for x in (None, "", b"", SECRET)]
    check("unset: even a comparison that says True never makes matches() succeed", r_unset == [False] * 4, repr(r_unset))

    # ---- credentials: SEC-b item 1 ----------------------------------------------------------
    ok = True
    for v in vec["vectors"]:
        mm = load(v["secret"])
        c = mm.go2rtc_credentials()
        ok &= (c.api_user, c.api_password, c.rtsp_user, c.rtsp_password) == \
              (v["api_user"], v["api_password"], v["rtsp_user"], v["rtsp_password"])
    check("credentials: equal the committed shared vector for every vector (user, api and rtsp password, none swapped)", ok)
    mm = load(SECRET)
    c = mm.go2rtc_credentials()
    check("credentials: user is 'sentinel' for api and rtsp", c.api_user == "sentinel" and c.rtsp_user == "sentinel")
    check("credentials: api password uses the api label (independent HMAC)", c.api_password == derive(SECRET, API_LABEL))
    check("credentials: rtsp password uses the rtsp label (independent HMAC)", c.rtsp_password == derive(SECRET, RTSP_LABEL))
    check("credentials: passwords are 43 url-safe characters without padding",
          all(len(p) == 43 and set(p) <= B64URL for p in (c.api_password, c.rtsp_password)))
    check("credentials: the two passwords differ and neither equals the user or the secret",
          len({c.api_password, c.rtsp_password, "sentinel", SECRET}) == 4)
    check("credentials: not derived from the base64-decoded secret (that key gives other values)",
          c.api_password != b64url(hmac.new(base64.urlsafe_b64decode(SECRET + "="), API_LABEL.encode(),
                                           hashlib.sha256).digest())[0:43])
    check("credentials: not the hex or plain digest, not the other label", c.api_password != derive(SECRET, RTSP_LABEL)
          and c.rtsp_password != derive(SECRET, API_LABEL))
    check("credentials: stable across calls", mm.go2rtc_credentials().api_password == c.api_password
          and mm.go2rtc_credentials().rtsp_password == c.rtsp_password)
    a1 = load(vec["vectors"][0]["secret"]).go2rtc_credentials()
    a3 = load(vec["vectors"][2]["secret"]).go2rtc_credentials()
    check("credentials: changing one character of the secret changes both passwords",
          a1.api_password != a3.api_password and a1.rtsp_password != a3.rtsp_password)

    # ---- never logged / never in repr -------------------------------------------------------
    leaks = [SECRET, SECRET.encode().hex(), repr(SECRET.encode())]
    with Captured() as cap:
        mm = load(SECRET)
        c = mm.go2rtc_credentials()
        derived = [c.api_password, c.rtsp_password]
        mm.enabled()
        for x in (SECRET, OTHER, b"", None, SECRET.encode(), "é" * 43, 7):
            mm.matches(x)
        texts = [repr(mm), str(mm), repr(c), str(c), repr(mm.enabled), repr(mm.matches),
                 repr(mm.go2rtc_credentials)]
        for name in dir(mm):
            if name.startswith("_"):
                continue
            try:
                texts.append(repr(getattr(mm, name)))
                texts.append(str(getattr(mm, name)))
            except Exception:  # noqa: BLE001
                pass
        for n in ("__repr__", "__str__"):
            texts.append(getattr(type(c), n)(c))
        e, etext = load_exit(SECRET31)
        mm = load(SECRET)
    blob = cap.text() + etext + "\n".join(texts)
    check("never logged: secret absent from stdout/stderr/logging/warnings/repr/str of module and exposed objects",
          not any(s in blob for s in leaks))
    check("never logged: derived passwords absent from output, logging and repr/str of the credentials object",
          not any(p in blob for p in derived), "derived password leaked through repr/str/log")
    check("never logged: operations produce no output at all", cap.text() == "", repr(cap.text()))
    check("never logged: scratch data dir has no files", list(Path(scratch.name).iterdir()) == [])
    check("never logged: public attributes of the module do not hold the secret as str or bytes",
          not any((isinstance(getattr(mm, n), str) and SECRET in getattr(mm, n))
                  or (isinstance(getattr(mm, n), (bytes, bytearray)) and SECRET.encode() in bytes(getattr(mm, n)))
                  for n in dir(mm) if not n.startswith("_")))

    # ---- environment restored for the outside world ------------------------------------------
    os.environ.pop(VAR, None)
    sys.modules.pop("appsecret", None)
    check("test cleanup left no secret in os.environ", VAR not in os.environ and
          {k: v for k, v in os.environ.items() if k != "SENTINEL_DATA"} == {k: v for k, v in before_env.items()
                                                                          if k not in (VAR, "SENTINEL_DATA")})
    scratch.cleanup()
    n_ok = sum(PASS)
    print("%d/%d passed" % (n_ok, len(PASS)))
    sys.exit(0 if n_ok == len(PASS) else 1)


if __name__ == "__main__":
    main()
