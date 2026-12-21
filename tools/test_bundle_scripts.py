"""Checks for U-70 macOS bundle build scripts (AC-122, AC-101, AC-124, M-021, E-018).

CLI contract expected by these tests for the U-70 bundle scripts:

    bash mac/build/build-bundle.sh ...
    bash mac/build/build-ffmpeg.sh ...
    bash mac/build/verify-bundle.sh <app_path> [pins_env]

`mac/build/verify-bundle.sh` verifies a `.app` bundle and exits 0 only when:
- Required layout exists under `Contents/Resources/`:
  `app/`, `web/`, `bin/go2rtc`, `bin/ffmpeg`, `bin/ffprobe`, `python/`,
  `guardian.py`, `launch.py`, `serve.py`.
- No forbidden entries exist anywhere inside the bundle:
  `.env`, `data/`, `.git`, or a `git` binary.
- No GPL codec artifacts (`libx264`, `libx265` dylibs/files) exist inside the bundle.
- `Contents/MacOS/SentinelEye` contains no `SENTINEL_EYE_DEV_BACKEND_URL` string.
- If `pins_env` is passed (or default `mac/build/pins.env` is used), any `pins.env`
  manifest inside the bundle matches it and all pinned SHA-256 values are valid and match.

Run:
    /Users/dsameendra/Developer/sentinel-eye/.venv/bin/python3 tools/test_bundle_scripts.py

Uses synthetic scratch directories only; never touches `data/`, real footage, or the network.
"""
import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve()
ROOT = HERE.parent.parent
BUILD_DIR = ROOT / "mac" / "build"

BUILD_BUNDLE_SH = BUILD_DIR / "build-bundle.sh"
BUILD_FFMPEG_SH = BUILD_DIR / "build-ffmpeg.sh"
VERIFY_BUNDLE_SH = BUILD_DIR / "verify-bundle.sh"
PINS_ENV = BUILD_DIR / "pins.env"

RESULTS = []


def check(name, ok, extra=""):
    RESULTS.append(bool(ok))
    detail = " ".join(str(extra).split())[:220]
    print(("PASS " if ok else "FAIL ") + name + (f"  [{detail}]" if detail and not ok else ""))


def parse_env_file(path):
    """Parse simple KEY=VALUE lines from a pins.env file (ignoring comments/blank lines)."""
    values = {}
    for raw_line in path.read_text(encoding="utf-8").splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#"):
            continue
        if line.startswith("export "):
            line = line[len("export "):].strip()
        if "=" not in line:
            continue
        key, val = line.split("=", 1)
        key = key.strip()
        val = val.strip()
        if len(val) >= 2 and val[0] == val[-1] and val[0] in ("'", '"'):
            val = val[1:-1]
        values[key] = val
    return values


def active_code_lines(text):
    """Yield (lineno, line) for non-blank, non-comment lines."""
    for lineno, raw in enumerate(text.splitlines(), start=1):
        stripped = raw.strip()
        if not stripped or stripped.startswith("#"):
            continue
        yield lineno, raw


# Regexes for static hygiene across mac/build/** (deferred U-04 follow-up).
RE_OPT_HOMEBREW = re.compile(r"/opt/homebrew")
RE_WHICH_FFMPEG = re.compile(r"\bwhich\s+ffmpeg\b")
# Unpinned `$PATH` ffmpeg invocation: `ffmpeg` as a command token NOT preceded by `/`, `$`, or identifier char.
RE_UNPINNED_FFMPEG = re.compile(r"(?:^|[;&|`(]\s*|\|\|\s*|&&\s*|env\s+)ffmpeg(?:\s|$)")


