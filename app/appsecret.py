"""Loopback app secret for the macOS app, and the go2rtc credentials derived from it (U-11).

The native Mac app starts the backend with SENTINEL_APP_SECRET in its environment (docs/mac/SPEC.md
SEC-a). Under run.sh and Docker the variable is never set, so this module is disabled and nothing
changes. When it is set, the value is read exactly once at import and removed from os.environ
straight away, so child processes (ffmpeg, go2rtc, anything spawned later) never inherit it. That
removal also happens when the value is rejected as too short, so a bad secret is not left lying
in the environment either.

Import this module only by its flat name `appsecret`; any other name raises ImportError. The variable is
popped at first import, so a second copy would see it unset and enabled() would be False, the fail-open
direction for the no-accounts gate. A reload keeps the key already loaded. The secret must match
[A-Za-z0-9_-]{32,}. SENTINEL_APP_MODE (not secret, not popped) set without a secret stops the backend.

Do not catch SystemExit around this import. A rejected value is popped before the exit so it never reaches
child processes, which means a re-import after a caught SystemExit sees the variable unset and enabled()
False. The Mac app's guardian always sets SENTINEL_APP_MODE=1, so such a re-import exits again instead.

Limit of the pickle/copy refusal on Go2rtcCredentials: it stops accidental serialisation (logging, queues,
caches). It is not a barrier against code already running in this process, which can register a copyreg
reducer or read the slots directly. The threat model is a different local user or process, not in-process code.

Nothing here logs, prints or exposes the secret or the derived passwords: the state lives in
underscore names and the credentials object has a repr that leaves the passwords out.

go2rtc credentials (SEC-b item 1): password = base64url (no padding, first 43 characters) of
HMAC-SHA256(key = ASCII bytes of the secret string, message = a fixed label). The key is the
string as carried in the variable, NOT its base64-decoded form; the Swift side derives the same
values (tools/vectors/go2rtc_creds.json is shared by both test suites).
"""
import base64
import hashlib
import hmac
import ipaddress
import os
import re
import sys

if __name__ != "appsecret":
    # Why: the secret is popped at first import, so a second copy of this module under another name
    # (app.appsecret, an alias) would find the variable gone and report enabled() False, which is the
    # fail-open direction for the no-accounts gate.
    raise ImportError("import this module as `appsecret` (flat name), never under another name")

_VAR = "SENTINEL_APP_SECRET"
_MODE_VAR = "SENTINEL_APP_MODE"  # not secret, not popped: says "the Mac app started me"
_ALPHABET = re.compile(r"[A-Za-z0-9_-]{32,}")  # base64url of >= 24 random bytes; nothing else
_MIN_LEN = 32  # a 32-byte random secret is 43 base64url chars; below 32 chars is not enough entropy
_USER = "sentinel"
_API_LABEL = "sentinel-eye/go2rtc-api/v1"
_RTSP_LABEL = "sentinel-eye/go2rtc-rtsp/v1"
_STREAM_LABEL = b"sentinel-eye/go2rtc-stream/v1"
# D-18 hello (rev 2, U-98): a longer, different label than the go2rtc ones, then NUL-separated nonce bytes, purpose and the
# connection's endpoints. v1 (no endpoints) is withdrawn and never validates.
_HELLO_LABEL = b"sentinel-eye/app-hello/v2"


def _load():
    # pop first: the variable must leave the environment even when we then refuse to start
    raw = os.environ.pop(_VAR, None)
    if raw is None:
        if os.environ.get(_MODE_VAR):
            # app mode without a secret must fail closed, never run as an unprotected plain backend
            sys.exit(f"{_MODE_VAR} is set but {_VAR} is missing")
        return None
    # fullmatch, not match/$: "$" would let a trailing newline through
    if not _ALPHABET.fullmatch(raw):
        # deliberately says nothing about the value itself
        sys.exit(f"{_VAR} is set but is not a valid secret "
                 f"(need at least {_MIN_LEN} characters from A-Z a-z 0-9 - _)")
    return raw.encode("ascii")


# importlib.reload re-executes this file in the same module dict; the variable is gone by then, so keep
# the key already loaded instead of silently turning the gate off.
if "_KEY" not in globals():
    _KEY = _load()


