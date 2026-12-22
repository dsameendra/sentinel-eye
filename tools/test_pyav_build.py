"""Checks for U-71 PyAV source build against LGPL ffmpeg (AC-910, D-05 (a)).

Verifies the contract for `mac/build/build-pyav.sh` and `mac/build/pins.env`:
- `mac/build/build-pyav.sh` exists, is executable (`+x`), and passes `bash -n`.
- Static hygiene under `mac/build/**`: no `/opt/homebrew`, no `which ffmpeg`,
  and no unpinned `$PATH` `ffmpeg` (with planted-violation self-tests).
- `mac/build/pins.env` preserves all existing U-70 pins (`XCODEGEN_*`,
  `PYTHON_*`, `GO2RTC_*`, `FFMPEG_*`, `FFMPEG_GPG_FINGERPRINT`) and defines
  `PYAV_VERSION` (matching `requirements.txt` `av==...`), `PYAV_URL` (HTTPS),
  and valid 64-hex lowercase `PYAV_SHA256`.
- `mac/build/build-pyav.sh` security & LGPL checks:
  - verifies sdist SHA-256 against `PYAV_SHA256` before building
  - builds from source with `--no-binary` (`av` or `:all:`) against bundled
    LGPL ffmpeg (`PKG_CONFIG_PATH` / `FFMPEG_DIR`)
  - isolates `pip` (`--isolated` and `PIP_CONFIG_FILE=/dev/null`)
  - asserts no `libx264` or `libx265` dylibs/libraries exist in output
- `tools/test_export.py` exists and passes `py_compile`.

Run:
    /Users/dsameendra/Developer/sentinel-eye/.venv/bin/python3 tools/test_pyav_build.py

Uses synthetic scratch directories only; never touches `data/`, real footage, or the network.
"""
import os
import py_compile
import re
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve()
ROOT = HERE.parent.parent
BUILD_DIR = ROOT / "mac" / "build"

BUILD_PYAV_SH = BUILD_DIR / "build-pyav.sh"
PINS_ENV = BUILD_DIR / "pins.env"
REQUIREMENTS_TXT = ROOT / "requirements.txt"
TEST_EXPORT_PY = ROOT / "tools" / "test_export.py"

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


def parse_requirements_av_version(path):
    """Return pinned version from `av==...` in requirements.txt, or None."""
    for raw_line in path.read_text(encoding="utf-8").splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#"):
            continue
        m = re.match(r"^av==([A-Za-z0-9._+-]+)(?:\s|$|#)", line)
        if m:
            return m.group(1)
    return None


def active_code_lines(text):
    """Yield (lineno, line) for non-blank, non-comment lines."""
    for lineno, raw in enumerate(text.splitlines(), start=1):
        stripped = raw.strip()
        if not stripped or stripped.startswith("#"):
            continue
        yield lineno, raw


# Regexes for static hygiene across mac/build/** (matches U-70 test_bundle_scripts.py).
RE_OPT_HOMEBREW = re.compile(r"/opt/homebrew")
RE_WHICH_FFMPEG = re.compile(r"\bwhich\s+ffmpeg\b")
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
                violations.append(f"{rel}:{lineno}: references unpinned PATH ffmpeg")
    return violations


def run_bash_n(path):
    return subprocess.run(["bash", "-n", str(path)], capture_output=True, text=True)


def test_build_pyav_script_exists_and_parses():
    exists = BUILD_PYAV_SH.is_file()
    check("mac/build/build-pyav.sh exists", exists, str(BUILD_PYAV_SH))
    if not exists:
        check("mac/build/build-pyav.sh is executable", False, "missing file")
        check("mac/build/build-pyav.sh passes bash -n", False, "missing file")
        return

    check(
        "mac/build/build-pyav.sh is executable",
        os.access(BUILD_PYAV_SH, os.X_OK),
        f"mode={oct(BUILD_PYAV_SH.stat().st_mode & 0o777)}",
    )
    proc = run_bash_n(BUILD_PYAV_SH)
    check(
        "mac/build/build-pyav.sh passes bash -n",
        proc.returncode == 0,
        proc.stderr or proc.stdout,
    )


