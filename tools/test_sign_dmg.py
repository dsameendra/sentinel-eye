"""Fail-first checks for U-72 macOS signing, entitlements, DMG, and checksum (AC-123, AC-133, AC-905, M-022, D-09).

CLI contract expected by these tests for the U-72 scripts (dry run with throw-away identity only):

    bash mac/build/sign.sh <app_path> --identity <identity> [--export-key-out <path>] [--credentials-out <path>]
    bash mac/build/make-dmg.sh <app_path> [output_dmg]

`mac/build/sign.sh` signs a `.app` bundle inside-out with hardened runtime (`--options runtime`) and:
- Signs bundled `python3.14`, `go2rtc`, `ffmpeg`, and `ffprobe` with `--options runtime` and WITHOUT
  `com.apple.security.cs.allow-dyld-environment-variables`.
- Refuses (non-zero exit, creates no file) any key/credential output path under `~/Desktop`,
  `~/Documents`, `~/Library/Mobile Documents`, or any iCloud container path reported by `brctl status`.
- Never invokes `xattr`.

`mac/build/make-dmg.sh` builds a DMG from a signed `.app` bundle and:
- Verifies the DMG with `hdiutil verify`.
- Generates a SHA-256 checksum file with `shasum -a 256`.
- Refuses a missing or placeholder/incomplete `.app` bundle cleanly (non-zero exit).

Run:
    /Users/dsameendra/Developer/sentinel-eye/.venv/bin/python3 tools/test_sign_dmg.py

Uses synthetic scratch directories and a throw-away temp HOME only; never touches `data/`,
real signing identities, `~/Desktop`, `~/Documents`, `~/Library/Mobile Documents`, or the network.
"""
import os
import plistlib
import re
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve()
ROOT = HERE.parent.parent
BUILD_DIR = ROOT / "mac" / "build"

SIGN_SH = BUILD_DIR / "sign.sh"
MAKE_DMG_SH = BUILD_DIR / "make-dmg.sh"
ENTITLEMENTS_PLIST = ROOT / "mac" / "SentinelEye" / "Resources" / "SentinelEye.entitlements"
README_MD = ROOT / "README.md"
SENTINEL_EYE_SRC = ROOT / "mac" / "SentinelEye"
DMG_SRC = BUILD_DIR / "dmg"

RESULTS = []


def check(name, ok, extra=""):
    RESULTS.append(bool(ok))
    detail = " ".join(str(extra).split())[:220]
    print(("PASS " if ok else "FAIL ") + name + (f"  [{detail}]" if detail and not ok else ""))


def active_code_lines(text):
    """Yield (lineno, line) for non-blank, non-comment lines."""
    for lineno, raw in enumerate(text.splitlines(), start=1):
        stripped = raw.strip()
        if not stripped or stripped.startswith("#"):
            continue
        yield lineno, raw


# Regexes for static hygiene (same rules as test_bundle_scripts.py).
RE_OPT_HOMEBREW = re.compile(r"/opt/homebrew")
RE_WHICH_FFMPEG = re.compile(r"\bwhich\s+ffmpeg\b")
RE_UNPINNED_FFMPEG = re.compile(r"(?:^|[;&|`(]\s*|\|\|\s*|&&\s*|env\s+)ffmpeg(?:\s|$)")
# Forbidden user-facing quarantine/xattr instructions (PLAN U-72, AC-905).
RE_FORBIDDEN_XATTR = re.compile(r"com\.apple\.quarantine|xattr +-[a-z]", re.IGNORECASE)
# Forbidden entitlement for AC-133.
ALLOW_DYLD_KEY = "com.apple.security.cs.allow-dyld-environment-variables"
DISABLE_LIB_VAL_KEY = "com.apple.security.cs.disable-library-validation"


def scan_script_hygiene(paths):
    """Return list of hygiene violations across the given script paths."""
    violations = []
    for path in paths:
        if not path.is_file():
            continue
        text = path.read_text(encoding="utf-8")
        name = path.name
        for lineno, line in active_code_lines(text):
            if RE_OPT_HOMEBREW.search(line):
                violations.append(f"{name}:{lineno}: references /opt/homebrew")
            if RE_WHICH_FFMPEG.search(line):
                violations.append(f"{name}:{lineno}: references 'which ffmpeg'")
            if RE_UNPINNED_FFMPEG.search(line):
                violations.append(f"{name}:{lineno}: references unpinned PATH ffmpeg")
    return violations


def run_bash_n(path):
    return subprocess.run(["bash", "-n", str(path)], capture_output=True, text=True)


