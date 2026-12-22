"""Channel path overrides are hidden from non-admins in GET /api/settings (U-84; docs/mac/PARITY.md B-009), and the
auth module stops calling playback.db a throwaway cache (B-020).

`sub_path`, `main_path` and `playback_path` are free-form RTSP paths and can carry a token in their query string.
The spec says "redact" without choosing how, so a redacted field may be absent, null or "". Everything else about a
channel must stay what an admin sees, admins (and a no-accounts install) keep the full values, and redacting one
response must not blank the live settings or settings.json.

Offline: in-process TestClient, no lifespan, no go2rtc, no recorder, a scratch SENTINEL_DATA.

   pip install -r requirements-dev.txt
   .venv/bin/python3 tools/test_settings_redaction.py
"""
import json
import os
import shutil
import sys
import tempfile
from pathlib import Path

DATA = tempfile.mkdtemp(prefix="se-redaction-")
os.environ["SENTINEL_DATA"] = DATA
for k in ("SENTINEL_ADMIN_PASSWORD", "SENTINEL_APP_SECRET", "SENTINEL_APP_MODE"):
    os.environ.pop(k, None)
sys.path.insert(0, "app")
import settings as cfg
from settings import Channel, Connection, Settings

FIELDS = ("sub_path", "main_path", "playback_path")
TOKENS = ("SUBTOK1f3a", "MAINTOK9c2e", "PBTOK77d0", "SUBTOK2b41", "PBTOK3e55")
SAVED = {
    "c1": {"sub_path": f"/Streaming/Channels/102?token={TOKENS[0]}",
           "main_path": f"/Streaming/Channels/101?token={TOKENS[1]}",
           "playback_path": f"/Streaming/tracks/101?token={TOKENS[2]}"},
    "c2": {"sub_path": f"/cam/sub?auth={TOKENS[3]}", "main_path": "", "playback_path": ""},
    "c3": {"sub_path": "", "main_path": "", "playback_path": f"/Streaming/tracks/301?auth={TOKENS[4]}"},
    "c4": {"sub_path": "", "main_path": "", "playback_path": ""},
}
# saved before `server` is imported, so the app starts from these settings
cfg.save(Settings(
    connection=Connection(host="192.0.2.10", username="recorder-user", password="recorder-pw-marker"),
    channels=[Channel(id=cid, channel=n, name=f"Cam {n}", sub_fps="12", aspect="16:9", enabled=n != 3, **paths)
              for n, (cid, paths) in enumerate(SAVED.items(), 1)],
))

import auth
import server
from fastapi.testclient import TestClient

PASS = []
PW = "correct horse battery"


def check(name, ok, extra=""):
    ok = bool(ok)
    PASS.append(ok)
    print(("PASS " if ok else "FAIL ") + name + (f"  [{str(extra)[:220]}]" if extra and not ok else ""))


server.db.init()


def client(ip="testclient"):
    return TestClient(server.app, client=(ip, 50000), follow_redirects=False, raise_server_exceptions=False)


def signed_in(name):
    c = client()
    r = c.post("/api/auth/login", json={"username": name, "password": PW, "remember": False})
    assert r.status_code == 200, (name, r.status_code, r.text)
    return c


def paths_of(body):
    return {ch["id"]: {f: ch.get(f) for f in FIELDS} for ch in body["channels"]}


def rest_of(body):
    return [{k: v for k, v in ch.items() if k not in FIELDS} for ch in body["channels"]]


def full_view(label, c):
    r = c.get("/api/settings")
    ok = r.status_code == 200
    check(f"{label}: full channel path overrides", ok and paths_of(r.json()) == SAVED, r.text[:220])
    return r.json() if ok else None