def scan_build_hygiene(build_dir):
    """Return list of hygiene violations under `build_dir`."""
    violations = []
    if not build_dir.is_dir():
        return [f"missing build dir: {build_dir}"]
    for path in sorted(build_dir.rglob("*")):
        if not path.is_file():
            continue
        try:
            text = path.read_text(encoding="utf-8")
        except UnicodeDecodeError:
            continue
        rel = path.relative_to(build_dir)
        for lineno, line in active_code_lines(text):
            if RE_OPT_HOMEBREW.search(line):
                violations.append(f"{rel}:{lineno}: references /opt/homebrew")
            if RE_WHICH_FFMPEG.search(line):
                violations.append(f"{rel}:{lineno}: references 'which ffmpeg'")
            if RE_UNPINNED_FFMPEG.search(line):
                # Allow lines that explicitly invoke a pinned path/var before ffmpeg; regex already excludes / and $.
                violations.append(f"{rel}:{lineno}: references unpinned PATH ffmpeg")
    return violations


def run_bash_n(path):
    return subprocess.run(["bash", "-n", str(path)], capture_output=True, text=True)


def run_verify_bundle(app_path, pins_path=None):
    cmd = ["bash", str(VERIFY_BUNDLE_SH), str(app_path)]
    if pins_path is not None:
        cmd.append(str(pins_path))
    return subprocess.run(cmd, cwd=str(ROOT), capture_output=True, text=True)


def compile_stub_binary(dest, extra_c=""):
    """Compile a minimal Mach-O executable using system clang/cc, or fall back to a shell stub."""
    cc = shutil.which("cc")
    if cc:
        with tempfile.TemporaryDirectory(prefix="u70-stub-") as td:
            src = Path(td) / "stub.c"
            src.write_text(f"{extra_c}\nint main(void) {{ return 0; }}\n", encoding="utf-8")
            proc = subprocess.run([cc, "-O0", str(src), "-o", str(dest)], capture_output=True, text=True)
            if proc.returncode == 0:
                os.chmod(dest, 0o755)
                return
    content = "#!/bin/sh\n"
    if extra_c:
        content += f"# {extra_c}\n"
    content += "exit 0\n"
    dest.write_text(content, encoding="utf-8")
    os.chmod(dest, 0o755)


def make_synthetic_pins(path, overrides=None):
    vals = {
        "XCODEGEN_VERSION": "2.49.1",
        "XCODEGEN_SHA256": "85a9fc411a8d0c1679093b9cd56f6cc4d6b360758eb8a0819cc730e10730f63b",
        "PYTHON_VERSION": "3.14.11",
        "PYTHON_SHA256": "31560ea435133f1f81691492e56a84471e618ce242a835eb87e24c79c57c993c",
        "FFMPEG_VERSION": "9.0.3",
        "FFMPEG_SHA256": "ca9648b3add91f598ae8fecdddc18d8e58adc210efff22fd14a3ed39664aa7da",
        "FFMPEG_GPG_FINGERPRINT": "FCF986EA15E6E293A5644F10B4322F04D67658D8",
        "GO2RTC_VERSION": "v1.9.14",
        "GO2RTC_SHA256": "919b78adc759d6b3883d1e1b2ac915ac0985bb903ff1897b4d228527bd64690c",
    }
    if overrides:
        vals.update(overrides)
    path.write_text("".join(f"{k}={v}\n" for k, v in vals.items()), encoding="utf-8")
    return path


