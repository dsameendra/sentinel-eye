"""Checks for U-21 macOS lint scripts and project.yml (AC-901, AC-030(b), AC-909, AC-107, M-022).

CLI contract expected by these tests for the U-21 lint scripts:

    bash mac/build/check_no_web.sh [repo_root]
    bash mac/build/check_app_sockets.sh [repo_root]

When `repo_root` is omitted, each script checks the repository containing the script.
When `repo_root` is provided, each script checks that directory (used here with scratch dirs):
- `check_no_web.sh` scans Swift sources under `<repo_root>/mac/` and exits non-zero if any
  file imports `WebKit` or references `WKWebView`.
- `check_app_sockets.sh` scans Swift sources under `<repo_root>/mac/SentinelEye/` and exits
  non-zero if any file references `URLSession`, `URLRequest`, or `WKWebView`, unless its
  repo-relative path (e.g. `mac/SentinelEye/App/Foo.swift`) is listed in
  `<repo_root>/mac/build/app_socket_allowlist.txt` (blank lines and `#` comments ignored).

Run:
    .venv/bin/python3 tools/test_mac_lint_scripts.py

Scratch directories only; never touches `data/`.
"""
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path

try:
    import yaml
except ImportError:
    yaml = None

HERE = Path(__file__).resolve()
ROOT = HERE.parent.parent
BUILD_DIR = ROOT / "mac" / "build"
CHECK_NO_WEB = BUILD_DIR / "check_no_web.sh"
CHECK_APP_SOCKETS = BUILD_DIR / "check_app_sockets.sh"
ALLOWLIST = BUILD_DIR / "app_socket_allowlist.txt"
PROJECT_YML = ROOT / "mac" / "project.yml"

RESULTS = []


def check(name, ok, extra=""):
    RESULTS.append(bool(ok))
    detail = " ".join(str(extra).split())[:200]
    print(("PASS " if ok else "FAIL ") + name + (f"  [{detail}]" if detail and not ok else ""))


def run_script(script, target_root=None):
    cmd = ["bash", str(script)]
    if target_root is not None:
        cmd.append(str(target_root))
    return subprocess.run(cmd, cwd=str(ROOT), capture_output=True, text=True)


def make_scratch_tree(tmp_path, swift_files=None, allowlist_lines=None):
    """Create a minimal scratch repo tree with Swift sources and an allowlist file."""
    allowlist_path = tmp_path / "mac" / "build" / "app_socket_allowlist.txt"
    allowlist_path.parent.mkdir(parents=True, exist_ok=True)
    allowlist_text = "\n".join(allowlist_lines or ["# empty allowlist\n"])
    if allowlist_lines is not None:
        allowlist_text += "\n"
    allowlist_path.write_text(allowlist_text, encoding="utf-8")

    for rel_path, content in (swift_files or {}).items():
        file_path = tmp_path / rel_path
        file_path.parent.mkdir(parents=True, exist_ok=True)
        file_path.write_text(content, encoding="utf-8")
    return tmp_path


def find_remote_package_refs(data):
    """Return any package entries or strings in project.yml that reference a remote URL."""
    hits = []
    if not isinstance(data, dict):
        return hits
    packages = data.get("packages")
    if isinstance(packages, dict):
        for pkg_name, pkg_spec in packages.items():
            if isinstance(pkg_spec, dict):
                if "url" in pkg_spec:
                    hits.append(f"packages.{pkg_name}.url={pkg_spec['url']}")
                for k, v in pkg_spec.items():
                    if isinstance(v, str) and re.search(r"^(https?://|ssh://|git@)", v):
                        hits.append(f"packages.{pkg_name}.{k}={v}")
            elif isinstance(pkg_spec, str) and re.search(r"^(https?://|ssh://|git@)", pkg_spec):
                hits.append(f"packages.{pkg_name}={pkg_spec}")
    return hits


def collect_values_for_key(obj, target_key):
    """Recursively collect all values for `target_key` in nested dicts/lists."""
    found = []
    if isinstance(obj, dict):
        for k, v in obj.items():
            if k == target_key:
                found.append(v)
            found.extend(collect_values_for_key(v, target_key))
    elif isinstance(obj, list):
        for item in obj:
            found.extend(collect_values_for_key(item, target_key))
    return found