def make_minimal_fake_app(base_dir):
    """Create a minimal synthetic SentinelEye.app structure in scratch space."""
    app = base_dir / "SentinelEye.app"
    macos = app / "Contents" / "MacOS"
    res = app / "Contents" / "Resources"
    (macos).mkdir(parents=True)
    (res / "bin").mkdir(parents=True)
    (res / "python" / "bin").mkdir(parents=True)
    (app / "Contents" / "Info.plist").write_text(
        '<?xml version="1.0" encoding="UTF-8"?>\n'
        '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" '
        '"http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n'
        '<plist version="1.0"><dict>'
        '<key>CFBundleExecutable</key><string>SentinelEye</string>'
        '<key>CFBundleIdentifier</key><string>local.sentineleye.app</string>'
        '</dict></plist>\n',
        encoding="utf-8",
    )
    for exe in (
        macos / "SentinelEye",
        res / "bin" / "go2rtc",
        res / "bin" / "ffmpeg",
        res / "bin" / "ffprobe",
        res / "python" / "bin" / "python3.14",
    ):
        exe.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        os.chmod(exe, 0o755)
    return app


def test_scripts_exist_and_parse():
    for label, path in (
        ("mac/build/sign.sh", SIGN_SH),
        ("mac/build/make-dmg.sh", MAKE_DMG_SH),
    ):
        exists = path.is_file()
        check(f"{label} exists", exists, str(path))
        if not exists:
            check(f"{label} is executable", False, "missing file")
            check(f"{label} passes bash -n", False, "missing file")
            continue
        check(
            f"{label} is executable",
            os.access(path, os.X_OK),
            f"mode={oct(path.stat().st_mode & 0o777)}",
        )
        proc = run_bash_n(path)
        check(f"{label} passes bash -n", proc.returncode == 0, proc.stderr or proc.stdout)


def test_static_hygiene():
    with tempfile.TemporaryDirectory(prefix="u72-hygiene-") as d:
        tmp = Path(d)
        clean = tmp / "clean.sh"
        clean.write_text(
            "#!/bin/bash\n"
            "# /opt/homebrew\n"
            "# which ffmpeg\n"
            "# ffmpeg -version\n"
            '"$RES/bin/ffmpeg" -version\n',
            encoding="utf-8",
        )
        check("hygiene scanner allows clean script and comments", len(scan_script_hygiene([clean])) == 0)

        bad_hb = tmp / "bad_hb.sh"
        bad_hb.write_text("PATH=/opt/homebrew/bin:$PATH\n", encoding="utf-8")
        check(
            "hygiene scanner catches /opt/homebrew",
            any("/opt/homebrew" in v for v in scan_script_hygiene([bad_hb])),
        )

        bad_which = tmp / "bad_which.sh"
        bad_which.write_text("FF=$(which ffmpeg)\n", encoding="utf-8")
        check(
            "hygiene scanner catches 'which ffmpeg'",
            any("which ffmpeg" in v for v in scan_script_hygiene([bad_which])),
        )

        bad_path = tmp / "bad_path.sh"
        bad_path.write_text("ffmpeg -hide_banner -version\n", encoding="utf-8")
        check(
            "hygiene scanner catches unpinned PATH ffmpeg",
            any("unpinned PATH ffmpeg" in v for v in scan_script_hygiene([bad_path])),
        )

    present = [p for p in (SIGN_SH, MAKE_DMG_SH) if p.is_file()]
    if len(present) < 2:
        check(
            "sign.sh and make-dmg.sh pass static hygiene",
            False,
            f"missing script(s): {[str(p.name) for p in (SIGN_SH, MAKE_DMG_SH) if not p.is_file()]}",
        )
        return
    violations = scan_script_hygiene(present)
    check(
        "sign.sh and make-dmg.sh have no /opt/homebrew, 'which ffmpeg', or unpinned PATH ffmpeg",
        len(violations) == 0,
        "; ".join(violations),
    )


