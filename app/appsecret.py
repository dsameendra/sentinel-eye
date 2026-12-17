"""Loopback app secret for the macOS app, and the go2rtc credentials derived from it (U-11).

The native Mac app starts the backend with SENTINEL_APP_SECRET in its environment (docs/mac/SPEC.md
SEC-a). Under run.sh and Docker the variable is never set, so this module is disabled and nothing
changes. When it is set, the value is read exactly once at import and removed from os.environ
straight away, so child processes (ffmpeg, go2rtc, anything spawned later) never inherit it. That
removal also happens when the value is rejected as too short, so a bad secret is not left lying
in the environment either.

Import this module only by its flat name `appsecret`, once per process (no reload, alias or re-import):
the variable is popped at first import, so a second import would see it unset and enabled() would be
False. That is the fail-open direction for the no-accounts gate that relies on enabled().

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
import os
import sys

_VAR = "SENTINEL_APP_SECRET"
_MIN_LEN = 32  # a 32-byte random secret is 43 base64url chars; below 32 chars is not enough entropy
_USER = "sentinel"
_API_LABEL = "sentinel-eye/go2rtc-api/v1"
_RTSP_LABEL = "sentinel-eye/go2rtc-rtsp/v1"


def _load():
    # pop first: the variable must leave the environment even when we then refuse to start
    raw = os.environ.pop(_VAR, None)
    if raw is None:
        return None
    try:
        key = raw.encode("ascii")
    except UnicodeEncodeError:
        key = b""
    if len(key) < _MIN_LEN:
        # deliberately says nothing about the value itself
        sys.exit(f"{_VAR} is set but is not a valid secret (need at least {_MIN_LEN} ASCII characters)")
    return key


_KEY = _load()


class Go2rtcCredentials:
    """User names and passwords for go2rtc's API and RTSP listeners; repr never shows passwords."""

    __slots__ = ("api_user", "api_password", "rtsp_user", "rtsp_password")

    def __init__(self, api_user, api_password, rtsp_user, rtsp_password):
        self.api_user = api_user
        self.api_password = api_password
        self.rtsp_user = rtsp_user
        self.rtsp_password = rtsp_password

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
    if isinstance(value, str):
        try:
            value = value.encode("ascii")
        except UnicodeEncodeError:
            return False  # the secret is ASCII, so a non-ASCII candidate can never match
    elif not isinstance(value, bytes):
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