def test_check_no_web():
    exists = CHECK_NO_WEB.is_file()
    check("check_no_web.sh exists", exists, str(CHECK_NO_WEB))
    if not exists:
        check("check_no_web.sh is executable", False, "missing file")
        check("check_no_web.sh exits 0 on real repo", False, "missing file")
        check("check_no_web.sh fails on import WebKit", False, "missing file")
        check("check_no_web.sh fails on WKWebView reference", False, "missing file")
        check("check_no_web.sh exits 0 on clean scratch dir", False, "missing file")
        return

    check(
        "check_no_web.sh is executable",
        os.access(CHECK_NO_WEB, os.X_OK),
        f"mode={oct(CHECK_NO_WEB.stat().st_mode & 0o777)}",
    )

    real = run_script(CHECK_NO_WEB)
    check(
        "check_no_web.sh exits 0 on real repo",
        real.returncode == 0,
        f"rc={real.returncode} stdout={real.stdout} stderr={real.stderr}",
    )

    with tempfile.TemporaryDirectory(prefix="u21-noweb-clean-") as d:
        tree = make_scratch_tree(
            Path(d),
            {"mac/SentinelEye/App/Clean.swift": "import SwiftUI\nstruct CleanView: View { var body: some View { EmptyView() } }\n"},
        )
        res = run_script(CHECK_NO_WEB, tree)
        check(
            "check_no_web.sh exits 0 on clean scratch dir",
            res.returncode == 0,
            f"rc={res.returncode} stdout={res.stdout} stderr={res.stderr}",
        )

    with tempfile.TemporaryDirectory(prefix="u21-noweb-import-") as d:
        tree = make_scratch_tree(
            Path(d),
            {"mac/SentinelEye/App/BadImport.swift": "import Foundation\nimport WebKit\n"},
        )
        res = run_script(CHECK_NO_WEB, tree)
        check(
            "check_no_web.sh fails on import WebKit",
            res.returncode != 0,
            f"rc={res.returncode} stdout={res.stdout} stderr={res.stderr}",
        )

    with tempfile.TemporaryDirectory(prefix="u21-noweb-wkwebview-") as d:
        tree = make_scratch_tree(
            Path(d),
            {"mac/SentinelEye/App/BadView.swift": "import AppKit\nfinal class Box { var view: WKWebView? }\n"},
        )
        res = run_script(CHECK_NO_WEB, tree)
        check(
            "check_no_web.sh fails on WKWebView reference",
            res.returncode != 0,
            f"rc={res.returncode} stdout={res.stdout} stderr={res.stderr}",
        )


def test_check_app_sockets():
    script_exists = CHECK_APP_SOCKETS.is_file()
    allowlist_exists = ALLOWLIST.is_file()
    check("check_app_sockets.sh exists", script_exists, str(CHECK_APP_SOCKETS))
    check("app_socket_allowlist.txt exists", allowlist_exists, str(ALLOWLIST))

    if allowlist_exists:
        non_comment = [
            line.strip()
            for line in ALLOWLIST.read_text(encoding="utf-8").splitlines()
            if line.strip() and not line.strip().startswith("#")
        ]
        check(
            "app_socket_allowlist.txt has no non-comment entries initially (AC-030(b))",
            len(non_comment) == 0,
            f"entries={non_comment}",
        )
    else:
        check("app_socket_allowlist.txt has no non-comment entries initially (AC-030(b))", False, "missing file")

    if not script_exists:
        check("check_app_sockets.sh is executable", False, "missing file")
        check("check_app_sockets.sh exits 0 on real repo", False, "missing file")
        check("check_app_sockets.sh exits 0 on clean scratch dir", False, "missing file")
        for sym in ("URLSession", "URLRequest", "WKWebView"):
            check(f"check_app_sockets.sh fails on {sym}", False, "missing file")
        check("check_app_sockets.sh allows file listed in allowlist", False, "missing file")
        return

    check(
        "check_app_sockets.sh is executable",
        os.access(CHECK_APP_SOCKETS, os.X_OK),
        f"mode={oct(CHECK_APP_SOCKETS.stat().st_mode & 0o777)}",
    )

    real = run_script(CHECK_APP_SOCKETS)
    check(
        "check_app_sockets.sh exits 0 on real repo",
        real.returncode == 0,
        f"rc={real.returncode} stdout={real.stdout} stderr={real.stderr}",
    )

    with tempfile.TemporaryDirectory(prefix="u21-sock-clean-") as d:
        tree = make_scratch_tree(
            Path(d),
            {"mac/SentinelEye/App/Clean.swift": "import SwiftUI\nstruct AppView: View { var body: some View { Text(\"ok\") } }\n"},
        )
        res = run_script(CHECK_APP_SOCKETS, tree)
        check(
            "check_app_sockets.sh exits 0 on clean scratch dir",
            res.returncode == 0,
            f"rc={res.returncode} stdout={res.stdout} stderr={res.stderr}",
        )

    for sym, snippet in (
        ("URLSession", "import Foundation\nfunc f() { _ = URLSession.shared }\n"),
        ("URLRequest", "import Foundation\nfunc f(u: URL) { _ = URLRequest(url: u) }\n"),
        ("WKWebView", "import AppKit\nfinal class V { var web: WKWebView? }\n"),
    ):
        with tempfile.TemporaryDirectory(prefix=f"u21-sock-{sym.lower()}-") as d:
            tree = make_scratch_tree(
                Path(d),
                {"mac/SentinelEye/App/Violation.swift": snippet},
            )
            res = run_script(CHECK_APP_SOCKETS, tree)
            check(
                f"check_app_sockets.sh fails on {sym}",
                res.returncode != 0,
                f"rc={res.returncode} stdout={res.stdout} stderr={res.stderr}",
            )

    with tempfile.TemporaryDirectory(prefix="u21-sock-allow-") as d:
        rel = "mac/SentinelEye/App/Allowed.swift"
        tree = make_scratch_tree(
            Path(d),
            {rel: "import Foundation\nfunc f() { _ = URLSession.shared }\n"},
            allowlist_lines=["# permitted for test", rel],
        )
        res = run_script(CHECK_APP_SOCKETS, tree)
        check(
            "check_app_sockets.sh allows file listed in allowlist",
            res.returncode == 0,
            f"rc={res.returncode} stdout={res.stdout} stderr={res.stderr}",
        )


