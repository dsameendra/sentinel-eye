"""Dump the settings JSON schema and auth defaults the macOS app's Codable models are checked against
(U-20, AC-611). Runs against a scratch SENTINEL_DATA that this script creates and deletes: the real data/ is
never touched.

    .venv/bin/python3 tools/dump_settings_schema.py [--out DIR | --check]
"""
import argparse
import json
import os
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
FIXTURES = os.path.join(ROOT, "mac", "SentinelCore", "Tests", "Fixtures")
# GET /api/settings redacts the connection for non-admins (app/server.py); keep this list in step with it.
REDACTED_FOR_NON_ADMIN = ["connection"]

CHILD = r'''
import json, sys
sys.path.insert(0, "app")
import settings, auth
print(json.dumps({"schema": settings.Settings.model_json_schema(), "auth_config_defaults": auth.CONFIG_DEFAULTS}))
'''


def fresh():
    with tempfile.TemporaryDirectory() as scratch:
        env = {k: v for k, v in os.environ.items() if k not in ("SENTINEL_DATA", "SENTINEL_APP_SECRET")}
        env["SENTINEL_DATA"] = scratch
        r = subprocess.run([sys.executable, "-c", CHILD], cwd=ROOT, env=env, capture_output=True, text=True, timeout=120)
    if r.returncode != 0:
        sys.exit("schema dump failed:\n" + r.stderr[-800:])
    d = json.loads(r.stdout.strip().splitlines()[-1])
    d["redacted_for_non_admin"] = REDACTED_FOR_NON_ADMIN
    return d


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--check", action="store_true")
    ap.add_argument("--out")
    a = ap.parse_args()
    doc = fresh()
    if a.check:
        try:
            with open(os.path.join(FIXTURES, "settings_schema.json")) as f:
                have = json.load(f)
        except (OSError, ValueError):
            have = None
        if have != doc:
            sys.exit("stale or missing settings_schema.json. Regenerate with: .venv/bin/python3 tools/dump_settings_schema.py")
        print("settings schema fixture is current")
        return
    out = a.out or FIXTURES
    os.makedirs(out, exist_ok=True)
    with open(os.path.join(out, "settings_schema.json"), "w") as f:
        f.write(json.dumps(doc, indent=2, sort_keys=True) + "\n")


if __name__ == "__main__":
    main()