def redacted_view(label, c, admin):
    r = c.get("/api/settings")
    if r.status_code != 200:
        check(f"{label}: GET /api/settings answers 200", False, r.status_code)
        return
    body = r.json()
    check(f"{label}: no path token anywhere in the response", not [t for t in TOKENS if t in r.text],
          [t for t in TOKENS if t in r.text])
    for f in FIELDS:
        seen = {ch["id"]: ch.get(f) for ch in body["channels"]}
        check(f"{label}: {f} redacted on every channel (absent, null or empty)",
              all(v in (None, "") for v in seen.values()), seen)
    check(f"{label}: same channels, and every other channel field matches the admin's",
          rest_of(body) == rest_of(admin), (rest_of(body), rest_of(admin)))
    check(f"{label}: connection is still redacted", set(body["connection"]) == {"channel_zero", "configured"},
          body["connection"])
    check(f"{label}: no recorder credential or address",
          not any(t in r.text for t in ("recorder-user", "recorder-pw-marker", "192.0.2.10")))
    check(f"{label}: display and the other sections match the admin's",
          {k: v for k, v in body.items() if k not in ("channels", "connection")}
          == {k: v for k, v in admin.items() if k not in ("channels", "connection")})


def intact(label, admin_client):
    full_view(f"{label}: admin afterwards", admin_client)
    live = {c.id: {f: getattr(c, f) for f in FIELDS} for c in server.current().channels}
    check(f"{label}: the live settings still hold the paths", live == SAVED, live)
    disk = json.loads((Path(DATA) / "settings.json").read_text())
    check(f"{label}: settings.json still holds the paths", paths_of(disk) == SAVED, paths_of(disk))


def main():
    # -- no accounts: whoever reaches the app is the admin
    admin_noacct = full_view("no accounts", client())
    check("precondition: the overrides were loaded from the scratch settings",
          admin_noacct is not None and paths_of(admin_noacct) == SAVED)

    for name, role in (("ada", "admin"), ("vic", "viewer"), ("opal", "operator")):
        auth.create_user(name, PW, role)
    ada, vic, opal = signed_in("ada"), signed_in("vic"), signed_in("opal")

    admin = full_view("admin", ada)
    if admin is None:
        return
    r = client().get("/api/settings")
    check("signed out: 401 and no token", r.status_code == 401 and not any(t in r.text for t in TOKENS), r.status_code)

    redacted_view("viewer", vic, admin)
    intact("after a viewer read", ada)
    redacted_view("operator", opal, admin)
    intact("after an operator read", ada)

    # an operator may save the display section; neither the answer nor the file may be affected
    d = opal.get("/api/settings").json()["display"]
    d["fit"] = "contain" if d["fit"] == "cover" else "cover"
    r = opal.put("/api/display", json=d)
    check("operator PUT /api/display: 200 and no path token in the answer",
          r.status_code == 200 and not any(t in r.text for t in TOKENS), r.status_code)
    intact("after an operator display save", ada)

    auth.set_config({"bypass_cidrs": ["192.168.1.0/24"], "bypass_role": "viewer"})
    lan = client("192.168.1.50")
    check("precondition: the trusted-network peer is a viewer", lan.get("/api/auth/me").json().get("role") == "viewer")
    redacted_view("trusted-network viewer", lan, ada.get("/api/settings").json())
    auth.set_config({"bypass_role": "operator"})
    redacted_view("trusted-network operator", client("192.168.1.50"), ada.get("/api/settings").json())
    intact("after trusted-network reads", ada)

    # -- B-020: playback.db also holds bookmarks and calibration history, which cannot be rebuilt
    doc = " ".join((auth.__doc__ or "").split()).lower()
    check("auth docstring no longer calls playback.db safe to delete", bool(doc) and "safe to delete" not in doc, doc)
    check("auth docstring, if it mentions playback.db, names the bookmarks and calibration history in it",
          "playback.db" not in doc or ("bookmark" in doc and "calibration" in doc), doc)


if __name__ == "__main__":
    try:
        main()
    finally:
        shutil.rmtree(DATA, ignore_errors=True)
    print(f"\n{sum(PASS)}/{len(PASS)} passed")
    sys.exit(0 if PASS and all(PASS) else 1)
