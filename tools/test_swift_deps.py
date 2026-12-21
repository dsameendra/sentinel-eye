"""U-03 (deferred from U-01): Swift dependency pinning for mac/SentinelCore. Offline, no `swift` needed (CI runs this on
ubuntu).

  * mac/SentinelCore/Package.resolved must exist and be valid JSON (SwiftPM does NOT write one for a package with no
    dependencies; with zero dependencies it is hand-written as {"pins": [], "version": 3} and `swift test
    --force-resolved-versions` accepts it).
  * Every package URL named in Package.resolved (v2/v3 `pins[].location`, v1 `object.pins[].repositoryURL`) and in
    Package.swift (`.package(url:` ... and `.package(path:`) must be on ALLOWED_URLS. The allow-list is EMPTY today =
    no dependencies at all (a local `path:` dependency is never allowed). Sparkle is added by U-93 together with its
    allow-list entry here; the U-93 author edits ALLOWED_URLS in the same change.
  * The checker functions are proven on planted violations, so an allow-list that silently accepts everything fails.

   .venv/bin/python3 tools/test_swift_deps.py
"""
import json
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PKG_DIR = os.path.join(ROOT, "mac", "SentinelCore")
MANIFEST = os.path.join(PKG_DIR, "Package.swift")
RESOLVED = os.path.join(PKG_DIR, "Package.resolved")

ALLOWED_URLS = []   # exact https URLs, normalised by norm(); empty = no dependencies

PASS = []


def check(name, ok, extra=""):
    ok = bool(ok)
    PASS.append(ok)
    print(("PASS " if ok else "FAIL ") + name + (f"  [{extra}]" if extra else ""))


def norm(url):
    u = url.strip().rstrip("/")
    if u.endswith(".git"):
        u = u[:-4]
    return u.lower()


def resolved_urls(text):
    """URLs pinned by a Package.resolved of any format version; raises ValueError on anything unrecognised."""
    d = json.loads(text)
    if not isinstance(d, dict):
        raise ValueError("not an object")
    if "object" in d:   # version 1
        pins = d["object"].get("pins")
        key = "repositoryURL"
    else:               # versions 2 and 3
        pins = d.get("pins")
        key = "location"
    if not isinstance(pins, list):
        raise ValueError("no pins array")
    out = []
    for p in pins:
        if not isinstance(p, dict) or not isinstance(p.get(key), str):
            raise ValueError("pin without a url")
        out.append(p[key])
    return out


def manifest_urls(text):
    """Every dependency a Package.swift names: `.package(url: "...")`, `.package(name: "x", url: "...")` and
    `.package(path: "...")` (reported as path:<p>, which can never be allowed). Comments are ignored."""
    # strings are kept whole so the // in "https://..." is not taken for a comment
    text = re.sub(r'"(?:\\.|[^"\\\n])*"|/\*.*?\*/|//[^\n]*',
                  lambda m: m.group(0) if m.group(0).startswith('"') else " ", text, flags=re.S)
    out = []
    for m in re.finditer(r"\.package\s*\(", text):
        i, depth = m.end(), 1
        while i < len(text) and depth:   # balanced parentheses (".upToNextMajor(from: ...)" nests)
            depth += {"(": 1, ")": -1}.get(text[i], 0)
            i += 1
        args = text[m.end():i - 1]
        u = re.search(r'\burl\s*:\s*"([^"]+)"', args)
        p = re.search(r'\bpath\s*:\s*"([^"]+)"', args)
        if u:
            out.append(u.group(1))
        elif p:
            out.append("path:" + p.group(1))
        else:
            out.append("unparsed:" + " ".join(args.split()))
    return out


def violations(urls, allowed=None):
    ok = {norm(a) for a in (ALLOWED_URLS if allowed is None else allowed)}
    return [u for u in urls if norm(u) not in ok]


def main():
    # --- the checkers themselves (planted violations)
    v3 = '{"pins":[{"identity":"sparkle","kind":"remoteSourceControl","location":"https://github.com/sparkle-project/Sparkle","state":{"revision":"a","version":"2.6.4"}}],"version":3}'
    v1 = '{"object":{"pins":[{"package":"X","repositoryURL":"https://example.com/x.git","state":{}}],"version":1},"version":1}'
    check("checker: v3 pins parsed", resolved_urls(v3) == ["https://github.com/sparkle-project/Sparkle"])
    check("checker: v1 pins parsed", resolved_urls(v1) == ["https://example.com/x.git"])
    check("checker: empty pins parsed", resolved_urls('{"pins":[],"version":3}') == [])
    for bad in ("", "[]", '{"version":3}', '{"pins":[{"location":5}],"version":3}'):
        try:
            resolved_urls(bad)
            ok = False
        except ValueError:
            ok = True   # json.JSONDecodeError is a ValueError
        check(f"checker: malformed Package.resolved {bad[:20]!r} rejected", ok)
    check("checker: empty allow-list flags a planted pin", violations(resolved_urls(v3), []) == resolved_urls(v3))
    check("checker: an allowed pin (case, .git and trailing slash insensitive) passes",
          violations(["https://GitHub.com/Foo/Bar.git/"], ["https://github.com/foo/bar"]) == [])
    mt = 'let p = Package(dependencies: [\n .package(url: "https://github.com/a/b.git", .upToNextMajor(from: "1.0.0")),\n' \
         ' .package(name: "n", url: "https://github.com/c/d", exact: "2.0.0"),\n .package(path: "../Other"),\n' \
         ' // .package(url: "https://commented.example/x", from: "1.0.0")\n])'
    check("checker: Package.swift url/name+url/path dependencies found, comments ignored",
          manifest_urls(mt) == ["https://github.com/a/b.git", "https://github.com/c/d", "path:../Other"], manifest_urls(mt))
    check("checker: planted path dependency is a violation under an empty allow-list", violations(["path:../Other"], []) == ["path:../Other"])

    # --- the real files
    check("mac/SentinelCore/Package.swift exists", os.path.isfile(MANIFEST), MANIFEST)
    check("mac/SentinelCore/Package.resolved exists (commit it; hand-write {\"pins\": [], \"version\": 3} while there are no dependencies)",
          os.path.isfile(RESOLVED), RESOLVED)
    if os.path.isfile(MANIFEST):
        mu = manifest_urls(open(MANIFEST).read())
        check("Package.swift names only allow-listed dependencies (none today)", violations(mu) == [], violations(mu))
    if os.path.isfile(RESOLVED):
        try:
            ru = resolved_urls(open(RESOLVED).read())
            check("Package.resolved is valid", True)
            check("Package.resolved pins only allow-listed URLs (none today)", violations(ru) == [], violations(ru))
            if os.path.isfile(MANIFEST):
                mset = {norm(u) for u in manifest_urls(open(MANIFEST).read())}
                check("every pin in Package.resolved is declared in Package.swift (no stale pins)",
                      all(norm(u) in mset for u in ru), [u for u in ru if norm(u) not in mset])
        except ValueError as e:
            check("Package.resolved is valid", False, repr(e))
    print(f"\n{sum(PASS)}/{len(PASS)} passed")
    sys.exit(0 if all(PASS) else 1)


if __name__ == "__main__":
    main()