def test_static_hygiene():
    with tempfile.TemporaryDirectory(prefix="u71-hygiene-") as d:
        tmp = Path(d)
        (tmp / "clean.sh").write_text(
            "#!/bin/bash\n"
            "# /opt/homebrew comment is ignored\n"
            "# which ffmpeg comment is ignored\n"
            "# ffmpeg -version comment is ignored\n"
            '"$FFMPEG_DIR/bin/ffmpeg" -version\n',
            encoding="utf-8",
        )
        check(
            "hygiene scanner allows clean script and comments",
            len(scan_build_hygiene(tmp)) == 0,
        )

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


def test_pins_env_contract():
    if not PINS_ENV.is_file():
        check("pins.env readable", False, "missing file")
        return

    vals = parse_env_file(PINS_ENV)
    sha_re = re.compile(r"^[0-9a-f]{64}$")

    # Existing U-70 pins must be preserved.
    exact_pins = {
        "XCODEGEN_VERSION": "2.49.1",
        "XCODEGEN_SHA256": "85a9fc411a8d0c1679093b9cd56f6cc4d6b360758eb8a0819cc730e10730f63b",
        "PYTHON_VERSION": "3.14.11",
        "PYTHON_SHA256": "31560ea435133f1f81691492e56a84471e618ce242a835eb87e24c79c57c993c",
        "GO2RTC_VERSION": "v1.9.14",
        "GO2RTC_SHA256": "919b78adc759d6b3883d1e1b2ac915ac0985bb903ff1897b4d228527bd64690c",
        "FFMPEG_VERSION": "9.0.3",
        "FFMPEG_SHA256": "ca9648b3add91f598ae8fecdddc18d8e58adc210efff22fd14a3ed39664aa7da",
        "FFMPEG_GPG_FINGERPRINT": "FCF986EA15E6E293A5644F10B4322F04D67658D8",
    }
    for key, expected in exact_pins.items():
        actual = vals.get(key)
        check(
            f"pins.env preserves {key}",
            actual == expected,
            f"expected={expected!r} got={actual!r}",
        )

    for key in (
        "XCODEGEN_URL",
        "PYTHON_TAG",
        "PYTHON_FILE",
        "PYTHON_URL",
        "GO2RTC_FILE",
        "GO2RTC_URL",
        "FFMPEG_FILE",
        "FFMPEG_URL",
        "FFMPEG_ASC_URL",
    ):
        v = vals.get(key, "")
        check(f"pins.env preserves non-empty {key}", bool(v), f"got={v!r}")

    # New U-71 PyAV pins.
    req_av = parse_requirements_av_version(REQUIREMENTS_TXT) if REQUIREMENTS_TXT.is_file() else None
    check("requirements.txt pins av==...", bool(req_av), f"got={req_av!r}")

    pyav_ver = vals.get("PYAV_VERSION", "")
    check(
        "pins.env defines PYAV_VERSION matching requirements.txt",
        bool(req_av) and pyav_ver == req_av,
        f"expected={req_av!r} got={pyav_ver!r}",
    )

    pyav_url = vals.get("PYAV_URL", "")
    check(
        "pins.env defines HTTPS PYAV_URL",
        pyav_url.startswith("https://"),
        f"got={pyav_url!r}",
    )

    pyav_sha = vals.get("PYAV_SHA256", "")
    check(
        "pins.env defines valid 64-hex PYAV_SHA256",
        bool(sha_re.match(pyav_sha)),
        f"got={pyav_sha!r}",
    )