def make_synthetic_bundle(base_dir, *, dev_backend_url=False, pins_overrides=None):
    """Create a minimal compliant synthetic SentinelEye.app under `base_dir`."""
    app = base_dir / "SentinelEye.app"
    macos = app / "Contents" / "MacOS"
    res = app / "Contents" / "Resources"
    bin_dir = res / "bin"
    py_bin = res / "python" / "bin"
    (res / "app").mkdir(parents=True)
    (res / "web").mkdir(parents=True)
    bin_dir.mkdir(parents=True)
    py_bin.mkdir(parents=True)
    macos.mkdir(parents=True)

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

    extra_c = (
        'const char *sentinel_dev_marker = "SENTINEL_EYE_DEV_BACKEND_URL";'
        if dev_backend_url
        else ""
    )
    compile_stub_binary(macos / "SentinelEye", extra_c=extra_c)

    for exe in (bin_dir / "go2rtc", bin_dir / "ffmpeg", bin_dir / "ffprobe", py_bin / "python3.14"):
        compile_stub_binary(exe)

    (res / "app" / "server.py").write_text("# synthetic server\n", encoding="utf-8")
    (res / "web" / "index.html").write_text("<!doctype html><title>synthetic</title>\n", encoding="utf-8")
    (res / "launch.py").write_text("# synthetic launch\n", encoding="utf-8")
    (res / "guardian.py").write_text("# synthetic guardian\n", encoding="utf-8")
    (res / "serve.py").write_text("# synthetic serve\n", encoding="utf-8")
    make_synthetic_pins(res / "pins.env", overrides=pins_overrides)
    return app


def test_static_hygiene():
    # Verify scanner catches planted violations in a scratch fixture dir.
    with tempfile.TemporaryDirectory(prefix="u70-hygiene-") as d:
        tmp = Path(d)
        (tmp / "clean.sh").write_text(
            "#!/bin/bash\n"
            "# /opt/homebrew comment is ignored\n"
            "# which ffmpeg comment is ignored\n"
            "# ffmpeg -version comment is ignored\n"
            '"$RES/bin/ffmpeg" -version\n',
            encoding="utf-8",
        )
        check("hygiene scanner allows clean script and comments", len(scan_build_hygiene(tmp)) == 0)

        (tmp / "bad_hb.sh").write_text("PATH=/opt/homebrew/bin:$PATH\n", encoding="utf-8")
        check(
            "hygiene scanner catches /opt/homebrew",
            any("/opt/homebrew" in v for v in scan_build_hygiene(tmp)),
        )
        (tmp / "bad_hb.sh").unlink()

        (tmp / "bad_which.sh").write_text("FF=$(which ffmpeg)\n", encoding="utf-8")
        check(
            "hygiene scanner catches 'which ffmpeg'",
            any("which ffmpeg" in v for v in scan_build_hygiene(tmp)),
        )
        (tmp / "bad_which.sh").unlink()

        (tmp / "bad_path.sh").write_text("ffmpeg -hide_banner -version\n", encoding="utf-8")
        check(
            "hygiene scanner catches unpinned PATH ffmpeg",
            any("unpinned PATH ffmpeg" in v for v in scan_build_hygiene(tmp)),
        )

    violations = scan_build_hygiene(BUILD_DIR)
    check(
        "mac/build/** has no /opt/homebrew, 'which ffmpeg', or unpinned PATH ffmpeg",
        len(violations) == 0,
        "; ".join(violations),
    )


def test_scripts_exist_and_parse():
    for label, path, need_exec in (
        ("mac/build/build-bundle.sh", BUILD_BUNDLE_SH, True),
        ("mac/build/build-ffmpeg.sh", BUILD_FFMPEG_SH, True),
        ("mac/build/verify-bundle.sh", VERIFY_BUNDLE_SH, True),
        ("mac/build/pins.env", PINS_ENV, False),
    ):
        exists = path.is_file()
        check(f"{label} exists", exists, str(path))
        if not exists:
            if need_exec:
                check(f"{label} is executable", False, "missing file")
            check(f"{label} passes bash -n", False, "missing file")
            continue
        if need_exec:
            check(
                f"{label} is executable",
                os.access(path, os.X_OK),
                f"mode={oct(path.stat().st_mode & 0o777)}",
            )
        proc = run_bash_n(path)
        check(f"{label} passes bash -n", proc.returncode == 0, proc.stderr or proc.stdout)