def test_project_yml():
    exists = PROJECT_YML.is_file()
    check("mac/project.yml exists", exists, str(PROJECT_YML))
    if not exists:
        check("mac/project.yml parses as YAML", False, "missing file")
        check("mac/project.yml has no remote package URLs", False, "missing file")
        check("mac/project.yml references local SentinelCore package", False, "missing file")
        check("mac/project.yml sets SWIFT_VERSION to 6.0", False, "missing file")
        check("mac/project.yml sets MACOSX_DEPLOYMENT_TARGET to 26.0", False, "missing file")
        check("mac/project.yml sets LSMultipleInstancesProhibited to true", False, "missing file")
        check("mac/project.yml sets non-empty NSLocalNetworkUsageDescription", False, "missing file")
        check("mac/project.yml sets LSMinimumSystemVersion to 26.0", False, "missing file")
        return

    raw = PROJECT_YML.read_text(encoding="utf-8")
    if yaml is None:
        check("mac/project.yml parses as YAML", False, "PyYAML not installed")
        return

    try:
        data = yaml.safe_load(raw)
        check("mac/project.yml parses as YAML", isinstance(data, dict), f"type={type(data).__name__}")
    except Exception as exc:
        check("mac/project.yml parses as YAML", False, str(exc))
        return

    remote_hits = find_remote_package_refs(data)
    raw_url_hits = re.findall(r"(?:https?|ssh)://\S+|git@\S+", raw)
    all_remote = remote_hits + [u for u in raw_url_hits if u not in str(remote_hits)]
    check(
        "mac/project.yml has no remote package URLs",
        len(all_remote) == 0,
        f"remote={all_remote}",
    )

    packages = data.get("packages") or {}
    sc_pkg = packages.get("SentinelCore")
    has_local_sc = isinstance(sc_pkg, dict) and isinstance(sc_pkg.get("path"), str) and "SentinelCore" in sc_pkg["path"]
    check(
        "mac/project.yml references local SentinelCore package",
        has_local_sc,
        f"packages={packages}",
    )

    swift_versions = [str(v) for v in collect_values_for_key(data, "SWIFT_VERSION")]
    check(
        "mac/project.yml sets SWIFT_VERSION to 6.0",
        "6.0" in swift_versions and all(v == "6.0" for v in swift_versions),
        f"SWIFT_VERSION={swift_versions}",
    )

    deploy_targets = [str(v) for v in collect_values_for_key(data, "MACOSX_DEPLOYMENT_TARGET")]
    check(
        "mac/project.yml sets MACOSX_DEPLOYMENT_TARGET to 26.0",
        "26.0" in deploy_targets and all(v == "26.0" for v in deploy_targets),
        f"MACOSX_DEPLOYMENT_TARGET={deploy_targets}",
    )

    multi = collect_values_for_key(data, "LSMultipleInstancesProhibited")
    check(
        "mac/project.yml sets LSMultipleInstancesProhibited to true",
        any(v is True for v in multi),
        f"LSMultipleInstancesProhibited={multi}",
    )

    local_net = collect_values_for_key(data, "NSLocalNetworkUsageDescription")
    check(
        "mac/project.yml sets non-empty NSLocalNetworkUsageDescription",
        any(isinstance(v, str) and v.strip() != "" for v in local_net),
        f"NSLocalNetworkUsageDescription={local_net}",
    )

    min_sys = [str(v) for v in collect_values_for_key(data, "LSMinimumSystemVersion")]
    check(
        "mac/project.yml sets LSMinimumSystemVersion to 26.0",
        any(v == "26.0" for v in min_sys),
        f"LSMinimumSystemVersion={min_sys}",
    )


def main():
    test_check_no_web()
    test_check_app_sockets()
    test_project_yml()
    passed = sum(RESULTS)
    total = len(RESULTS)
    print(f"\n{passed}/{total} passed")
    return 0 if passed == total else 1


if __name__ == "__main__":
    sys.exit(main())