def test_build_pyav_security_and_lgpl():
    if not BUILD_PYAV_SH.is_file():
        for name in (
            "build-pyav.sh verifies sdist SHA-256 against PYAV_SHA256 before building",
            "build-pyav.sh builds with --no-binary for av",
            "build-pyav.sh links against bundled LGPL ffmpeg (PKG_CONFIG_PATH or FFMPEG_DIR)",
            "build-pyav.sh isolates pip with --isolated",
            "build-pyav.sh isolates pip with PIP_CONFIG_FILE=/dev/null",
            "build-pyav.sh asserts no libx264 or libx265 in output",
        ):
            check(name, False, "build-pyav.sh missing")
        return

    text = BUILD_PYAV_SH.read_text(encoding="utf-8")
    active = "\n".join(line for _, line in active_code_lines(text))

    # 1. SHA-256 verification before building
    sha_match = re.search(r"\b(?:shasum\s+-a\s+256|sha256sum)\b", active)
    has_pyav_sha = "PYAV_SHA256" in active
    build_match = re.search(r"\bpip\s+(?:wheel|install)\b", active)
    sha_before_build = bool(
        sha_match
        and has_pyav_sha
        and (build_match is None or sha_match.start() < build_match.start())
    )
    check(
        "build-pyav.sh verifies sdist SHA-256 against PYAV_SHA256 before building",
        sha_before_build,
        "expected shasum -a 256 / sha256sum referencing PYAV_SHA256 before pip build",
    )

    # 2. Build from source with --no-binary
    has_no_binary = bool(re.search(r"--no-binary(?:=|\s+)(?:av|:all:)", active))
    check(
        "build-pyav.sh builds with --no-binary for av",
        has_no_binary,
        "expected '--no-binary av', '--no-binary=av', or '--no-binary :all:'",
    )

    # 3. Link against bundled LGPL ffmpeg
    has_ffmpeg_link = ("PKG_CONFIG_PATH" in active) or ("FFMPEG_DIR" in active)
    check(
        "build-pyav.sh links against bundled LGPL ffmpeg (PKG_CONFIG_PATH or FFMPEG_DIR)",
        has_ffmpeg_link,
        "expected PKG_CONFIG_PATH or FFMPEG_DIR in active lines",
    )

    # 4. Isolated pip environment
    check(
        "build-pyav.sh isolates pip with --isolated",
        "--isolated" in active,
        "missing --isolated",
    )
    check(
        "build-pyav.sh isolates pip with PIP_CONFIG_FILE=/dev/null",
        "PIP_CONFIG_FILE=/dev/null" in active,
        "missing PIP_CONFIG_FILE=/dev/null",
    )

    # 5. Assert no libx264 or libx265 dylibs/libraries exist in output
    checks_both_explicit = ("libx264" in active) and ("libx265" in active)
    checks_glob = bool(re.search(r"libx26(?:\*|\[45\])", active))
    check(
        "build-pyav.sh asserts no libx264 or libx265 in output",
        checks_both_explicit or checks_glob,
        "expected active check for libx264 and libx265 (or libx26* / libx26[45])",
    )


def test_export_suite_unchanged():
    exists = TEST_EXPORT_PY.is_file()
    check("tools/test_export.py exists", exists, str(TEST_EXPORT_PY))
    if not exists:
        check("tools/test_export.py passes py_compile", False, "missing file")
        return

    with tempfile.TemporaryDirectory(prefix="u71-pyc-") as d:
        cfile = Path(d) / "test_export.pyc"
        try:
            py_compile.compile(str(TEST_EXPORT_PY), cfile=str(cfile), doraise=True)
            check("tools/test_export.py passes py_compile", True)
        except py_compile.PyCompileError as exc:
            check("tools/test_export.py passes py_compile", False, str(exc))


def main():
    test_build_pyav_script_exists_and_parses()
    test_static_hygiene()
    test_pins_env_contract()
    test_build_pyav_security_and_lgpl()
    test_export_suite_unchanged()
    passed = sum(RESULTS)
    total = len(RESULTS)
    print(f"\n{passed}/{total} passed")
    return 0 if passed == total else 1


if __name__ == "__main__":
    sys.exit(main())