def test_pins_env_contract():
    if not PINS_ENV.is_file():
        check("pins.env readable", False, "missing file")
        return

    vals = parse_env_file(PINS_ENV)
    check(
        "pins.env preserves XCODEGEN_VERSION=2.49.1",
        vals.get("XCODEGEN_VERSION") == "2.49.1",
        f"got={vals.get('XCODEGEN_VERSION')!r}",
    )
    check(
        "pins.env preserves XCODEGEN_SHA256",
        vals.get("XCODEGEN_SHA256") == "85a9fc411a8d0c1679093b9cd56f6cc4d6b360758eb8a0819cc730e10730f63b",
        f"got={vals.get('XCODEGEN_SHA256')!r}",
    )

    for key in ("PYTHON_VERSION", "FFMPEG_VERSION", "GO2RTC_VERSION"):
        v = vals.get(key, "")
        check(f"pins.env defines non-empty {key}", bool(v), f"got={v!r}")

    sha_re = re.compile(r"^[0-9a-f]{64}$")
    for key in ("PYTHON_SHA256", "FFMPEG_SHA256", "GO2RTC_SHA256"):
        v = vals.get(key, "")
        check(f"pins.env defines valid 64-hex {key}", bool(sha_re.match(v)), f"got={v!r}")

    fpr = vals.get("FFMPEG_GPG_FINGERPRINT", "")
    check(
        "pins.env defines 40-hex uppercase FFMPEG_GPG_FINGERPRINT",
        bool(re.match(r"^[0-9A-F]{40}$", fpr)),
        f"got={fpr!r}",
    )


def test_verify_bundle_negative():
    if not VERIFY_BUNDLE_SH.is_file():
        for name in (
            "verify-bundle.sh passes on compliant synthetic bundle",
            "verify-bundle.sh fails on .env inside bundle",
            "verify-bundle.sh fails on data/ inside bundle",
            "verify-bundle.sh fails on .git inside bundle",
            "verify-bundle.sh fails on git binary inside bundle",
            "verify-bundle.sh fails on libx264 inside bundle",
            "verify-bundle.sh fails on libx265 inside bundle",
            "verify-bundle.sh fails on SENTINEL_EYE_DEV_BACKEND_URL in Release binary",
            "verify-bundle.sh fails on pins.env SHA-256 mismatch",
            "verify-bundle.sh fails on missing launch.py",
            "verify-bundle.sh fails on missing guardian.py",
            "verify-bundle.sh fails on missing serve.py",
        ):
            check(name, False, "verify-bundle.sh missing")
        return

    with tempfile.TemporaryDirectory(prefix="u70-verify-") as d:
        tmp = Path(d)
        pins = make_synthetic_pins(tmp / "pins.env")

        # 1. Compliant baseline
        ok_app = make_synthetic_bundle(tmp / "ok")
        res = run_verify_bundle(ok_app, pins)
        check(
            "verify-bundle.sh passes on compliant synthetic bundle",
            res.returncode == 0,
            f"rc={res.returncode} stdout={res.stdout} stderr={res.stderr}",
        )

        # 2. Forbidden entries: .env, data/, .git, git binary
        def check_violation(label, mutate, use_pins=pins, dev_url=False, pins_overrides=None):
            case_dir = tmp / re.sub(r"[^a-z0-9]+", "_", label.lower()).strip("_")
            app = make_synthetic_bundle(
                case_dir,
                dev_backend_url=dev_url,
                pins_overrides=pins_overrides,
            )
            if mutate:
                mutate(app)
            r = run_verify_bundle(app, use_pins)
            check(label, r.returncode != 0, f"expected non-zero, got rc={r.returncode} stdout={r.stdout}")

        check_violation(
            "verify-bundle.sh fails on .env inside bundle",
            lambda app: (app / "Contents" / "Resources" / ".env").write_text("SECRET=x\n", encoding="utf-8"),
        )
        check_violation(
            "verify-bundle.sh fails on data/ inside bundle",
            lambda app: (app / "Contents" / "Resources" / "data").mkdir(),
        )
        check_violation(
            "verify-bundle.sh fails on .git inside bundle",
            lambda app: (app / "Contents" / "Resources" / ".git").mkdir(),
        )
        check_violation(
            "verify-bundle.sh fails on git binary inside bundle",
            lambda app: compile_stub_binary(app / "Contents" / "Resources" / "bin" / "git"),
        )

        # 3. Forbidden GPL codec artifacts: libx264, libx265
        check_violation(
            "verify-bundle.sh fails on libx264 inside bundle",
            lambda app: (app / "Contents" / "Resources" / "bin" / "libx264.164.dylib").write_bytes(b"fake"),
        )
        check_violation(
            "verify-bundle.sh fails on libx265 inside bundle",
            lambda app: (app / "Contents" / "Resources" / "bin" / "libx265.209.dylib").write_bytes(b"fake"),
        )

        # 4. Release binary contains SENTINEL_EYE_DEV_BACKEND_URL
        check_violation(
            "verify-bundle.sh fails on SENTINEL_EYE_DEV_BACKEND_URL in Release binary",
            None,
            dev_url=True,
        )

        # 5. pins.env / SHA-256 mismatch
        check_violation(
            "verify-bundle.sh fails on pins.env SHA-256 mismatch",
            None,
            pins_overrides={"FFMPEG_SHA256": "0" * 64},
        )

        # 6. Missing required bundle layout files
        check_violation(
            "verify-bundle.sh fails on missing launch.py",
            lambda app: (app / "Contents" / "Resources" / "launch.py").unlink(),
        )
        check_violation(
            "verify-bundle.sh fails on missing guardian.py",
            lambda app: (app / "Contents" / "Resources" / "guardian.py").unlink(),
        )
        check_violation(
            "verify-bundle.sh fails on missing serve.py",
            lambda app: (app / "Contents" / "Resources" / "serve.py").unlink(),
        )