def test_sign_refuses_forbidden_paths():
    if not SIGN_SH.is_file():
        for name in (
            "sign.sh checks Desktop/Documents/Mobile Documents prefixes",
            "sign.sh checks iCloud containers via brctl status",
            "sign.sh never invokes xattr",
            "sign.sh refuses --export-key-out under ~/Desktop",
            "sign.sh refuses --export-key-out under ~/Documents",
            "sign.sh refuses --export-key-out under ~/Library/Mobile Documents",
            "sign.sh refuses --export-key-out inside brctl iCloud container",
        ):
            check(name, False, "sign.sh missing")
        return

    active = "\n".join(line for _, line in active_code_lines(SIGN_SH.read_text(encoding="utf-8")))
    check(
        "sign.sh checks Desktop/Documents/Mobile Documents prefixes",
        all(s in active for s in ("Desktop", "Documents", "Mobile Documents")),
        "expected Desktop, Documents, and Mobile Documents checks in active code",
    )
    check(
        "sign.sh checks iCloud containers via brctl status",
        "brctl" in active and "status" in active,
        "expected 'brctl status' check in active code",
    )
    check(
        "sign.sh never invokes xattr",
        not re.search(r"\bxattr\b", active),
        "found forbidden xattr invocation in sign.sh active code",
    )

    with tempfile.TemporaryDirectory(prefix="u72-sign-home-") as d:
        tmp = Path(d)
        fake_home = tmp / "home"
        desktop = fake_home / "Desktop"
        docs = fake_home / "Documents"
        mobile = fake_home / "Library" / "Mobile Documents"
        icloud_container = tmp / "fake-icloud-container"
        for p in (desktop, docs, mobile, icloud_container):
            p.mkdir(parents=True)

        app = make_minimal_fake_app(tmp / "bundle")

        # Fake brctl script on PATH that reports icloud_container.
        fake_bin = tmp / "fakebin"
        fake_bin.mkdir()
        brctl = fake_bin / "brctl"
        brctl.write_text(
            f"#!/bin/sh\nif [ \"$1\" = \"status\" ]; then\n  echo \"container: {icloud_container}\"\nfi\nexit 0\n",
            encoding="utf-8",
        )
        os.chmod(brctl, 0o755)

        env = os.environ.copy()
        env["HOME"] = str(fake_home)
        env["PATH"] = f"{fake_bin}:{env.get('PATH', '')}"

        cases = (
            ("sign.sh refuses --export-key-out under ~/Desktop", desktop / "throwaway.p12"),
            ("sign.sh refuses --export-key-out under ~/Documents", docs / "throwaway.p12"),
            ("sign.sh refuses --export-key-out under ~/Library/Mobile Documents", mobile / "throwaway.p12"),
            ("sign.sh refuses --export-key-out inside brctl iCloud container", icloud_container / "throwaway.key"),
        )
        for label, target in cases:
            proc = subprocess.run(
                [
                    "bash",
                    str(SIGN_SH),
                    str(app),
                    "--identity",
                    "throwaway-test-identity",
                    "--export-key-out",
                    str(target),
                ],
                cwd=str(ROOT),
                env=env,
                capture_output=True,
                text=True,
            )
            check(
                label,
                proc.returncode != 0 and not target.exists(),
                f"rc={proc.returncode} exists={target.exists()} stderr={proc.stderr} stdout={proc.stdout}",
            )


def test_hardened_runtime_and_entitlements():
    # Always verify the existing SentinelEye.entitlements plist (AC-123 / AC-133).
    ent_exists = ENTITLEMENTS_PLIST.is_file()
    check("SentinelEye.entitlements exists", ent_exists, str(ENTITLEMENTS_PLIST))
    if ent_exists:
        with ENTITLEMENTS_PLIST.open("rb") as f:
            plist = plistlib.load(f)
        check(
            "SentinelEye.entitlements is a plist dictionary",
            isinstance(plist, dict),
            f"type={type(plist).__name__}",
        )
        check(
            "SentinelEye.entitlements does not grant allow-dyld-environment-variables",
            not plist.get(ALLOW_DYLD_KEY, False),
            f"{ALLOW_DYLD_KEY}={plist.get(ALLOW_DYLD_KEY)!r}",
        )
        check(
            "SentinelEye.entitlements grants disable-library-validation",
            plist.get(DISABLE_LIB_VAL_KEY) is True,
            f"{DISABLE_LIB_VAL_KEY}={plist.get(DISABLE_LIB_VAL_KEY)!r}",
        )

    if not SIGN_SH.is_file():
        for name in (
            "sign.sh uses --options runtime for codesign",
            "sign.sh signs bundled python3.14, go2rtc, ffmpeg, ffprobe",
            "sign.sh does not grant allow-dyld-environment-variables",
        ):
            check(name, False, "sign.sh missing")
        return

    active = "\n".join(line for _, line in active_code_lines(SIGN_SH.read_text(encoding="utf-8")))
    check(
        "sign.sh uses --options runtime for codesign",
        bool(re.search(r"codesign\b", active))
        and bool(re.search(r"--options[= ]runtime\b", active)),
        "expected codesign with --options runtime in sign.sh active code",
    )
    missing_bins = [b for b in ("python3.14", "go2rtc", "ffmpeg", "ffprobe") if b not in active]
    check(
        "sign.sh signs bundled python3.14, go2rtc, ffmpeg, ffprobe",
        len(missing_bins) == 0,
        f"missing in active code: {missing_bins}",
    )
    check(
        "sign.sh does not grant allow-dyld-environment-variables",
        ALLOW_DYLD_KEY not in active,
        f"found forbidden {ALLOW_DYLD_KEY} in sign.sh active code",
    )