class Go2rtcCredentials:
    """User names and passwords for go2rtc's API and RTSP listeners; repr never shows passwords.

    Pickle and copy are refused to stop accidental serialisation (logging, queues, caches). That is not a
    barrier against code already running in this process, which can register a copyreg reducer or read the
    slots directly; the threat model is a different local user or process.
    """

    __slots__ = ("api_user", "api_password", "rtsp_user", "rtsp_password")

    def __init__(self, api_user, api_password, rtsp_user, rtsp_password):
        self.api_user = api_user
        self.api_password = api_password
        self.rtsp_user = rtsp_user
        self.rtsp_password = rtsp_password

    def _refuse(self, *args, **kwargs):
        raise TypeError("Go2rtcCredentials holds passwords and cannot be pickled or copied")

    # pickle (every protocol), copy and deepcopy would all put the passwords somewhere unmanaged
    __reduce__ = __reduce_ex__ = __getstate__ = __copy__ = __deepcopy__ = _refuse

    def __repr__(self):
        return f"Go2rtcCredentials(api_user={self.api_user!r}, rtsp_user={self.rtsp_user!r}, passwords=<hidden>)"

    __str__ = __repr__


def enabled():
    """True only when the app started this backend with a valid secret."""
    return _KEY is not None


def matches(value):
    """Constant-time check of a presented secret (str or bytes); anything else, or unset, is False."""
    if _KEY is None:
        return False
    # exact types: a subclass can override encode() or comparison and lie about its content
    if type(value) is str:
        try:
            value = value.encode("ascii")
        except UnicodeEncodeError:
            return False  # the secret is ASCII, so a non-ASCII candidate can never match
    elif type(value) is not bytes:
        return False
    return bool(hmac.compare_digest(_KEY, value))


def _derive(label):
    mac = hmac.new(_KEY, label.encode("utf-8"), hashlib.sha256).digest()
    return base64.urlsafe_b64encode(mac).decode("ascii").rstrip("=")[:43]


def go2rtc_credentials():
    """Derive the go2rtc API and RTSP credentials; raises when no secret is set."""
    if _KEY is None:
        raise RuntimeError("no app secret is set")
    return Go2rtcCredentials(_USER, _derive(_API_LABEL), _USER, _derive(_RTSP_LABEL))


def internal_stream_name(public_name: str) -> str:
    """Derive the opaque internal go2rtc stream name for a public stream name (SEC-b item 5, AC-012/035).

    Returns 32 lowercase hex characters of HMAC-SHA256(secret, label NUL public_name).
    Raises RuntimeError when no app secret is set.
    """
    if not enabled():
        raise RuntimeError("app secret is not enabled")
    digest = hmac.new(_KEY, _STREAM_LABEL + b"\x00" + public_name.encode("utf-8"), hashlib.sha256).hexdigest()
    return digest[:32]


def _norm_host(host):
    """Normal form of an IP literal for the hello message (SEC-a2): lowercase, no zone id, IPv4-mapped IPv6 as IPv4,
    RFC 5952 for IPv6. Anything that is not an IP literal (hostname, empty, brackets, leading zeros) raises ValueError."""
    if type(host) is not str or not host:
        raise ValueError("endpoint host is not an IP literal")
    ip = ipaddress.ip_address(host.split("%")[0])
    if ip.version == 6 and ip.ipv4_mapped is not None:
        ip = ip.ipv4_mapped
    return str(ip)


def _norm_port(port):
    if type(port) is not int or not 1 <= port <= 65535:
        raise ValueError("endpoint port is not a port number")
    return str(port)


def hello_proof(nonce_bytes, purpose, server, client):
    """D-18 v2 proof for GET /api/app/hello, bound to the connection the request arrived on:
    base64url(HMAC-SHA256(secret, label NUL nonce NUL purpose NUL serverHost NUL serverPort NUL clientHost NUL
    clientPort))[:43]. Ports are 1-65535 (0 is refused). server and client are (host, port) pairs, ASGI scope["server"] and scope["client"].

    Raises RuntimeError when no secret is set and ValueError when an endpoint is missing or not an IP literal and port.
    The fixed label and the NUL separators keep this domain-separated from the go2rtc derivations, so no nonce or
    purpose can make it return either of those passwords.
    """
    if _KEY is None:
        raise RuntimeError("no app secret is set")
    try:
        (sh, sp), (ch, cp) = server, client
    except (TypeError, ValueError):
        raise ValueError("endpoint is not a (host, port) pair") from None
    fields = [_norm_host(sh), _norm_port(sp), _norm_host(ch), _norm_port(cp)]
    msg = b"\x00".join([_HELLO_LABEL, bytes(nonce_bytes), purpose.encode("ascii")] + [f.encode("ascii") for f in fields])
    mac = hmac.new(_KEY, msg, hashlib.sha256).digest()
    return base64.urlsafe_b64encode(mac).decode("ascii").rstrip("=")[:43]