def test_build_ffmpeg_security():
    if not BUILD_FFMPEG_SH.is_file():
        for name in (
            "build-ffmpeg.sh runs gpg --verify against FFMPEG_GPG_FINGERPRINT",
            "build-ffmpeg.sh checks SHA-256 and exits on mismatch",
            "build-ffmpeg.sh passes --disable-gpl",
            "build-ffmpeg.sh does not pass --enable-libx264",
            "build-ffmpeg.sh does not pass --enable-libx265",
        ):
            check(name, False, "build-ffmpeg.sh missing")
        return

    text = BUILD_FFMPEG_SH.read_text(encoding="utf-8")
    active = "\n".join(line for _, line in active_code_lines(text))

    check(
        "build-ffmpeg.sh runs gpg --verify against FFMPEG_GPG_FINGERPRINT",
        bool(re.search(r"gpg\b.*--verify", active)) and "FFMPEG_GPG_FINGERPRINT" in active,
        "expected 'gpg --verify' and FFMPEG_GPG_FINGERPRINT in active lines",
    )
    check(
        "build-ffmpeg.sh checks SHA-256 and exits on mismatch",
        ("shasum" in active or "sha256sum" in active) and ("FFMPEG_SHA256" in active or "mismatch" in active.lower()),
        "expected SHA-256 verification referencing FFMPEG_SHA256 / mismatch",
    )
    check(
        "build-ffmpeg.sh passes --disable-gpl",
        "--disable-gpl" in active,
        "missing --disable-gpl",
    )
    check(
        "build-ffmpeg.sh does not pass --enable-libx264",
        "--enable-libx264" not in active,
        "found forbidden --enable-libx264",
    )
    check(
        "build-ffmpeg.sh does not pass --enable-libx265",
        "--enable-libx265" not in active,
        "found forbidden --enable-libx265",
    )


def main():
    test_static_hygiene()
    test_scripts_exist_and_parse()
    test_pins_env_contract()
    test_verify_bundle_negative()
    test_build_ffmpeg_security()
    passed = sum(RESULTS)
    total = len(RESULTS)
    print(f"\n{passed}/{total} passed")
    return 0 if passed == total else 1


if __name__ == "__main__":
    sys.exit(main())
