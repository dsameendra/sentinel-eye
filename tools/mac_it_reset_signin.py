"""Integration test: real auth.py CLI via canonical launch.py bootstrap (PLAN U-60, AC-233, AC-128).

Runs cleanly with NO arguments in CI:
    .venv/bin/python3 tools/mac_it_reset_signin.py

Uses a scratch data directory (never data/) and a scratch Resources/ layout hosting the real
mac/SentinelEye/Resources/launch.py and app/. Uses the bundled Python interpreter when present,
otherwise the repo .venv Python or sys.executable.

Verifies:
  1. `launch.py script app/auth.py list-users` lists both seeded users (role and 2fa flag)
  2. `launch.py script app/auth.py reset-password <user>` accepts the new password via non-tty
     stdin (auth.py:909-910), never via argv or environment; login with the new password succeeds,
     old password fails, and the other user's password is unchanged
  3. `launch.py script app/auth.py disable-2fa <user>` turns off 2FA and list-users reflects it
  4. PYTHON* environment variables are ignored under `-I` and no __pycache__ is written under app/
  5. Unknown user and too-short password exit non-zero cleanly
"""
from __future__ import annotations

import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
APP_DIR = ROOT / "app"
REAL_LAUNCH_PY = ROOT / "mac" / "SentinelEye" / "Resources" / "launch.py"

PASS: list[bool] = []


def check(name: str, ok: bool, extra: str = "") -> None:
    PASS.append(bool(ok))
    detail = " ".join(str(extra).split())[:300]
    print(("PASS " if ok else "FAIL ") + name + (f"  [{detail}]" if detail and not ok else ""))


def finish() -> None:
    print(f"{sum(PASS)}/{len(PASS)} passed")
    sys.exit(0 if PASS and all(PASS) else 1)


def pick_python() -> str:
    """Use the bundled interpreter when present, else .venv python, else sys.executable."""
    candidates = [
        ROOT / "mac" / "build" / "out" / "Sentinel Eye.app" / "Contents" / "Resources" / "python" / "bin" / "python3.14",
        ROOT / "mac" / "build" / "out" / "Sentinel Eye.app" / "Contents" / "Resources" / "python" / "bin" / "python3",
        ROOT / ".venv" / "bin" / "python3",
    ]
    for path in candidates:
        if path.is_file() and os.access(path, os.X_OK):
            return str(path)
    return sys.executable


def clean_env(data_dir: Path) -> dict[str, str]:
    env = {
        "SENTINEL_DATA": str(data_dir),
        "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
        "HOME": str(data_dir),
        # Deliberately poison PYTHON* to confirm `-I` ignores them.
        "PYTHONPATH": "/nonexistent-evil-pythonpath",
        "PYTHONHOME": "/nonexistent-evil-pythonhome",
    }
    return env


def run_launch(
    python_exe: str,
    launch_py: Path,
    data_dir: Path,
    subargs: list[str],
    stdin_text: str | None = None,
) -> subprocess.CompletedProcess[str]:
    argv = [python_exe, "-I", "-B", str(launch_py), "script", "app/auth.py", *subargs]
    return subprocess.run(
        argv,
        input=stdin_text,
        capture_output=True,
        text=True,
        env=clean_env(data_dir),
        timeout=30,
    )


def run_auth_helper(python_exe: str, app_dir: Path, data_dir: Path, code: str) -> subprocess.CompletedProcess[str]:
    env = clean_env(data_dir)
    # Helper runs directly against the scratch data dir (no -I) solely to seed/verify DB state.
    env.pop("PYTHONPATH", None)
    env.pop("PYTHONHOME", None)
    env["PYTHONPATH"] = str(app_dir)
    return subprocess.run(
        [python_exe, "-B", "-c", code],
        capture_output=True,
        text=True,
        env=env,
        timeout=30,
    )