def test_make_dmg():
    if not MAKE_DMG_SH.is_file():
        for name in (
            "make-dmg.sh generates SHA-256 with shasum -a 256",
            "make-dmg.sh verifies DMG with hdiutil verify",
            "make-dmg.sh refuses missing app bundle",
            "make-dmg.sh refuses placeholder/empty app bundle",
        ):
            check(name, False, "make-dmg.sh missing")
        return

    active = "\n".join(line for _, line in active_code_lines(MAKE_DMG_SH.read_text(encoding="utf-8")))
    check(
        "make-dmg.sh generates SHA-256 with shasum -a 256",
        bool(re.search(r"shasum\s+-a\s+256\b", active)),
        "expected 'shasum -a 256' in make-dmg.sh active code",
    )
    check(
        "make-dmg.sh verifies DMG with hdiutil verify",
        bool(re.search(r"hdiutil\s+verify\b", active)),
        "expected 'hdiutil verify' in make-dmg.sh active code",
    )

    with tempfile.TemporaryDirectory(prefix="u72-dmg-") as d:
        tmp = Path(d)
        missing_app = tmp / "DoesNotExist.app"
        out_missing = tmp / "out-missing.dmg"
        res_missing = subprocess.run(
            ["bash", str(MAKE_DMG_SH), str(missing_app), str(out_missing)],
            cwd=str(ROOT),
            capture_output=True,
            text=True,
        )
        check(
            "make-dmg.sh refuses missing app bundle",
            res_missing.returncode != 0 and not out_missing.exists(),
            f"rc={res_missing.returncode} dmg_exists={out_missing.exists()} stderr={res_missing.stderr}",
        )

        placeholder_app = tmp / "Placeholder.app"
        placeholder_app.mkdir()
        out_placeholder = tmp / "out-placeholder.dmg"
        res_placeholder = subprocess.run(
            ["bash", str(MAKE_DMG_SH), str(placeholder_app), str(out_placeholder)],
            cwd=str(ROOT),
            capture_output=True,
            text=True,
        )
        check(
            "make-dmg.sh refuses placeholder/empty app bundle",
            res_placeholder.returncode != 0 and not out_placeholder.exists(),
            f"rc={res_placeholder.returncode} dmg_exists={out_placeholder.exists()} stderr={res_placeholder.stderr}",
        )


def scan_no_xattr_quarantine(paths):
    hits = []
    for root in paths:
        if not root.exists():
            continue
        files = [root] if root.is_file() else sorted(p for p in root.rglob("*") if p.is_file())
        for path in files:
            try:
                text = path.read_text(encoding="utf-8")
            except (UnicodeDecodeError, OSError):
                continue
            for lineno, line in enumerate(text.splitlines(), start=1):
                if RE_FORBIDDEN_XATTR.search(line):
                    rel = path.relative_to(ROOT) if path.is_relative_to(ROOT) else path
                    hits.append(f"{rel}:{lineno}: {line.strip()[:80]}")
    return hits


def test_readme_and_ui_no_xattr():
    # Self-test regex against planted strings in scratch dir.
    with tempfile.TemporaryDirectory(prefix="u72-xattr-") as d:
        tmp = Path(d)
        bad1 = tmp / "q.md"
        bad1.write_text("Remove com.apple.quarantine first.\n", encoding="utf-8")
        bad2 = tmp / "x.md"
        bad2.write_text("Run xattr -cr /Applications/SentinelEye.app\n", encoding="utf-8")
        ok = tmp / "ok.md"
        ok.write_text("Open System Settings > Privacy & Security > Open Anyway.\n", encoding="utf-8")
        check(
            "xattr regex catches com.apple.quarantine and xattr -cr, ignores clean text",
            len(scan_no_xattr_quarantine([bad1])) == 1
            and len(scan_no_xattr_quarantine([bad2])) == 1
            and len(scan_no_xattr_quarantine([ok])) == 0,
        )

    targets = [README_MD, SENTINEL_EYE_SRC]
    if DMG_SRC.exists():
        targets.append(DMG_SRC)
    hits = scan_no_xattr_quarantine(targets)
    check(
        "README.md and mac/SentinelEye have no com.apple.quarantine or xattr -[a-z]",
        len(hits) == 0,
        "; ".join(hits),
    )


def main():
    test_scripts_exist_and_parse()
    test_static_hygiene()
    test_sign_refuses_forbidden_paths()
    test_hardened_runtime_and_entitlements()
    test_make_dmg()
    test_readme_and_ui_no_xattr()
    passed = sum(RESULTS)
    total = len(RESULTS)
    print(f"\n{passed}/{total} passed")
    return 0 if passed == total else 1


if __name__ == "__main__":
    sys.exit(main())