def main() -> None:
    python_exe = pick_python()
    check("launch.py exists", REAL_LAUNCH_PY.is_file(), str(REAL_LAUNCH_PY))
    check("app/auth.py exists", (APP_DIR / "auth.py").is_file(), str(APP_DIR / "auth.py"))
    if not (REAL_LAUNCH_PY.is_file() and (APP_DIR / "auth.py").is_file()):
        finish()

    with tempfile.TemporaryDirectory(prefix="sentinel-reset-it-") as tmp:
        tmp_path = Path(tmp)
        data_dir = tmp_path / "data"
        data_dir.mkdir(mode=0o700)

        # Build a scratch Resources/ layout containing real launch.py and a copy of app/
        # so we can assert zero __pycache__ writes under Resources/app without touching repo files.
        res_dir = tmp_path / "Resources"
        res_dir.mkdir(mode=0o700)
        launch_py = res_dir / "launch.py"
        shutil.copy2(REAL_LAUNCH_PY, launch_py)
        scratch_app = res_dir / "app"
        shutil.copytree(
            APP_DIR,
            scratch_app,
            ignore=shutil.ignore_patterns("__pycache__", "*.pyc"),
        )

        old_alice_pw = "AliceOldPass!123"
        new_alice_pw = "AliceNewPass!456"
        bob_pw = "BobStayPass!789"

        # Seed two accounts: alice (admin, with 2FA enabled) and bob (viewer, no 2FA).
        seed_code = f"""
import time
import auth
auth.create_user("alice", {old_alice_pw!r}, "admin")
alice = auth.get_user_by_name("alice")
secret, _uri = auth.totp_begin(alice["id"])
code = auth.totp_at(secret, int(time.time() // 30))
auth.totp_confirm(alice["id"], code)
auth.create_user("bob", {bob_pw!r}, "viewer")
assert auth.enabled(), "auth should be enabled"
print("SEEDED")
"""
        seed_res = run_auth_helper(python_exe, scratch_app, data_dir, seed_code)
        check(
            "seed two scratch accounts (alice admin+2fa, bob viewer)",
            seed_res.returncode == 0 and "SEEDED" in seed_res.stdout,
            seed_res.stderr or seed_res.stdout,
        )
        if seed_res.returncode != 0:
            finish()

        # 1. list-users via canonical launch.py form
        res_list = run_launch(python_exe, launch_py, data_dir, ["list-users"])
        check("list-users exit 0", res_list.returncode == 0, res_list.stderr)
        lines = [ln for ln in res_list.stdout.splitlines() if ln.strip()]
        alice_line = next((ln for ln in lines if ln.startswith("alice ")), "")
        bob_line = next((ln for ln in lines if ln.startswith("bob ")), "")
        check("list-users shows alice admin 2fa", "admin" in alice_line and "2fa" in alice_line, alice_line)
        check("list-users shows bob viewer without 2fa", "viewer" in bob_line and "2fa" not in bob_line, bob_line)
        check(
            "list-users does not print sign-in-off banner",
            "sign-in is off" not in res_list.stdout,
            res_list.stdout,
        )

        # 2. reset-password alice via non-tty stdin (auth.py:909-910)
        reset_argv = [python_exe, "-I", "-B", str(launch_py), "script", "app/auth.py", "reset-password", "alice"]
        check("reset-password argv omits new password", all(new_alice_pw not in a for a in reset_argv))

        proc = subprocess.Popen(
            reset_argv,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            env=clean_env(data_dir),
        )
        # Inspect ps output while child runs (best-effort; macOS ps always available).
        ps_leak = False
        try:
            ps_res = subprocess.run(
                ["ps", "-p", str(proc.pid), "-o", "args="],
                capture_output=True,
                text=True,
                timeout=5,
            )
            if new_alice_pw in ps_res.stdout or old_alice_pw in ps_res.stdout:
                ps_leak = True
        except Exception:
            pass
        out, err = proc.communicate(input=new_alice_pw + "\n", timeout=30)
        check("reset-password ps args contain no password", not ps_leak)
        check("reset-password exit 0", proc.returncode == 0, err)
        check("reset-password stdout confirms alice", "alice" in out.lower(), out)
        check("reset-password stdout/stderr do not echo password", new_alice_pw not in out and new_alice_pw not in err)

        # Verify login with new password succeeds, old password fails, bob unchanged.
        verify_code = f"""
import auth
u_old = auth.authenticate("alice", {old_alice_pw!r})
u_new = auth.authenticate("alice", {new_alice_pw!r})
u_bob = auth.authenticate("bob", {bob_pw!r})
print(f"old={{u_old is not None}} new={{u_new is not None}} bob={{u_bob is not None}}")
"""
        ver_res = run_auth_helper(python_exe, scratch_app, data_dir, verify_code)
        check("verify auth helper exit 0", ver_res.returncode == 0, ver_res.stderr)
        check(
            "login with old alice password fails",
            "old=False" in ver_res.stdout,
            ver_res.stdout,
        )
        check(
            "login with new alice password succeeds",
            "new=True" in ver_res.stdout,
            ver_res.stdout,
        )
        check(
            "bob login with original password still succeeds",
            "bob=True" in ver_res.stdout,
            ver_res.stdout,
        )

        # 3. disable-2fa alice via canonical launch.py form
        res_2fa = run_launch(python_exe, launch_py, data_dir, ["disable-2fa", "alice"])
        check("disable-2fa exit 0", res_2fa.returncode == 0, res_2fa.stderr)
        check("disable-2fa stdout confirms alice", "alice" in res_2fa.stdout.lower(), res_2fa.stdout)

        res_list2 = run_launch(python_exe, launch_py, data_dir, ["list-users"])
        alice_line2 = next((ln for ln in res_list2.stdout.splitlines() if ln.startswith("alice ")), "")
        check("list-users shows 2fa removed for alice", bool(alice_line2) and "2fa" not in alice_line2, alice_line2)

        check_2fa_code = """
import auth
u = auth.get_user_by_name("alice")
print(f"has_totp={bool(u and u['has_totp'])}")
"""
        c2fa_res = run_auth_helper(python_exe, scratch_app, data_dir, check_2fa_code)
        check("alice has_totp is False in DB", c2fa_res.returncode == 0 and "has_totp=False" in c2fa_res.stdout, c2fa_res.stdout)

        # 4. Negative cases: unknown user and too-short password
        res_ghost = run_launch(python_exe, launch_py, data_dir, ["disable-2fa", "ghost"])
        check("unknown user exits non-zero", res_ghost.returncode != 0, res_ghost.stdout)
        check("unknown user reports missing user", "ghost" in res_ghost.stderr, res_ghost.stderr)

        res_short = run_launch(python_exe, launch_py, data_dir, ["reset-password", "alice"], stdin_text="short\n")
        check("too-short password exits non-zero", res_short.returncode != 0, res_short.stdout)

        # 5. Zero __pycache__ written under scratch Resources/app
        pycaches = list(scratch_app.rglob("__pycache__"))
        check("no __pycache__ written under Resources/app", len(pycaches) == 0, str(pycaches))

    finish()


if __name__ == "__main__":
    main()
