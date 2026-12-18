# Sentinel Eye for macOS: specification and acceptance criteria

Status: spec for phase 2, **revision 3 (2026-12-17: the user's checkpoint answers applied: D-05 (a), D-10 Sparkle, D-11 (a), NA list approved, AirPlay replaces a Mac TV mode, RA-05..RA-20 accepted, U-80..U-90 approved)**; revision 2 had applied reviewer findings R1-R16 and red-team findings RT1-RT19 (written against
`docs/mac/PARITY.md`, `DECISIONS.md`, `STATUS.md`, the four spikes and the code at the commit of this branch). The code wins over this file; where this file corrects an earlier mac doc the
correction is listed in section 0.3. Every behaviour below is either read from the web UI/backend (cited) or is a
**new requirement** (marked "new"). Nothing here was executed by the spec-writer (no shell); every command quoted is
a command the implementer must run and show output for.

How to read it: section 1 architecture, 2 backend hooks, 3 security requirements, 4 screens and states, 5 errors and
recovery, 6 acceptance criteria (AC-xxx), 7 coverage table (every PARITY row to its AC), 8 toolchain, 9 decided
decisions (D-05, D-10 updater, D-11 enhancer, D-19 AirPlay), 10 accepted answers to the open questions. Work breakdown is in `docs/mac/PLAN.md`.

## 0. Conventions

### 0.1 Verification tags

| Tag | Meaning |
|---|---|
| UT | Unit test: Python (`tools/test_*.py`, standalone `check(name, ok)` style) or Swift (Swift Testing, `swift test` on the `SentinelCore` package or `xcodebuild test`) |
| IT | Integration test against the real backend (`tools/test_rig.sh`-style rig or the real `playback_ws` handler with a faked `RtspClient`); never the real recorder |
| UI | XCUITest against the rig and the fake playback WebSocket fixture |
| SS | Screenshot set (synthetic footage only), compared by eye and stored under `docs/mac/screens/` |
| MR | Manual on the real recorder, listed in `docs/mac/MANUAL_TEST.md`; never automated |
| M100 (MUTATION-100) | Mutation target is **100 %** of the unit's logic (mutmut for Python, muter or hand-made mutants for Swift, D-16). Everything else defaults to 85 %. Used for auth and session handling, the app secret and the mutual-authentication handshake, go2rtc auth, recorder lockout, export signing and signing-key creation, timebase and master-clock frame choice |
| LO (LOCAL-ONLY) | Needs real Apple hardware (VideoToolbox encode or hardware decode, CPU envelopes, frame-timing thresholds, long soak, a clean second user or VM, two displays). GitHub-hosted macOS runners are virtual machines, so CI cannot give a meaningful answer. The AC states the **exact local command** and, where one exists, the **CI fallback** (software encoder writing to a scratch directory only, fake decoder, shorter run). An LO check is met only when the local output is shown in the claiming session |
| (verify:) | An experiment whose answer the spec-writer does not know. The AC or unit names a **fail-closed default** that applies until the experiment's output is shown |

### 0.2 AC format

`AC-nnn | parity IDs | observable criterion (inputs, expected outputs, errors, roles) | verification`. An AC is met
only when its verification passes in the session that claims it and the output is shown.

### 0.3 Conflicts between earlier mac docs and this task's brief (the brief wins; the orchestrator should know)

| # | Earlier text | This spec |
|---|---|---|
| 1 | D-13: the loopback app secret goes in the **Keychain** | The app secret is generated **per app launch, held in memory only**, passed to the guardian by environment, never persisted (SEC-a). Only the **session cookie** goes in the Keychain (L-016) |
| 2 | M-004/M-005/E-012: ports 8007, 1984, 8554, 8555 | The Mac app uses **its own ports** (section 1.5) so it can coexist with `run.sh`/Docker. `SENTINEL_PORT` is **not read by the backend** (E-012): it is the supervisor's own setting, passed to `serve.py` (D-18 rev 2), which binds it on the explicit socket list (never `0.0.0.0`) |
| 3 | D-15: "Xcode 27.3 with Swift 6.4" | The project must build on the hosted runner, which the **U-01 CI log shows is `macos-26` with Xcode 26.6 and Swift 6.3.3** (2026-12-17): Swift 6.3 and the macOS 26 SDK, no Xcode 27 SDK-only APIs (section 8). Rev 1's runner label and "27.2" were wrong and are withdrawn |
| 4 | E-018: set `PYTHONDONTWRITEBYTECODE`, `PYTHONHOME`, `PYTHONPATH` | Everything the app or guardian starts uses **one canonical form, `python3.14 -I -B Resources/launch.py <module\|script> ...`** (section 1.1): `-I` ignores every `PYTHON*` variable, so none is set (AC-101), and the `launch.py` bootstrap restores the flat imports that `-I` removes (AC-128). Rev 1's `-I -B hikrelay.py` / `-I -B auth.py` would fail on `import hwaccel` / `from settings import DATA` |
| 5 | M-009 "known window" is accepted because the directory is 0700 | Fixed at source **when `SENTINEL_APP_SECRET` is set** (AC-017: `os.open(..., 0o600)`), plus guardian `umask 077` (AC-018). The version that applies to everyone is a separate core unit (U-89, approved 2026-12-17) |
| 6 | PARITY F-022 and others describe the web wording "pair this device" | Unchanged; N/A list N-02 |
| 7 | Rev 1: "before the first request the app checks the listener's owner" (AC-020, PortOwnerCheck) | Replaced by a **mutual-authentication handshake on every connection** (SEC-a2, AC-020, AC-021, D-18). The owner check survives only for the go2rtc RTSP port, where no handshake is possible (AC-022) |
| 8 | Rev 1: server port 18007 fixed always | **Random loopback port while LAN is off, new on every backend spawn; 18007 only while LAN is on** (section 1.5, RT5) |
| 9 | Rev 1: "No new `/api/` route" (section 2, AC-904) | **One** route, `GET /api/app/hello`, exists **only when the secret is set** (AC-021, AC-904) |
| 10 | Rev 1: Digest preferred, Basic accepted by the RTSP client | **Digest only; never Basic** (SEC-b item 4, AC-022) |
| 11 | Rev 1: everyone-fixes H-4, H-5, H-9 applied to all users | **Secret-gated by default** (section 2); the everyone versions are separate core units (U-80..U-90, approved 2026-12-17) |
| 12 | Rev 2: "Check for Updates…" opens the releases page; no updater; no `Sparkle` import allowed (AC-114) | **Sparkle updater** (D-10, section 9.2, AC-920..AC-927); `SEReleasesURL` is removed; AC-114 allows exactly the appcast feed and the enhancer release host, each only after consent |
| 13 | Rev 2: a TV mode is N/A with nothing in its place; the credentials record must not be under `~/Desktop` | **AirPlay to a TV** replaces a Mac TV mode (M-043, M-044, AC-940..AC-947); the credentials record lives at exactly `~/Desktop/SentinelEye-release-credentials.md` (mode 0600, iCloud sync accepted by the user), but **key material never goes under Desktop or iCloud paths** (AC-905) |

### 0.4 Standalone statement (user requirement, 2026-12-17)

**The Mac app is a standalone app with no missing functionality.** It bundles its own backend, go2rtc and ffmpeg (section 1), needs no browser, Docker, Homebrew or system Python, and every user-visible capability of the web UI is either rebuilt natively (an F, R, W, S, P, K, L, M row with an AC) or is on the approved N/A list (section 7.1) with a stated reason. Where the web reaches a TV through TV mode, the Mac reaches it through **AirPlay** (M-043, M-044). Nothing on the N/A list removes a capability: each N/A row is a browser mechanism (PWA, service worker, MSE player), a web page the native UI replaces, or a feature whose native equivalent is named in its row.

---

## 1. Architecture

### 1.1 Process tree

```
SentinelEye.app (Swift, one process, the only thing the user launches; LSMultipleInstancesProhibited = YES)
 |  holds in memory: appSecret (32 random bytes), the session cookie (also in Keychain), ports
 |  stdin pipe (write end held ONLY by the app) ---------------------------+
 v                                                                         |
guardian.py   <- Contents/Resources/python/bin/python3.14 -I -B Resources/launch.py script guardian.py  (process-group leader, umask 077; the script target is relative to Resources/)
 |  kqueue: pipe EOF | app pid exit | TERM/INT/HUP | uvicorn exit  ->  killpg(TERM), 8 s, killpg(KILL)
 v
python3.14 -I -B Resources/launch.py script serve.py     (D-18 rev 2, E3/E4 measured: the uvicorn CLI cannot take two sockets, so the backend is **always started programmatically**; `serve.py` is a new bundle resource, PLAN U-98; it pre-binds the sockets and runs `uvicorn.Server(uvicorn.Config(app, proxy_headers=False)).serve(sockets=[...])`: one socket `127.0.0.1:<serverPort>` (LAN off), or two, `127.0.0.1:<serverPort>` and `<LAN interface address>:<serverPort>` (LAN on); never `0.0.0.0` (SEC-a2 "LAN bind"). Replaces the former `launch.py module uvicorn --app-dir Resources/app server:app --host ... --port ...` line; the app dir is put on `sys.path` by `serve.py`/`launch.py` as before)
 |  FastAPI: HTTP, /ws (proxy to go2rtc), /api/playback/ws, /api/app/hello (only with the secret); lifespan starts go2rtc and PlaybackService
 +--> bin/go2rtc -config <data>/go2rtc.yaml   (api, rtsp, webrtc listeners; Basic/Digest auth when appSecret is set)
 |      +--> <sys.executable> <RELAY> stream ...   (exec: source built by go2rtc.source_for, one per watched encrypted stream; NOT started by us, see below)
 |      |      +--> bin/ffmpeg                        (decrypt/transcode, VideoToolbox encode only)
 |      +--> bin/ffmpeg                               (the unencrypted `_main_h264` transcode, chained, see SEC-d)
 +--> bin/ffmpeg / bin/ffprobe                        (export, thumbnails, clock calibration; short-lived)
```

**Canonical launch form (rev 2, R2).** Every Python program that the **app or the guardian** starts (the guardian itself, `serve.py` (the backend; D-18 rev 2 replaces the uvicorn CLI),
the `auth.py` recovery CLI) is started as `python3.14 -I -B Resources/launch.py <module|script> <target> [args]`.
`-I` ignores `PYTHON*` and the user site and also **drops the script directory from `sys.path`**, so `from settings import DATA`
(`auth.py:15`) and `import hwaccel` (`hikrelay.py:18`) fail under a bare `-I -B <script>`. `launch.py` (about 15 lines, shipped in
`Resources/`, not in `app/`) inserts `Resources/app` at `sys.path[0]`, rewrites `sys.argv`, then runs the target with
`runpy.run_module(target, run_name="__main__")` (mode `module`, **kept for tools and tests only**, such as `uvicorn --version`; the backend no longer uses it) or `runpy.run_path(Resources/<target>,
run_name="__main__")` (mode `script`, used for `app/auth.py list-users`, `app/auth.py reset-password <user>`, `guardian.py` and **`serve.py`, the backend**). Both modes run in the **same process** (no child), so the pid the guardian spawned is the pid that listens (AC-028). **One
root rule:** a `script` target is a path **relative to `Resources/`** (`app/auth.py`, `guardian.py`); it is resolved with
`realpath`, and anything that resolves outside `Resources/` (an absolute path, `..`, a symlink out) is refused. The directory put on
`sys.path` is always `Resources/app`. `-m uvicorn --app-dir` also works under `-I` (it inserts the directory itself, SPIKE-3),
but the single form is used everywhere so the tests (AC-128) exercise what ships. **The relay is the exception and is documented as
such:** go2rtc starts `hikrelay.py` itself from `go2rtc.source_for` as `exec:<sys.executable> <RELAY> stream ...` with no flags; its flat
imports work only because the script's directory is on `sys.path`, and it relies on the **clean environment the guardian builds**
(section 1.6: no `PYTHON*`, no `SENTINEL_APP_SECRET`). The Mac app does not change that command line.

The app talks to the backend over loopback only. **Every connection starts with the D-18 handshake (SEC-a2); until a connection has
verified the backend, nothing secret is written to it.**

| Traffic | Path | Auth |
|---|---|---|
| Handshake | `GET http://127.0.0.1:<serverPort>/api/app/hello?n=<nonce>&p=<http\|ws>` first on **every new TCP connection** and immediately before **every** WebSocket upgrade; the proof is **bound to the connection's own endpoints** (D-18 rev 2, SEC-a2), so a relay between app and backend fails it | none sent: no cookie, no `X-Sentinel-App`, no body (SEC-a2) |
| REST | `http://127.0.0.1:<serverPort>/api/...` | after verification: `X-Sentinel-App: <secret>` on every request, plus the `se_session` cookie once accounts exist |
| Playback | `ws://127.0.0.1:<serverPort>/api/playback/ws?channel=<id>&start=<ISO>&speed=<n>` | same header (set on the upgrade) plus cookie, sent only after a hello on that same connection |
| Live video | `rtsp://127.0.0.1:<rtspPort>/<channelId>_sub` and `_main` (TCP interleaved) straight to go2rtc | RTSP **Digest only**, credentials derived from the secret (SEC-b), never in the URL; listener identity re-checked on every (re)connect (AC-022) |
| (not used by the app) | `ws://.../ws?src=` (W-005) | LAN phones and TVs only |

**`launch.py` module mode is allow-listed (U-19, done; red-team 2026-12-18).** `module` mode accepts only `uvicorn` and modules under `Resources/app`; any other module name is refused with one clear line and a non-zero exit (AC-128 (g)). `script` targets stay relative to `Resources/` (above).

**Containment contract (red-team U-19, 2026-12-18).** The guardian contains **its process group**: `killpg` reaches every descendant that stayed in the group. A descendant that deliberately leaves the group (`setsid`, `setpgid`) is **out of the guardian's reach**. Three layers cover what remains: (1) the U-24 supervisor watches the guardian's own exit (kqueue `NOTE_EXIT` or `waitpid`) and calls `killpg(guardian_pgid)` itself if the guardian dies without cleaning up (for example `SIGKILL`), AC-131; (2) the startup orphan sweep (PLAN U-25, M-017, by recorded pid **and** process start time, AC-106) kills what survived; (3) AC-907's "0 orphans" is counted **after** that sweep has run. The bundled backend and go2rtc never call `setsid`/`setpgid`; the soak asserts it by checking that every child of the rig shares the guardian's pgid. The environment handed to the guardian is built from scratch (section 1.6, AC-132); `DYLD_*` injection is blocked by signing the bundled python with the hardened runtime (PLAN U-72, AC-133).

The app never loads `web/` and never uses `WKWebView` (D-01, AC-909).

### 1.2 Swift module map

Project generated by **xcodegen** from `mac/project.yml` (new dependency, pre-approved and pinned, D-17; PLAN U-01, U-21). Pure logic lives in a
local SwiftPM package so it is testable with `swift test` without a UI host.

```
mac/
  project.yml                      xcodegen: one app target, one unit-test target, one UI-test target, deployment target 26.0, arm64
  SentinelCore/                    SwiftPM package (tools 6.0, Swift 6 mode), no AppKit/SwiftUI
    Package.swift
    Sources/SentinelCore/
      MasterClock/                 MasterClock, FeedPlan, PaneStatus  (port of web/js/masterclock.js; 56 vectors)
      Playback/                    PlaybackFrameParser (W-004), PlaybackMessage (W-003), CloseCodePolicy (W-008), TimelineGeometry, EventSpans
      Live/                        RTSPSession (Digest only), RtspPortIdentity (AC-022), RTPDepacketizer (H.264/H.265), TileStatusMachine (F-164..F-166), ErrorBucket (F-165, non-admin redaction AC-323), LayoutMath (F-050), ZoomTransform
      API/                         Endpoint table (R-*), APIError, Models (Codable, S-*), RouteManifest (generated), ChannelMap (C-*),
                                   VerifiedConnection + LoopbackHTTP + LoopbackWebSocket (D-18 handshake on every connection)
      Validation/                  SettingsValidator (F-122), PasswordRules, TimeFormat (M-042)
      Security/                    AppSecret, Go2rtcCredentials (HMAC derivation, AC-012), HelloProof (nonce, expected proof, constant-time verify, AC-020)
    Tests/SentinelCoreTests/
  SentinelEye/                     the app target
    App/            SentinelEyeApp (App), AppDelegate (terminateLater, wake/sleep), Commands (menu bar), WindowScenes, Router (typed deep links)
    Backend/        Supervisor, GuardianLauncher, BackendEnvironment (clean env), PortPicker (random loopback port per spawn; 18007 only with LAN),
                    InstanceGuard (lock + periodic foreign-backend probe), DataDirectory, LanAccess, DataImport, BackupArchive, Diagnostics
    API/            APIClient (over VerifiedConnection, header injection), SessionStore (Keychain), WebSocketClient
    Live/           RTSPClient (Network.framework), VideoDecoder (VTDecompressionSession), TileView (AVSampleBufferDisplayLayer), LiveFilterPipeline (Core Image)
    Playback/       PlaybackSocket, PaneStore, PaneDecoder, DisplayLinkDriver, TimelineView, ExportTrimView
    Features/       Shell, SignIn, Account, Live, Playback, Events, ExportsTray, Bell, Settings/{Connection,Channels,Display,ChannelZero,Enhancement,Status,Security,ThisDevice}, Pairing, Onboarding, Enhancer, Help
    DesignSystem/   Tokens (colours, type, radii, spacing from docs/DESIGN.md), GlassSurface, Buttons, Pills, Accessibility (reduce transparency/motion, contrast)
    Persistence/    Preferences (UserDefaults keys, L-*), Keychain, SceneState
    Resources/      guardian.py, Info.plist (generated), SentinelEye.entitlements, Assets.xcassets, licences/
  SentinelEyeTests/  SentinelEyeUITests/
  build/             build-bundle.sh, build-ffmpeg.sh, pins.env, sign.sh, make-dmg.sh   (from the SPIKE-3 scripts)
```

### 1.3 Bundle layout (D-04; `settings.ROOT` is `app/..`, so `app/`, `web/` and `bin/` must be siblings)

```
SentinelEye.app/Contents/
  MacOS/SentinelEye
  Info.plist                 LSMinimumSystemVersion 26.0, LSMultipleInstancesProhibited, NSLocalNetworkUsageDescription, SUFeedURL, SUPublicEDKey (from a build variable), SUEnableSystemProfiling = NO (Sparkle, D-10, AC-920); NSBonjourServices is not needed for AirPlay unless U-94 records otherwise
  Resources/python/          CPython 3.14.11 (python-build-standalone) + site-packages from requirements.txt (hash-based .pyc)
  Resources/app/  Resources/web/            from `git ls-files app web` only
  Resources/bin/go2rtc  ffmpeg  ffprobe     go2rtc v1.9.14, LGPL ffmpeg 9.0.3 (no libx264, no git)
  Resources/guardian.py  Resources/launch.py
  Resources/licences/
```
No `.env`, no `data/`, no `.git`, no `git` binary in the bundle (AC-122).

### 1.4 Data directory

`~/Library/Application Support/SentinelEye` (note the space in `Application Support`, AC-004), mode **0700**, passed as
**`SENTINEL_DATA`** (the backend reads `SENTINEL_DATA`; `SENTINEL_DATA_DIR` is a Docker-only variable and is never set,
E-013). Contents as PARITY M-002. Additional files owned by the app (not the backend): `.app.lock` (flock, AC-107),
`supervisor.log` (0600). Logs: `sentinel.log`, `go2rtc.log` are written by the backend and rotated at 10 MB.

### 1.5 Ports

| Port | Purpose | Preferred | Rule |
|---|---|---|---|
| server | uvicorn HTTP/WS (started by `serve.py` on pre-bound loopback sockets; the port is a supervisor setting, not read by the backend) | **LAN off: a random free loopback port, picked again on every backend spawn (first start, crash restart, LAN toggle). LAN on: 18007** | a fixed port is a fixed squat target and is needed only because phones must be given a stable URL (RT5) |
| go2rtc API | `SENTINEL_API_PORT` | random free port per spawn | bound to 127.0.0.1 |
| go2rtc RTSP | `SENTINEL_RTSP_PORT` | random free port per spawn | bound to 127.0.0.1 |
| go2rtc WebRTC | `SENTINEL_WEBRTC_PORT` | 18555 when LAN is on, else random free | loopback unless LAN (H-6) |

None of 8007, 1984, 8554, 8555 (the `run.sh`/Docker defaults) and none of the test-rig ports (8081, 1990, 1994, 8654, 8656,
8664, 8665) may be used. Random ports are picked by binding port 0, closing and re-checking, retried up to 5 times; because that
leaves a window, **a bind failure of uvicorn or go2rtc is treated as "port taken": pick again and respawn** (up to 5 times, then
S1 error), and the D-18 handshake (not the pick) is what protects credentials. With LAN on and 18007 (or 18555) busy the app shows
AC-109 and does not pick another (the LAN URL must be stable); LAN off is unaffected by a busy 18007. **Port safety is re-evaluated on
every respawn (R14):** pick, pre-check that the port is not on the forbidden list, spawn, wait for health, then handshake (AC-020)
before any credentialed request; none of these results is cached across a spawn.

### 1.6 Environment given to the guardian (built from scratch, never inherited, AC-101)

```
SENTINEL_DATA            <dataDir>
SENTINEL_API_PORT  SENTINEL_RTSP_PORT  SENTINEL_WEBRTC_PORT
SENTINEL_WEBRTC_BIND     127.0.0.1 when LAN is off; absent when LAN is on
SENTINEL_FFMPEG  SENTINEL_FFPROBE  SENTINEL_GO2RTC     absolute bundle paths
SENTINEL_VERSION         CFBundleShortVersionString
SENTINEL_APP_SECRET      43 characters, base64url of 32 random bytes (the guardian builds the uvicorn environment as an explicit dict and then
                         removes the variable from its own os.environ; the backend pops it again at import, AC-007. It remains in the
                         initial environment that a same-uid `ps -E` can read: same-uid is out of scope, section 3)
PATH                     <bundle>/Contents/Resources/bin            (nothing else: /usr/bin/git stub unreachable, M-021)
SENTINEL_APP_MODE        1
HOME  TMPDIR  LANG=en_US.UTF-8
```
The U-24 supervisor builds this dictionary from scratch and never copies its own environment (AC-132); DYLD_* injection is additionally blocked by the hardened runtime on the bundled python (AC-133).
Never set: `SENTINEL_ADMIN_USER`, `SENTINEL_ADMIN_PASSWORD`, `SENTINEL_HWACCEL`, `SENTINEL_HWACCEL_RESOLVED`, `HIKRELAY_FFLOG`,
`SENTINEL_DATA_DIR`, `SENTINEL_MODE`, `SENTINEL_GPU`, `TZ`, any `PYTHON*`, any `DVR_*`.
`SENTINEL_PORT` and `SENTINEL_HOST` are not set either (the backend never reads them; the supervisor passes the bind list and port to `serve.py`).

---

## 2. Backend hooks and everyone-fixes

Rules for all of them: each is its **own unit, test first** (the failing test is committed and shown failing before the fix);
**every hook is opt-in, and every fix the Mac app needs is gated on `appsecret.enabled()`** (rev 2, R5): with `SENTINEL_APP_SECRET`
unset the behaviour is byte-for-byte what it is today under `run.sh` and Docker (acceptance for every unit:
`tools/test_auth_core.py`, `tools/test_auth_http.py`, `tools/test_ws_routes.py` and the suite for the module touched pass **unchanged**,
and `git diff` of every existing test file is **empty**: each unit adds its own new test file, PLAN rule 2). The secret is popped from
`os.environ` at import (SEC-a), so a gated hook asks `appsecret.enabled()`, never `os.environ`; `server.py` must import `appsecret`
**before** `FastAPI(...)` is built. Because no change reaches `run.sh`/Docker users, **the Mac units need no approval**; the same
fixes for everyone are separate optional units (PLAN U-87, U-88, U-89, U-90).
There is **no new WebSocket route** (`KNOWN_WS_ROUTES` unchanged) and exactly **one new `/api/` route**, `GET /api/app/hello` (H-11),
which exists only when the secret is set; it has a deliberate, conditional `PUBLIC` entry in `app/auth_api.py` (the pattern at
`auth_api.py:90` is a static regular expression: the alternative is appended only when `appsecret.enabled()`, otherwise the path
behaves exactly as any unknown `/api/` path does today, 401 fail-closed) and `tools/dump_routes.py` lists it as conditional (AC-904).
`README.md` and `docs/SPEC.md` get a short note in the same unit (every hook unit lists both files in scope, AC-911).

| Hook | Variable | Behaviour set | Behaviour unset | New tests | AC |
|---|---|---|---|---|---|
| H-1 binary paths | `SENTINEL_FFMPEG`, `SENTINEL_FFPROBE` | new `app/binpath.py` exposes `FFMPEG`, `FFPROBE`. Value must be an absolute path to an executable file, else the server exits at import with `SENTINEL_FFMPEG must be an absolute path to an executable` (the path itself is not echoed). Every `["ffmpeg", ...]` / `["ffprobe", ...]` in `hwaccel.py`, `hikrelay.py`, `thumbnails.py`, `timebase.py`, `export.py` uses it as argv[0]. `go2rtc.render_config` adds `ffmpeg:\n  bin: "<path>"` | `"ffmpeg"` / `"ffprobe"` exactly as today; config has no `ffmpeg:` block | `tools/test_binpath.py` (new file, PLAN U-04): scan of `app/` finds no remaining literal `"ffmpeg"`/`"ffprobe"` argv[0] except in `binpath.py`; fake-executable test per module that records argv[0]; golden config | AC-001 |
| H-2 go2rtc binary | `SENTINEL_GO2RTC` | `go2rtc.BIN = Path(env)` (same validation) | `ROOT/bin/go2rtc` | `tools/test_go2rtc_env.py` (new, U-05) | AC-002 |
| H-3 version | `SENTINEL_VERSION` | `export.app_version()` returns the value (`[A-Za-z0-9._+-]{1,64}`; any other value is ignored with a warning that does not print it). **`git` is not run when `ROOT/.git` does not exist** (a clean Mac's `/usr/bin/git` is the Command Line Tools installer stub). Only the *value* of the existing manifest field changes (Q-15) | unchanged: `git describe` in a checkout, `"unknown"` without git | `tools/test_export_version.py` (new, U-06; `tools/test_export.py` is not edited): with a scratch ROOT lacking `.git` and `PATH` containing a `git` that writes a marker file, the marker is never created; manifest verifies; field equals the variable | AC-003 |
| H-4 exec quoting (**secret-gated**; everyone variant optional U-87) | `SENTINEL_APP_SECRET` set | `go2rtc.source_for` wraps `sys.executable`, `RELAY` and `SETTINGS_FILE` in double quotes **only when the path contains whitespace**; a path containing `"` or a newline raises `ValueError` (the stream is omitted and logged without the path). Space-free paths give the identical string as today | unchanged for every path, including paths with spaces (today's unquoted string) | `tools/test_go2rtc_exec.py` (new, U-08): secret unset = byte-identical to `main`; secret set with `Application Support` paths the string is `exec:"/a b/python" "/a b/hikrelay.py" stream --settings "/a b/settings.json" --channel-id c1 --kind main --out {output}`; **IT** `tools/mac_it_go2rtc_exec_space.py`: the bundled go2rtc starts a fake script at a path with a space through this string with several quoted arguments | AC-004 |
| H-5 docs closed (**secret-gated**; everyone variant optional U-88; PARITY Q-16) | `SENTINEL_APP_SECRET` set | `FastAPI(..., docs_url=None, redoc_url=None, openapi_url=None)`; `/docs`, `/redoc`, `/openapi.json` answer **404 to every role**, including an admin and the no-accounts admin; anonymous callers get the usual redirect/401 from the gate, never 200. The app **verifies this at run time** before it lets LAN be enabled (SEC-f, AC-120) | unchanged: docs served as today | `tools/test_docs_closed.py` (new, U-10): viewer, operator, admin, no-accounts, anonymous, bypass principals for the three paths with the secret set (never 200, never a body containing `"paths"`) and the unset case equal to `main`; `tools/test_auth_http.py` is not edited | AC-005 |
| H-6 WebRTC bind | `SENTINEL_WEBRTC_BIND` | IPv4 literal (validated with `ipaddress`; anything else exits at import); `webrtc.listen` is `"<ip>:<port>"` | `":<port>"` byte-identical | `tools/test_go2rtc_env.py` (U-05): golden for unset, `127.0.0.1`, and invalid value; **IT/socket audit** `tools/mac_it_listeners.py` AC-110 | AC-006 |
| H-7 app secret | `SENTINEL_APP_SECRET` | section SEC-a | unchanged | `tools/test_app_secret.py` (U-11), `tools/test_app_gate_http.py` (U-12), `tools/test_app_gate_ws.py` (U-13) | AC-007..AC-011 |
| H-8 go2rtc credentials | derived when H-7 is set | section SEC-b | unchanged (no `username`/`password` keys in the config, no `Authorization` headers) | `tools/test_go2rtc_auth.py` (U-15), `tools/test_go2rtc_calls.py` (U-16) + rig IT | AC-012..AC-015 |
| H-9 permissions (**secret-gated**; everyone variant optional U-89) | `SENTINEL_APP_SECRET` set | `go2rtc.py` and `export.py` create `go2rtc.yaml` and `export_signing_key.pem` with `os.open(path, O_WRONLY|O_CREAT|O_TRUNC, 0o600)` (same pattern as `settings.py:215`) instead of `write_text` then `chmod`; the `chmod` stays as a repair for pre-existing files | unchanged: `write_text` then `chmod` | `tools/test_perms.py` (new, U-09) | AC-017 |
| H-10 argv (Mac opt-in) | gated by H-7 | section SEC-d: the `_main_h264` source becomes a chained go2rtc source | unchanged | `tools/test_go2rtc_chain.py` (U-17), `tools/mac_it_argv.py` | AC-016 |
| H-11 mutual-auth hello (D-18) | gated by H-7 | `GET /api/app/hello?n=<nonce>&p=<http\|ws>` returns the domain-separated, **connection-bound (v2, U-98)** proof of SEC-a2; also gates `proxy_headers=False` in the programmatic launch (`serve.py`); route and `PUBLIC` alternative exist only when the secret is set | the path does not exist (answers as any unknown `/api/` path) | `tools/test_app_hello.py` (new, U-91; reworked in U-98) | AC-021, AC-025 |
| H-12 signing-key atomic create (**everyone, optional U-90**; RT15) | none | `export._signing_key` creates the key with an `O_EXCL` temporary file in the data directory, a lock, then an atomic `rename`; a key file that exists but does not parse raises (today's behaviour: `ECC.import_key` raises) and is **never overwritten or regenerated**. This is a robustness fix for the check-then-create race at `export.py:104-115`; no format or fingerprint change; the Mac app is unaffected whether or not it lands | today's race | `tools/test_signing_key.py` (new, U-90) | AC-024 |

H-3 changes no manifest *format*. **Rev 2:** H-4, H-5 and H-9 are **no longer approval items for the Mac app**: they are secret-gated by default
(unset = today's behaviour exactly), so units U-08, U-09 and U-10 land without asking. The "applies to everyone" versions (H-4 U-87, H-5
U-88 = PARITY Q-16, H-9 U-89) and H-12 (U-90) are core units approved by the user on 2026-12-17 (still test-first and off the Mac critical path); had they been refused nothing in the Mac app
changes. Nothing falls back: the Mac app is always in the secret-set case. The Mac app cannot ship without H-4, because its data directory
contains a space and every encrypted stream would fail.

---

## 3. Security requirements

Threat model (stated honestly). The Mac app runs on a laptop that may have other macOS users, browsers and untrusted local
software. In scope: (1) **other macOS users** and **processes of other uids** reaching loopback ports; (2) **web pages in the
user's browser** sending requests to `127.0.0.1` (plain GET, DNS rebinding); (3) **LAN devices** when LAN is on; (4) leaving
the DVR password or camera streams readable by other users. Out of scope: **same-uid malware**. It can read the 0600 data
dir, the environment of the guardian (`ps -E`) and run as the user; no design here stops it, and the spec does not claim to.

### SEC-a. Loopback app secret (E-P1, Q-3, M-011). All units tagged **MUTATION-100** (M100)

| Item | Spec |
|---|---|
| Name and shape | env `SENTINEL_APP_SECRET`, 43 characters (base64url of 32 bytes from `SecRandomCopyBytes`); request header **`X-Sentinel-App`** |
| Lifetime | generated once per **app launch**, held in memory (`AppSecret` in `SentinelCore/Security`, `final class`, no `Codable`, no description), never written to disk, Keychain, UserDefaults, logs or crash reports. The backend restarts (crash, LAN toggle) reuse the same value; a new app launch makes a new one |
| Backend start-up | `app/appsecret.py` reads the variable **once**, immediately `os.environ.pop`s it so go2rtc, relays and ffmpeg never inherit it (AC-007), and keeps it as bytes. Shorter than 32 characters exits at import without printing the value (a weak secret is a config error, not a downgrade) |
| Comparison | `hmac.compare_digest` on bytes; a missing, empty, duplicated or non-ASCII header is a non-match |
| Where it is applied | **one choke point: `auth_api.principal_for(conn)`**. `gate` (HTTP) calls it, and so does `_ws_admit` (which both `/ws` and `/api/playback/ws` call before anything else), so HTTP and both WebSocket handlers are covered by the same line; tests nevertheless exercise **all three entry points separately** (AC-008, AC-009) |
| No accounts, secret set | the "admin for everyone" principal (`via="none"`) is returned **only** when the request carries a matching `X-Sentinel-App`. Otherwise the principal is anonymous: `/api/*` answers 401 `auth_required` (except the public routes), `GET /api/status` returns `{go2rtc}` only, `GET /api/auth/me` returns `{auth_enabled:false, via:"anon", role:null}`, non-API paths redirect to `/login`, WebSockets accept then close **4401** |
| Accounts exist | the secret **grants nothing**: the cookie/session logic is unchanged. The app signs in normally (`POST /api/auth/login`, `remember:true`, cookie in the Keychain, L-016/M-011) and still sends the header (harmless; it simplifies the client). *Alternative considered:* require the secret on every loopback request even with accounts; rejected because it adds no protection (a same-machine browser still needs a valid session) and breaks `http://127.0.0.1:<port>` for the user's own browser |
| Trusted networks | when the secret is set, `bypass_role` is **never** consulted for a loopback peer (`127.0.0.0/8`, `::1`), so a `bypass_cidrs` entry containing 127.0.0.1 (which `config_warnings` already flags) cannot reopen the hole. Non-loopback peers keep today's behaviour |
| Proxy headers | a request carrying any header in `auth.PROXY_HEADERS` never receives the no-accounts admin principal even with a correct secret (the app never sends them) |
| Browsers | the header is a custom header: a cross-origin page cannot send it without a CORS preflight, and the backend sends no CORS headers. `same_origin` and the `/ws` Origin check are unchanged |
| First admin | `POST /api/auth/admin/users` with the secret creates the first admin and signs the caller in with `remember=True` (`auth_api.py:463-473`); the app stores that cookie. From then on the no-accounts path is dead for this data dir |
| Failure signal | the app treats `{auth_enabled:false, via:"anon"}` from `me` as "this backend is not mine / rejected my secret" and shows the error state of AC-202, never a role. This is a **second** line: the first is the handshake below, which has already refused a backend that is not ours |
| Port squatting | **Mutual-authentication handshake on every connection (SEC-a2, D-18, AC-020/AC-021).** Rev 1's "owner check before the first request" is withdrawn (racy, and not repeated per respawn) |
| Logging | the value never appears in `supervisor.log`, `sentinel.log`, `go2rtc.log`, diagnostics (AC-115), crash logs, `/api/*` bodies or audit rows; tests grep the scratch data dir and captured output for it, **and for the rig's DVR password and both derived go2rtc passwords** (AC-007) |
| Residual risk | same-uid processes can read the guardian's environment (`ps -E`). Hardening option (not required): pass it on an inherited file descriptor (`SENTINEL_APP_SECRET_FD`) instead; listed in section 10 as RA-18 |

### SEC-a2. Mutual authentication on every connection (D-18; red-team RT1, RT2). All units **MUTATION-100**

The threat: the backend is restarted (crash, LAN toggle, wake) and for a moment nothing listens; another process (another macOS
user's, or any process that wins a random port) binds the port. If the app then sends `X-Sentinel-App` and the session cookie it
hands them over, and a spoofed `GET /api/auth/me` of `{auth_enabled:false, via:"none", role:"admin"}` would make it show an admin
UI for a fake backend. Same-uid malware stays out of scope (section 3).

**Rev 2 threat (red-team U-91, 2026-12-18): the relay.** A process that can sit between the app and the real backend (it listens where the app connects and forwards every byte) passes rev 1's handshake: it forwards the app's hello to the real backend, returns the valid proof, and then receives `X-Sentinel-App` (the raw secret) and the session cookie in the next request on the same connection. Realistic openings: **LAN mode**, where the backend binds `0.0.0.0:P` and another process binds the more specific `127.0.0.1:P` (**measured, E1:** uvicorn binds with `SO_REUSEADDR` only; with the backend on `0.0.0.0:P`, a same-uid process with `SO_REUSEADDR` **can** bind `127.0.0.1:P` and **receives the loopback connects** (the more specific bind wins), so the hijack is real); and **any reconnect to a stale port** after the backend died. Rev 2 closes this by binding the proof to the connection's endpoints (a relay changes them), by making the credentials travel only on the verified connection, by never binding `0.0.0.0`, and by checking who owns the listening socket. A relay can still refuse service (accepted residual, below).

| Item | Spec |
|---|---|
| Endpoint | `GET /api/app/hello?n=<nonce>&p=<purpose>`. **Exists only when `SENTINEL_APP_SECRET` is set** (route registered and `PUBLIC` alternative appended only if `appsecret.enabled()`; unset: the path answers as any unknown `/api/` path does today). Deliberate `PUBLIC` entry in `app/auth_api.py` because it must answer before any credential exists. `GET`, no body, no cookie needed |
| Request | `n` = base64url (no padding) of **exactly 32 random bytes** from `SecRandomCopyBytes`, fresh per connection; `p` is `http` or `ws`. Any other `n` length or alphabet, or any other `p`, answers **400 with no proof** |
| Response | `200 {"proof": "<43 chars>", "purpose": "<p>"}` with `Cache-Control: no-store`. **Rev 2 (2026-12-18, D-18 rev 2): `proof = base64url(HMAC-SHA256(key = secretBytes, msg = "sentinel-eye/app-hello/v2" ‖ 0x00 ‖ nonceBytes ‖ 0x00 ‖ purposeASCII ‖ 0x00 ‖ serverHostASCII ‖ 0x00 ‖ serverPortASCII ‖ 0x00 ‖ clientHostASCII ‖ 0x00 ‖ clientPortASCII))[0:43]`** (channel binding, next table). The v1 label is withdrawn (nothing shipped). The secret never appears in any response |
| Domain separation (oracle) | The go2rtc passwords are `HMAC(secretBytes, "sentinel-eye/go2rtc-api/v1")` and `.../go2rtc-rtsp/v1` (SEC-b). The hello message always starts with the different, longer label `sentinel-eye/app-hello/v2\0` and contains a 32-byte nonce, so no accepted request can make the endpoint compute either go2rtc password: **tested** by fuzzing nonces and purposes, including the go2rtc labels and the derived passwords themselves as nonces, and asserting no accepted response equals either password (AC-021) |
| Client rule | The app (class `VerifiedConnection`) opens every TCP connection to the server port with this sequence **on that connection**: (1) send the hello `GET` with a fresh nonce and **no** `Cookie`, no `X-Sentinel-App`, no `Authorization`, no body; (2) read the answer with a 1 s timeout; (3) compare `proof` with the expected value in **constant time**; (4) only on a match write the first credentialed request on the **same** connection. A connection that closes is never silently reopened and reused without a new hello. Keep-alive reuse of an already verified connection is allowed |
| WebSockets | A hello (`p=ws`) is sent on the connection **immediately before each upgrade** (HTTP/1.1 sequential requests on one connection), never once per launch. Each seek that opens a new Playback socket does so. **Measured (E2):** uvicorn 0.53.0 (h11 and httptools) accepts an `Upgrade` as the second request on a keep-alive connection; **fail-closed guard (kept):** if a later uvicorn does not, no WebSocket is opened with credentials (Playback and Instant replay report "unavailable") and the unit stops and escalates (a one-time-ticket alternative, or the Unix-domain-socket fallback below); the pre-upgrade hello binds the same connection's endpoints (rev 2) |
| Failure | Any unverified outcome (timeout, non-200, 404, malformed JSON, wrong proof, a `me`-style answer to the hello, an HTTP redirect) is a **hard failure**: no credential is sent on that connection, the window shows "This isn't the Sentinel Eye video engine on port <p>. Quit it or try again." (AC-109 wording family), the connection is closed, and the supervisor re-evaluates the port (new random port, respawn) instead of retrying the same listener with credentials. There is no "continue anyway" |
| When | every new connection; every WebSocket upgrade; the first request after **every spawn or respawn** (crash, LAN toggle, wake, user Retry); never cached across them (AC-020 swap test) |
| Hygiene | the nonce, proof and secret are never logged; the hello carries no `User-Agent` or other identifying header beyond what the transport adds |
| **Channel binding (rev 2)** | The four endpoint fields are the connection's endpoints **as the backend sees them**: `serverHost`, `serverPort` = `scope["server"]`, `clientHost`, `clientPort` = `scope["client"]` (uvicorn: the local and peer socket addresses). The Swift client computes the **expected** proof from its own `NWConnection`: server = the connection's **remote** endpoint, client = its **local** endpoint (never from the URL it asked for). Any mismatch, including a relay (which changes the client endpoint and, if it listens elsewhere, the server endpoint), is a **hard failure** and no credential is ever written. **Normalisation (exact, both sides; shared vectors in `tools/vectors/hello.json`, AC-025):** hosts are IP literals only, lowercase, no brackets, **no zone id** (`%en0` is stripped); IPv4 is dotted decimal without leading zeros (`127.0.0.1`); IPv6 is the RFC 5952 compressed form (`::1`, `fe80::1`); an IPv4-mapped IPv6 address (`::ffff:a.b.c.d`) is first converted to its IPv4 form; ports are decimal ASCII without leading zeros or sign. Python: `ipaddress.ip_address(host.split("%")[0])`, unmapping `ipv4_mapped`, then `str()`. Swift: formatted from the raw address bytes of `IPv4Address`/`IPv6Address`, not from a description string that may add a zone. The backend answers **400 with no proof** if `scope["server"]` or `scope["client"]` is missing, is not an IP literal, or the request carries any proxy header (next row). **Measured (E2, uvicorn 0.53.0, `--http h11` and `httptools`, HTTP and WebSocket):** `scope["client"]` and `scope["server"]` equal the client's `getsockname()`/`getpeername()` exactly. **Still to be shown by the Swift tests (AC-025):** that `NWConnection`'s local and remote endpoints, through the normaliser, give the same strings for IPv4 loopback, the LAN interface address and a dual-stack IPv6 listener; **fail-closed default:** any disagreement found makes every hello fail rather than weakening the binding |
| **Same connection (rev 2)** | The hello and **every credentialed request and the WebSocket upgrade travel on the same TCP connection that was verified** (HTTP/1.1 keep-alive). A new TCP connection needs a new hello. The app never opens a second connection for a credentialed request on the strength of an earlier connection's proof. **Measured (E2):** uvicorn 0.53.0 with both `--http h11` and `--http httptools` accepts a WebSocket upgrade as the **second** request on a keep-alive connection after `GET /api/app/hello`, so the same-connection rule is feasible. Fail-closed rule kept as a regression guard: if a future uvicorn stops doing so, no credentialed request or WebSocket is sent (the unit stops and escalates), and "Considered, not adopted" (Unix-domain socket) becomes the fallback design |
| **Proxy headers (rev 2)** | **Measured (E3):** uvicorn's default `forwarded_allow_ips` trusts `X-Forwarded-For` from `127.0.0.1`, so a loopback relay that adds the header makes `scope["client"]` become `["10.9.9.9", 0]`; with `proxy_headers=False` the client is the real peer. **Therefore required, not optional:** the backend is started with `proxy_headers=False` (the programmatic equivalent of `--no-proxy-headers`, see LAN bind), so `scope["client"]` and `scope["server"]` are never rewritten from `X-Forwarded-*`; the hello endpoint additionally **refuses (400, no proof) any request carrying a proxy header** from the list U-12 refuses (AC-011, `auth_api.py`). A relay cannot make the backend report the client endpoint the app expects |
| **LAN bind (rev 2)** | The backend **never binds `0.0.0.0`** (nor `::`). LAN off: one socket, `127.0.0.1:P`. LAN on: **two sockets**, `127.0.0.1:P` and `<chosen LAN interface address>:P`, served by one programmatic uvicorn `Server` with `sockets=[...]`. **Measured (E4):** two explicit sockets work **only** through the programmatic API, `uvicorn.Server(uvicorn.Config(app, proxy_headers=False)).serve(sockets=[sock127, sockLAN])` with pre-bound sockets; the CLI `--fd` takes a single int (an AF_UNIX path) and cannot do it. So **the backend is always started programmatically** (new bundle resource `serve.py`, PLAN U-98; loopback-only socket list when LAN is off), and the guardian runs `launch.py script serve.py` instead of the uvicorn CLI. `lsof` confirmed both listeners; the **LAN data path** (a phone reaching `LAN-IP:P`) was not exercised in the sandbox: **MANUAL_TEST item (MR)**. This removes the "more specific bind wins" squat (the app's own traffic is always to `127.0.0.1:P`, and no wildcard socket exists for a squatter to shadow). The interface address is the one shown on the LAN card (SEC-f); when it changes the app restarts the backend on the new address. **Measured (E1, evidence `docs/mac/spikes/` log of the experiment):** uvicorn binds with `SO_REUSEADDR` only. With A on `0.0.0.0:P`, a same-uid B with `SO_REUSEADDR` can bind `127.0.0.1:P` and **receives the loopback connects** (more specific wins): the squat is real. With A on explicit `127.0.0.1:P` plus `LAN-IP:P`, B **cannot** bind `127.0.0.1:P` (refused in every option set); B can still bind `0.0.0.0:P` with `SO_REUSEADDR` but never receives traffic for A's addresses. **Not tested:** another uid (BSD semantics predict no sharing without `SO_REUSEPORT` on both; unconfirmed for Apple): **MANUAL_TEST item** for the clean-account run (MR) |
| **Listener ownership (rev 2)** | Before **every** connect and reconnect (including after sleep/wake and every respawn) the app lists, with libproc (`proc_listpidinfo` / `proc_pidfdinfo`, `lsof -nP -iTCP:<P> -sTCP:LISTEN -Fp` as a fallback), **every** listening TCP socket whose local port is `P`, on any address, and requires that each belongs to the backend pid the supervisor spawned (the guardian's child, identified by pid **and** process start time). Any listener of another pid, or none, is a refusal with the "This isn't the Sentinel Eye video engine on port <p>" error (AC-028). This is **best effort with same-uid visibility only**: an unreadable owner (`EPERM`) is "unknown owner" and refuses, never "no foreign listener"; the **hello is the sole defence against a cross-uid squatter**, and the listener's pid must equal the pid the supervisor recorded (AC-028). It **complements** the hello and never replaces it |
| **Transport (rev 2, red-team)** | Only `VerifiedConnection` may open sockets to the server port: `NWConnection`, plain TCP, proxies bypassed (`preferNoProxies`, no proxy configuration), the hello written only after `.ready`; no `URLSession`, `URLRequest` or `WKWebView` in app targets outside an allow-list (AC-030). The client refuses a v1 backend (AC-020), a nil or mismatched local endpoint is a hard failure (AC-025), and recovery by respawn is rate-limited to 3 per minute (AC-020) |
| **Client requirements (rev 2)** | A fresh 32-byte nonce from `SecRandomCopyBytes` **per connection and per upgrade**, canonical unpadded base64url (no `=`, `+`, `/`); the hello is sent with **no** `Cookie`, `X-Sentinel-App` or `Authorization`; the client requires **HTTP 200**, a `purpose` equal to the one sent, and a proof equal to the expected one by `ConstantTime.equal` (AC-020); **no redirects** are followed; any non-200 or timeout is a hard failure and the client **never retries with credentials on that listener** (it re-evaluates the port per Failure above); credentials are written only on the verified connection |
| **Residual (accepted, rev 2)** | A relay can **deny service** (drop or stall the hello, or refuse connections); the app then shows the AC-020 error and never sends a credential. A relay can also read and alter everything the app sends **before** verification completes, which by rule contains nothing secret. Denial of service by a local process is **accepted** (same-uid malware is out of scope, section 3; another uid can only deny service). Forged **video** on the go2rtc RTSP port remains the separate residual of SEC-b item 4 |
| **Considered, not adopted (rev 2): Unix-domain socket** | Serving the app's own traffic on a UDS in a `0700` directory and checking the peer with `getpeereid` removes port squatting for the app entirely (nothing to bind-race, kernel-checked peer uid, no proof needed). Cons: uvicorn would need a second, UDS listener next to TCP (LAN web UI still needs TCP, `sockets=[...]` again, which works only programmatically, E4), the Swift transport (`VerifiedConnection`, `LoopbackHTTP`, `LoopbackWebSocket`) must speak HTTP and WebSocket over `NWConnection` with a UDS endpoint, the same-uid peer is not distinguished (same-uid malware is out of scope anyway), and go2rtc's API and RTSP ports stay TCP regardless (SEC-b), so the squat problem is only half removed. **Kept as the fallback**, but E2 shows channel binding is workable (keep-alive and upgrade on one connection), so it is not needed now (D-18 rev 2) |

### SEC-b. go2rtc authentication (H-8; M-005, M-009)

Today go2rtc's API (`127.0.0.1:API`) and RTSP (`127.0.0.1:RTSP`) listeners accept any local connection, so **any process of
any user can read the live streams** (and use go2rtc's API). With the app secret set:

1. **Credentials, derived not stored.** `user = "sentinel"`; `apiPassword = base64url(HMAC-SHA256(key = secretBytes, msg = "sentinel-eye/go2rtc-api/v1"))[0:43]`; `rtspPassword` the same with `.../go2rtc-rtsp/v1`. Python (`app/appsecret.py`, used by `app/go2rtc.py`) and Swift (`Go2rtcCredentials`) implement the same function and **share one test vector** (AC-012). No new variable, no new route, nothing extra to store; they change whenever the app secret does, which is every launch.
2. **go2rtc config** (`render_config`): `api:` gets `username`, `password`; `rtsp:` gets `username`, `password`. **All of the following are unverified.** A search of `tools/NOTES.md`, `docs/*.md`, `run.sh`, `README.md`, `compose.yaml`, `SECURITY.md` and the Dockerfile for `local_auth`, `username:` and `password:` found nothing, and the repo holds no go2rtc documentation or source, so nothing here is evidenced by the repo. To verify against the real v1.9.14 binary (PLAN U-14, written up in `docs/mac/spikes/SPIKE-5-go2rtc-auth.md`): (i) the exact key names for API and RTSP credentials; (ii) whether go2rtc enforces them for **loopback** clients, and if only an extra switch makes it do so, which key; (iii) whether go2rtc embeds credentials in the `{output}` URL it hands to `exec:` sources and in the URL its own `ffmpeg:` sources read; (iv) **(rev 2, R1/RT3)** whether the **derived api password, the derived rtsp password or the DVR password appears in the `argv` of any descendant** of the guardian (go2rtc, `hikrelay.py`, every ffmpeg, the chained ffmpeg), measured with `ps -ww -axo pid,ppid,args` and, from a second uid where feasible, `sudo -u _nobody ps -ww -axo args` (LO/MR: needs sudo; whether macOS shows other users' arguments at all is recorded as a finding). (v) **which `WWW-Authenticate` schemes** go2rtc v1.9.14's RTSP and API listeners offer (Digest, Basic or both) and which scheme its own clients use (the `{output}` publish of `exec:` sources, the chained `ffmpeg:` source); **fail-closed default: if the RTSP listener offers Basic only, the unit stops and escalates, and the app never falls back to Basic** (SEC-b item 4, AC-022). These five are the **first failing tests of the unit** (AC-015) and decide the design; do not code around them before they are answered. They are the main schedule risk of the Live group. **Fail-closed default for (iv):** if any of the three strings appears and go2rtc v1.9.14 offers no config, environment or file-descriptor mechanism to keep it out of argv, the unit **stops and escalates**; there is **no "accepted exposure"**. The credentials must move out of URLs (candidates, all unverified: separate publisher credentials in go2rtc's config, a loopback-only publish listener that is not the viewer listener, stdout-pipe sources instead of `{output}`, or the SEC-b item 6 fallbacks).
3. **Backend's own calls authenticate.** `go2rtc.Go2rtc._get` (used by `up()` and `status()`: if these fail, `/api/status` reports `go2rtc:false` and the supervisor restart-loops) adds `Authorization: Basic base64("sentinel:" + apiPassword)`; `server.ws_proxy` (`server.py:1075`) passes the same header to `websockets.connect(..., additional_headers=...)`. With the secret unset no header is added.
4. **Swift RTSP client (rev 2, RT4): Digest only, never Basic.** It answers a `401` carrying `WWW-Authenticate: Digest` (`qop=auth`) using `rtspPassword`; Digest never sends the password, only a response hash computed over the server's nonce. If the server offers **Basic only** (or Digest is absent) the client sends **no credentials**, closes the connection and reports "unsupported authentication" (AC-022). The password is never put in the URL, so it cannot appear in `argv` or logs. **Identity of the listener:** go2rtc cannot answer the D-18 hello, so on **every** (re)connect the app first checks (`RtspPortIdentity`, `proc_listpidinfo`, falling back to `lsof -nP -iTCP:<port> -sTCP:LISTEN -Fp`) that the process listening on the RTSP port belongs to the guardian's process tree, and refuses otherwise. **Residual risk, documented and unavoidable here:** between that check and the TCP connect another process could win the port, and a squatter that answers Digest-less RTSP could feed forged **video** to a tile; it learns no credential (Digest) and cannot touch the API.5. **Relay push.** Encrypted streams run `hikrelay.py ... --out {output}` and push into go2rtc's RTSP port. The IT in AC-015 must prove an `exec:` stand-in (ffmpeg `testsrc` encoded with `h264_videotoolbox`, `-f rtsp {output}`) still produces a playable stream **with auth on**. `h264_videotoolbox` is **LO**: locally `PY tools/mac_it_go2rtc_auth.py --encoder videotoolbox`; in CI (a VM) `--encoder libx264` from the `brew` ffmpeg, writing to a scratch directory only (never committed), exercises the same authentication path.
6. **If go2rtc cannot enforce auth on loopback** (answer to 2-ii is "no" and no switch exists): stop and report to the orchestrator. Fallbacks, in order: (a) put go2rtc's API/RTSP behind a loopback-only listener that requires a per-launch token in the URL path (not available in go2rtc; would need a proxy); (b) serve live video to the app through the existing authenticated `/ws?src=` MSE proxy (W-005) with a native fMP4 parser (DECISIONS D-02 keeps this as the fallback). Either changes the Live unit scope.
7. `run.sh`/Docker: unchanged (no keys, no headers). `tools/test_go2rtc_auth.py` asserts the golden config for the unset case.

### SEC-c. Port isolation and second-instance safety (M-004, M-025)

The danger: two backends against one recorder, each with its own `recorder_auth_failed.json`, retry a wrong password
independently and can lock the DVR account. Rules, **all evaluated before any process is spawned** (the backend's lifespan starts
`PlaybackService` and recorder polling immediately):

1. **Own ports** (section 1.5). Never 8007/1984/8554/8555.
2. **Data-dir lock.** `flock(LOCK_EX | LOCK_NB)` on `<data>/.app.lock` (0600, holds pid and server port). If held: the first instance is brought forward and the new one exits (M-025). The lock is held for the app's lifetime and released by the kernel on crash. **The orphan sweep (M-017) runs only after the lock is held** (a second instance must never kill the first instance's children) and identifies stale processes by the **pid and process start time recorded in `.app.lock`/`supervisor.log` by the previous run**, never by executable path (App Translocation and moving the app change the path, and another app's `python3.14` must never match); a pid whose start time differs (reuse) is left alone (AC-106).
3. **Foreign backend probe.** `GET http://127.0.0.1:<port>/api/status` for each port in the **configurable probe list** (default `8007`; preference `foreignProbePorts`, so a `run.sh --native` on `SENTINEL_PORT` or a second install can be added) and `GET http://127.0.0.1:1984/api/streams` (go2rtc; its API port is also configurable), timeout 1 s each; any JSON object with the key `go2rtc` counts. The probe sends **no** secret, cookie or body. If any answers, the app shows a blocking sheet "Another Sentinel Eye is already running (port 8007). Running two copies against one recorder can lock the recorder's account." with **Check again**, **Quit**, and **Start anyway**. **Nothing is spawned** until one of those. The probe re-runs on every launch and before every import (AC-116).
   - **"Start anyway" is disabled** (not just confirmed) while the foreign backend is detected **polling the same recorder host**: the app compares the recorder host in our own `settings.json` with the `recorder` host in the foreign `GET /api/status` **only if that answer carries one** (a no-accounts `run.sh` backend answers loopback as admin, so it usually does; an answer with accounts is `{go2rtc}` only and carries none). When the foreign host cannot be read, "Start anyway" is available only behind a **strong warning and a typed confirmation** (the user types `LOCK MY RECORDER`; recorded in `supervisor.log`). It is also disabled when `recorder_auth_failed.json` exists in our data directory or in a registered import source (a rejected password is already known: a second copy would retry it).
   - **Periodic re-probe (rev 2):** the probe also runs **every 30 s while the app runs** (virtual-clock testable). A foreign backend that appears **after** launch raises a non-blocking banner "Another Sentinel Eye started on port <p>. Two copies against one recorder can lock its account." with **Stop my video engine** (stops our backend, nothing else is touched) and **Dismiss**; the banner returns every 30 s until the condition is gone. Our own listeners (the server port, go2rtc's three ports) are excluded from the probe by port, never by "looks like ours" (AC-130).
4. **Import** of an existing `./data` (Q-11): copy, never move; requires rule 3's probe to be clean for the source install (8007 and its go2rtc API port from the source's `go2rtc.yaml`); never overwrites an existing `settings.json` without a typed confirmation; copies `recorder_auth_failed.json` too if present (a lockout must not be forgotten by a copy). Signing key import is an unchecked-by-default option that shows the fingerprint before and after (F-103). The import uses the same member allow-list and validation as Restore (rule 5); `bypass_cidrs` in an imported `settings.json`/`auth.db` configuration follows rule 5.
5. **Restore and import hardening (rev 2, RT9).** An archive (or source directory) is **untrusted input**. (a) Only these members are accepted: `settings.json`, `auth.db`, `avatars/*`, `playback.db`, `export_signing_key.pem`, plus the archive's own manifest; anything else (including `exports/`, `models/`, hidden files) is ignored and listed. (b) **Rejected, aborting the whole restore:** symbolic or hard links, absolute paths, any `..` component, names with control characters or NUL, duplicate names, more than 5 000 members, any member over 512 MiB or total over 2 GiB (caps are constants in one place). (c) `settings.json` must parse and validate through the same rules as `PUT /api/settings` (the pydantic schema fixture of AC-611) and `auth.db` must open with SQLite `PRAGMA integrity_check` = `ok` and contain the expected tables. (d) The stage is written into `<data>.restore-<random>` (0700), validated there, then the live directory is swapped **atomically** (`renamex_np`/`rename` of directories) with the old directory kept as `<data>.pre-restore` until the new backend reports healthy; any failure **rolls back** and leaves the old data untouched. (e) After a restore or import **LAN access is forced off** (`lanAccessEnabled=false`, backend restarted on loopback) and, if the restored configuration has a **non-empty `bypass_cidrs`**, the app shows the list and requires an explicit confirmation ("Devices in these networks open Sentinel Eye without signing in") before the backend starts; declining restores the pre-restore directory (AC-129).

### SEC-d. Recorder password in `argv` (M-009 risk, D-13)

Facts (code): with Stream Encryption off, `go2rtc.source_for` returns `ffmpeg:rtsp://<user>:<password>@host:port/path#video=h264...` for `_main_h264`
(`go2rtc.py:29-31`); go2rtc starts `ffmpeg` with that URL on its command line, so the password is in `argv`. With encryption on, the argv carries only
the settings *file path* (`go2rtc.py:25-26`). The plain `rtsp://user:pass@` sources are read in-process by go2rtc (no child). **To verify on the rig**
(never the real recorder): `ps -ww -axo pid,args` from the same user shows it; whether another user's unprivileged `ps` shows it is checked with
`sudo -u _nobody ps -ww -axo pid,args` (MR, needs sudo). **Severity:** same-uid processes can already read `settings.json`, so the exposure that matters is other users.

**Mitigation chosen (Mac opt-in, H-10):** go2rtc can read one stream from another by name. When H-7 is set, `source_for(..., transcode=True)` for an
unencrypted recorder returns `ffmpeg:<channelId>_main#video=h264<hardware>` (referring to the already-configured `<channelId>_main` source), so the DVR URL with
credentials exists only in go2rtc's in-process producer and the config file (0600). go2rtc's ffmpeg then reads `rtsp://127.0.0.1:<rtspPort>/<channelId>_main`;
with SEC-b that URL needs go2rtc's RTSP credentials. **Rev 2 (R1/RT3):** if go2rtc puts those credentials in the URL it hands to ffmpeg, the **derived rtsp
password lands in `argv`** instead of the DVR password. Derived passwords are worthless without the app secret but are still a credential for the live
streams of every other user on the machine, so they are treated exactly like the DVR password: **no accepted exposure** (SEC-b item 2 (iv), fail-closed
default: stop and escalate). Side effect to check: `_main` and `_main_h264` now share one recorder session. Unset: unchanged. **Acceptance** (AC-016): on the
rig with the recorder password set to the sentinel string `rigpass-7f3a`, while `_main_h264` is being watched, **none of three strings** (the DVR password,
the derived api password, the derived rtsp password) appears in `ps -ww -axo pid,ppid,args` of **any** descendant of the guardian; and a golden-config test shows
the chained source. An everyone-version (Docker too) is a core PLAN unit (U-85, approved 2026-12-17). Moving the password into the Keychain (Q-5) is not needed for this
and is deferred (RA-05).

### SEC-e. File permissions (M-009; H-9)

1. The app creates the data dir with mode `0700` **before** spawning (`mkdir` then `chmod`, then re-`stat`); if it exists with a wider mode and is owned by the user it is `chmod 700`; if it is a symlink, not owned by the user, or cannot be fixed, the app refuses to start the backend (AC-113).
2. The guardian runs `os.umask(0o077)` before `exec`, so **everything the backend creates** (`playback.db`, `exports/`, `thumbnails/`, `enhance/`, avatars, logs, `models/`) is owner-only without any `app/` change (AC-018).
3. H-9 (secret-gated; everyone variant optional) fixes the write-then-`chmod` window at source for the Mac app (AC-017).
4. The app's own files (`supervisor.log`, `.app.lock`, backup archives, diagnostics) are created with `open(..., 0o600)`.
5. Acceptance (AC-018): after first start, a connection save, an export, a thumbnail, an enhance job and a backup: every file under the data dir has mode `0600` (or `0400`), every directory `0700`; `go2rtc.yaml`, `settings.json`, `auth.db`, `export_signing_key.pem`, `recorder_auth_failed.json`, `recorder_login.lock` are `600` (`stat -f %Lp`).

### SEC-f. LAN opt-in (M-005, M-006, M-010, D-14)

1. Setting "Let phones and TVs on my network open Sentinel Eye" (`lanAccessEnabled`, default off). The switch is **disabled with the reason** "Create an admin account first" unless `GET /api/auth/me` shows `auth_enabled:true` and the signed-in user is an admin (a button "Create the first admin" runs the F-140 flow, R-054).
2. On: write the preference, restart the backend on port 18007 **bound to 127.0.0.1:18007 and the chosen LAN interface address:18007 explicitly, never `0.0.0.0`** (D-18 rev 2; the interface choice and its re-bind when the address changes follow SEC-a2 "LAN bind"), without `SENTINEL_WEBRTC_BIND`, show `http://<LAN IPv4>:18007/` (primary interface), the `<hostname>.local` form, and a native QR code (Core Image). No `bypass_cidrs` is added. A caution line states that **Playback does not work on plain-HTTP phones and TVs** (WebCodecs, F-087, RA-08).
3. Off: restart through `serve.py` with a **loopback-only socket list** (the single socket `127.0.0.1:<random port>`) and `SENTINEL_WEBRTC_BIND=127.0.0.1`; the LAN listeners are gone (AC-110).
4. At launch with the preference on, the app starts in LAN mode and then checks `me`; if accounts no longer exist (restore, erase) it turns the preference off and restarts on loopback with a notice. This is safe even during that window: with the secret set a LAN request can never be the no-accounts admin (SEC-a).
5. Preconditions that must be live before LAN is on: H-5 (docs closed) and SEC-a. **H-5 is verified at run time, not assumed (RT7):** before the switch can be turned on the app calls `GET /openapi.json`, `GET /docs` and `GET /redoc` through the verified connection (as the signed-in admin); anything other than **404** on any of them disables the switch with the reason "The video engine's documentation endpoint is open" and leaves LAN off; a failure of the probe itself also leaves it disabled (fail closed). The same probe re-runs at every launch with the preference on, and if it fails the backend is restarted on loopback with a notice (AC-120).
5b. LAN restarts use the fixed port 18007 (and 18555 for WebRTC); if either is busy the toggle stays off and AC-109 names the holder. Turning LAN off returns to a **new random loopback port** (section 1.5).
6. Trusted networks (F-145): when LAN is on and `bypass_cidrs` is non-empty the Security screen shows "Devices in these networks open Sentinel Eye without signing in" in the warning colour.

---

## 4. Screens and states

### 4.0 Cross-cutting rules

**State vocabulary (every screen that loads data uses the same six states).** `loading` (spinner or skeleton after 250 ms, never blank), `empty` (the PARITY copy), `error` (the server's `detail` or the fallback text from F-173, with Retry), `offline` (backend not healthy: window-level banner "Restarting video engine", content stays but is marked stale), `recorder-locked` (F-063 banner with the lockout wording; actions that need the recorder answer with `recorder_guard.MESSAGE`), `time-unknown` (HTTP 503 "The recorder's clock isn't known yet — try again shortly": Playback, Events CSV, export and thumbnails show a waiting state and retry every 5 s, M-023; the app never substitutes the Mac's time zone, M-042). A seventh, `role-locked`, applies to Playback and Events for viewers (shown, disabled, with the F-002 explanation, never hidden).

**Roles.** viewer < operator < admin, from `GET /api/auth/me` (`role`, `limited`, `user.kind`). The UI hides or disables what the role cannot use; the server still enforces everything. Failing closed: any error reading `me` shows F-008, never a role (B-002). No-accounts mode (via `none`, admin) shows the "Sign-in is off" account state (P-001).

**Design system.** Tokens from `docs/DESIGN.md` are the source: accent `#0074e8` (text `#2e97ff`), live red `#ff453a`, armed green `#30d158`, tamper purple `#bf5af2`, graphite `#09090b/#18181b/#222226`, video tile `#060608`, event colours `ev-motion #ff9f0a`, `ev-line #0a84ff`, `ev-videoloss #8e8e93`, `ev-bookmark #e5e5ea`, radii 6/10/16/22/30/pill, spacing 4/8/14/20/28, type 11/12/13/14/20 (system font, SF Pro; Inter is not bundled because the Mac has SF). Adaptation to Liquid Glass: `glassEffect` only on **floating chrome** (toolbar clusters, the Playback transport bar, popovers, the focus-view control strip); app background, cards, tables and **everything over or around video** are opaque; one accent colour for interactive elements (DESIGN.md rule); selection uses the neutral raised surface, not blue. Light and Dark follow the system unless the theme override (F-014) is set.

| Setting | Required behaviour (M-035) |
|---|---|
| Reduce Transparency | every glass surface becomes the opaque `graphite-panel` (dark) or system background (light); video chrome gets a 85 % opaque scrim |
| Increase Contrast | 1.5 pt borders at 3:1 against the surface, text at 7:1, status never conveyed by tint alone (icon or text accompanies every dot) |
| Reduce Motion | no slide, fade, zoom or page-turn; page auto-rotate and layout changes are cuts; control auto-hide uses a cut; progress spinners stay |
| VoiceOver (M-034) | label, role, value for every control; tile label "<camera name>, live / connecting / no signal"; timeline is an adjustable element whose value is the playhead's recorder time with zone; banners post `NSAccessibility.post(.announcementRequested)` |
| Keyboard | every action reachable by the keyboard and the menu bar; focus order follows visual order; full keyboard access honoured |

All three react to System Settings changes live (no relaunch): observe `accessibilityDisplayShouldReduceTransparency`, `...ReduceMotion`, `...IncreaseContrast` via `NSWorkspace` notifications.

### 4.1 Screen catalogue

| # | Screen (native) | Parity | Controls | States specific to it | Roles | Keys / menu |
|---|---|---|---|---|---|---|
| S1 | **Launch and backend status** (full-window card before the shell) | F-008, M-001, M-003, M-004, M-007, M-025 | Retry, Quit, Show log, Start anyway (second-backend), Open System Settings | "Starting the video engine…" (up to 60 s), "Another Sentinel Eye is already running" (SEC-c), "Port 18007 is in use by <process>" (AC-109, LAN on only), "This isn't the Sentinel Eye video engine" (handshake failed, SEC-a2), "Can't start the video engine" with last 20 non-secret log lines, "Local network access is off for Sentinel Eye" (M-007), "Restarting video engine" overlay | none (before sign-in) | Cmd-R retry |
| S2 | **Sign-in** | F-020, F-021, F-026, F-009, F-045 | Username, Password, "Keep me signed in" (checked, forced `remember:true`, so shown disabled-on with the note "Stays signed in on this Mac"), Sign in; 2FA step: 6-digit field, "Use a recovery code", Start over; "Forgot password? Reset sign-in…" (RA-09) | wrong credentials inline, 429 countdown with disabled button until `Retry-After` passes, expired challenge returns to step 1 with the message | public | Return submits, Esc none |
| S3 | **Forced two-factor setup** (modal, not dismissable) | F-010, P-008, B-013 | QR (Core Image), secret in groups of 4, 6-digit code, Turn on, Copy, Download codes (save panel), "I saved them", **Sign out** | enrol, recovery-codes (also not dismissable until "I saved them"), then `me` is re-fetched and the shell opens, no relaunch | limited admin | no Esc, no close box, sheet interactive-dismiss disabled |
| S4 | **Shell**: window toolbar with destinations Live, Playback, Events (segmented), layout picker, page controls, Overview toggle, Exports button, Bell, account menu; Settings opens its own window (Cmd-,) | F-001..F-007, F-069, F-006 | locked destinations disabled with tooltip and, on click, the F-002 toast; account menu variants F-007 | sign-in off / trusted-network / person / device variants; unsaved-settings confirm (F-005) | viewer sees Live (Playback, Events locked), no Exports, no Bell | Cmd-1/2/3 destinations (Go menu), Cmd-, Settings |
| S5 | **Live wall** | F-050..F-054, F-056, F-061, F-062, F-064, F-065, F-067, F-069, F-164..F-169, F-053 | grid of tiles with status dot, HD/SD badge, "Loading HD…", veil; layout picker (9), page prev/next with indicator, auto-rotate pause/resume, Arrange, Fit/Fill, Overview, Full screen | tile `live`/`wait`/`off` (F-164), veils (F-165), recorder notice (F-063), empty states (F-067) with "Add recorder" / "Open settings" / "Manage channels", Local Network denied | all roles; layout/order persistence operator+; viewers: layout and arrange are local-only (RA-10) | digits 1-9, Left/Right, E, F, Esc (K-001) |
| S6 | **Focus view** | F-055, F-056, F-057, F-058, F-059, F-060, K-002 | header: name, Back (Esc), previous/next camera, quality, fullscreen, Snapshot, Bookmark, Instant replay, "Open in Playback" (locked toast for viewers), Picture adjustments, More | zoom HUD and minimap, filter badge "Live filters active", auto-hiding strip (F-168) | bookmark and "Open in Playback" operator+; replay all roles within 120 s | +, -, 0, S, B, H, F, Left/Right, Esc |
| S7 | **Instant replay overlay** | F-059, K-003, W-001 | label "Instant replay", play/pause, start over, Back to live | connecting, queued, playing, error "Instant replay: <message>" / "Instant replay unavailable: <reason>" (overlay removed) | all roles (start within 120 s of now only) | Space, Home, Esc |
| S8 | **Playback** | F-070..F-079, F-083..F-086, F-088, F-170, K-004..K-006, K-014 | camera chips (max 4, `display.order`), day stepper, date/time picker with coverage dots, transport (play/pause, frame -/+, -10 s/+10 s, previous/next event, Jump to now), speed menu (0.125..16, greyed above budget), Skip empty, timeline (coverage + 5 event lanes, legend, zoom buttons), Bookmarks (L), Export, Enhance, Picture adjustments, per-pane Enlarge, Fit, Full screen | pane veils (Buffering, "No recording at this moment"), connecting, queued ("waiting for a recorder session"), error, pool pill, retention notice (F-085), recorder notice, time-unknown, "≈" approximate-time marker (F-083), "Can't review recordings" (4403) | operator+ (viewer: role-locked, instant replay only) | Space, `[` `]`, S, L, `,` `.`, B, F, Shift+digit row jumps (key codes), timeline arrows / PageUp / PageDown / + / - |
| S9 | **Export clip** (sheet over Playback) | F-080, F-081, B-015, K-007, K-015 | preview still, trim bar (drag handles, arrows 1 s, exact fields), package choice (Signed evidence / Plain MP4), estimate, "Add to clips", clip list with remove/Clear/Export all, Cancel, Export | >2 h disables Export with "Up to 2 hours per export"; overwrite warnings (F-085); the keyframe note **"The clip can begin up to about a minute before this time: recordings can only be cut at keyframes."** beside Start and in the result with the manifest's first-frame time; 422/429/503 messages | operator+ | arrows, Esc |
| S10 | **Events** | F-090..F-098, K-008 | sidebar filters (cameras, kinds as chips, range presets, From/To), search field, card/list toggle, "Show thumbnails", Export CSV, results with "Load more", row actions | `loading` ("Searching…"), `empty` (two copies, F-097), `error` ("Search failed" only when nothing cached), `time-unknown`, narrow window: filters in an inspector sheet with count badge | operator+ | `/` and Cmd-F focus search, Esc clears |
| S11 | **Event preview** (sheet) | F-095, Q-6 | player (clip padded 2 s / 4 s), Restart, "Download clip" (plain, labelled "Unsigned clip"), "Open in Playback" | Connecting…, Waiting for a recorder session…, Playing, Paused, End of clip, Error | operator+ | Space, Esc |
| S12 | **Bell** (popover) and **Exports tray** (popover) | F-110, F-111, F-100..F-102, M-040, M-041 | bell: 6 newest events (24 h), See all in Events; tray: jobs newest first, Download, Cancel, Show in Finder, drag-out | bell dot / Dock badge, empty copy, error text; tray hidden when the server knows no jobs, polling 2 s / 30 s | operator+ | - |
| S13 | **Settings window** (sidebar) | F-120..F-129, F-171, S-* | panes (admin): Recorder connection, Cameras & channels, Display & layout, Channel-zero overview, Enhancement, Status, Security & sign-in; plus Mac-only pane "This Mac" (display awake, notifications, Dock badge, launch at login, LAN, backup/restore, updates link) and Account; non-admin: This device + This Mac + Account | save bar (Save/Revert) with field errors; `has_password` placeholder "saved — type to replace"; Status polls `/api/status` every 3 s; models card "Couldn't check the models." | admin for 7 panes | Cmd-S saves the pane, Cmd-W closes (unsaved prompt) |
| S14 | **Security administration** (inside S13) | F-140..F-147, M-012..M-014, X-002 | Turn on sign-in; Accounts table; Paired devices + "Approve a pairing code"; Sessions (R-063, sign out one/all of a user, R-059); Sign-in rules; Network access; Activity log | last-admin protection (server's 409 text, controls pre-disabled), device/ session confirmations as the web | admin | - |
| S15 | **Account** | F-040..F-045, F-175..F-177 | profile + avatar editor (Initial / Designed / Photo with square crop to ~256 px JPEG ≤ 400 000 bytes), change password, two-factor manager, signed-in sessions, Sign out | the four variants of F-040 | person; device sees label only | - |
| S16 | **Enhancer popup** | F-082, F-150..F-152, K-011, K-016 | frame strip (1..11), before/after splitter, ROI box, mode, fidelity, upscaler/face/plate choices, Enhance, Read text (+ plate-only), Save result (`frame_ENHANCED_<job>.png`), Save the original frame | permanent **ENHANCED** banner on the result, "Not installed" and 503 degradation messages, "No decoded frame available to enhance yet." | operator+ | per K-011 |
| S17 | **First-run setup assistant** | F-068, B-014, Q-17 | Welcome, Connect (host, username `admin`, HTTP port 80, password), Testing, Done ("Found N channel(s)", first 3, "+N more"), Go to Live | "No channels responded — you can still continue and add them from Settings." (placeholders kept and flagged) | admin (no-accounts) | Esc closes unless testing |
| S18 | **Help, About, Licences** | F-011, B-003, M-015, M-016, D-10 | Keyboard Shortcuts window generated from the real binding table, Open Logs, Copy diagnostics, About (version, build, python/go2rtc/ffmpeg versions), Licences, **Check for Updates… (Sparkle, D-10, AC-921)** | - | all | Help menu, Cmd-? |
| S19 | **LAN access** (S13 "This Mac") | M-006, M-010, SEC-f | switch, URL, `.local` URL, QR, "Copy address" | disabled until an admin exists **and** the docs-closed probe passes (SEC-f 5); "Local network access is off" | admin | - |
| S20 | **Data**: Import, Back up, Restore, Erase (S13 "This Mac" and File menu) | M-002, M-038, M-039, Q-11, Q-14 | Import existing data…, Back Up Sentinel Eye Data…, Restore from Backup…, Erase all Sentinel Eye data… (typed `ERASE`) | confirmations as M-038 (replaces settings, accounts, keys; backend stopped during the swap), fingerprint before/after; hardened restore and import (SEC-c 5); backup passphrase **on by default** (AC-235) | admin | - |

### 4.2 Menu bar (K-019, K-020; key equivalents proposed, Q-10, RA-10)

| Menu | Items (key) |
|---|---|
| Sentinel Eye | About, Check for Updates… (Sparkle; AC-921), Settings… (Cmd-,), Hide/Quit (system, Cmd-Q stops the backend first) |
| File | New Window (Cmd-N), Save Snapshot (Cmd-S in Focus), Export Clip… (Cmd-E in Playback), Export Events as CSV…, Back Up… , Restore from Backup…, Import Existing Data…, Close (Cmd-W) |
| View | Layout > 1x1..2+8 (Cmd-Opt-1..9), Overview / All Cameras, Arrange Cameras (Cmd-Shift-E; plain `E`), Fit / Fill, Theme > Auto/Dark/Light, Zoom In (Cmd-+), Zoom Out (Cmd--), Actual Size (Cmd-0), Full Screen Ctrl-Cmd-F, Full Screen on > <display names>, **Send to TV (AirPlay)… (AC-940)**, Show Exports |
| Go | Live (Cmd-1), Playback (Cmd-2), Events (Cmd-3), Account (Cmd-4), Previous / Next Page (Cmd-[ / Cmd-]), Previous / Next Camera (Cmd-Left / Cmd-Right) |
| Camera | Bookmark Moment (Cmd-B; `B`), Switch HD/SD (Ctrl-Cmd-H; `H`), Instant Replay (Cmd-R), Picture Adjustments |
| Playback | Play/Pause (Space), Previous / Next Event (`[` `]`), Frame Back / Forward (`,` `.`), Back 5/10/30 s and Forward 5/10/30 s (Shift+Digit1..6 by **key code** 18,19,20,21,23,22), Skip Empty (`S`), Bookmarks (`L`), Jump to Now |
| Window | system, plus the open windows |
| Help | Keyboard Shortcuts (Cmd-?, also `?`), Open Logs, Copy Diagnostics, Licences, User Guide / Uninstall help |

Playback and Events items are disabled with a tooltip for viewers (K-020). Single-key bindings (`1`-`9`, `E`, `S`, `B`, `[` ...) are active only when no text field has focus, no sheet is open and no modifier is held, exactly as the web (`live.js:1181`); the menu equivalents work always.

---

## 5. Errors and recovery

| Event | Detection | App behaviour | Recovery | AC |
|---|---|---|---|---|
| Backend process crash (uvicorn exits) | guardian `backend-exit`, or 2 failed `/api/status` probes 1 s apart | window banner "Restarting video engine"; tiles go `wait`; sockets close and are re-opened by their owners | supervisor kills the group, restarts with back-off 1, 2, 4 … 30 s (reset after 30 s healthy); after 5 consecutive failed starts shows S1 "Can't start the video engine" | AC-104 |
| Guardian killed | `DispatchSourceProcess` on the guardian pid | the app `killpg(KILL)`s the old group, then restarts as above | same | AC-105 |
| Start never becomes healthy | no `go2rtc:true` within 60 s of spawn | kill the group, S1 error with log tail | Retry | AC-103 |
| go2rtc restarts (watchdog respawn, settings save) | RTSP socket closes; `/api/status` `go2rtc` flaps | tiles reconnect with back-off 0.25, 0.5, 1 s then every 2 s; the 2 s no-data watchdog covers a stalled stream; first tile back within 2 s, all 16 within 4 s on the rig | automatic | AC-304 |
| Recorder unreachable | `/api/status` `recorder.reachable:false` (non-admins see yes/no), tiles `off` | F-063 notice "Can't reach the recorder. Cameras and recordings come back on their own once it's reachable again." (admin: Status button) | automatic | AC-221 |
| Recorder lockout breaker tripped | `recorder_auth_failed:true` | F-063 notice; every recorder-needing action returns `recorder_guard.MESSAGE`; the app itself never logs in to the recorder | admin: Try again (R-005) or save a changed connection | AC-221, AC-610 |
| 503 until recorder time known | HTTP 503 with `TZ_UNKNOWN` text, or `GET /api/timeline/tz` `ready:false` | `time-unknown` state, retry every 5 s; no default zone | automatic | AC-232 |
| Local Network permission denied | connect to the recorder's private IP fails (`EHOSTUNREACH`/`NECP` policy) from the backend while the loopback path works; a one-shot `NWConnection` probe from the app to a private address reports `.waiting` with `policyDenied` | S1/banner "Local network access is off for Sentinel Eye" with the System Settings > Privacy & Security > Local Network button, distinct from "recorder unreachable" (exact errno is an MR item, D-08) | user enables it; the app re-probes on activation and on a 5 s timer, then restarts the backend sockets | AC-112 |
| Disk full | `statfs` of the data volume < 1 GiB at launch and every 60 s; backend errors `ENOSPC` in logs; export job `error` | warning banner "Low disk space: exports and logs may fail"; export errors shown verbatim; below 100 MB the app stops starting new exports and says why | user frees space; banner clears at 2 GiB | AC-126 |
| Sleep / wake | `NSWorkspace.willSleepNotification`, `didWakeNotification`, `screensDidWake`, session unlock | supervision pauses on sleep; on wake an immediate health check (restart path if dead), tiles and playback sockets reconnect, display-awake assertion re-evaluated | automatic; real sleep is MR | AC-111 |
| Display disconnected | `NSApplication.didChangeScreenParametersNotification` | a window on the removed display moves onto the main display and is clamped (M-032); a full-screen window leaves full screen onto the main display; the stored per-window display falls back to main | automatic | AC-127 |
| Another backend/second instance | SEC-c | S1 sheet, nothing spawned | Check again / Quit / Start anyway | AC-107, AC-108 |
| Port in use | LAN off: uvicorn or go2rtc exits at bind -> pick a new random port and respawn (up to 5). LAN on: pre-flight bind of 18007/18555 fails | LAN off: nothing shown unless 5 tries fail. LAN on: S1 "Port 18007 is in use by <process (pid)>" via `lsof -nP -iTCP:<port> -sTCP:LISTEN` | Retry / Quit | AC-109 |
| Backend fails the handshake | hello timeout, non-200, wrong proof, or a spoofed `me` (SEC-a2) | S1 "This isn't the Sentinel Eye video engine on port <p>"; no credential was sent; the port is abandoned | supervisor picks a new random port and respawns; Quit | AC-020 |
| Sign-in revoked elsewhere | HTTP 401 `auth_required` or WebSocket close 4401 | live sockets close, S2 shown, Keychain item deleted | sign in | AC-217 |
| Limited session | 403 `2fa_required` | S3 | enrol | AC-206 |
| Network change (Wi-Fi switch) | `NWPathMonitor` | tiles/sockets reconnect; LAN URL is recomputed | automatic | AC-121 |
| VideoToolbox encode self-test fails (some VMs) | `/api/status` `hwaccel` is not `videotoolbox` or relay errors | clear error "This Mac can't encode video with VideoToolbox, so converted HD streams are unavailable"; no software fallback (D-06) | none; SD/passthrough remain | AC-124 |
| Decode stall (H.265 hardware) | no output frame for 2 s while input flows, or error count over threshold | recreate the session in software; tile shows `wait` meanwhile | automatic | AC-303 |

---

## 6. Acceptance criteria

Test file names below are the intended locations; PLAN.md assigns them to units. "Rig" is the fake camera rig (`tools/test_rig.sh`, made
parametric by PLAN U-02). **No AC may be satisfied with the real recorder except those tagged MR.**

### 6.1 Backend hooks and security (units are test-first; `app/` is touched only here)

| AC | Parity | Criterion | Verify |
|---|---|---|---|
| AC-001 | E-011, M-021, E-009 | **H-1.** With `SENTINEL_FFMPEG=/x/ffmpeg` and `SENTINEL_FFPROBE=/x/ffprobe` (fake executables that append their argv to a file) every call site in `hwaccel`, `hikrelay` (3), `thumbnails`, `timebase`, `export` (probe) executes that path as argv[0]; unset, argv[0] is exactly `ffmpeg`/`ffprobe`. A relative, missing or non-executable value makes `import binpath` exit with `SENTINEL_FFMPEG must be an absolute path to an executable` and the output does not contain the supplied path. `render_config` contains `ffmpeg:` / `bin:` only when set. A grep test fails if a new literal `"ffmpeg"` argv[0] appears outside `binpath.py` | UT `tools/test_binpath.py` |
| AC-002 | M-021, M-001 | **H-2.** `SENTINEL_GO2RTC` set to a fake executable: `go2rtc.BIN` equals it and `Go2rtc._spawn` runs it with `-config <data>/go2rtc.yaml`; unset: `ROOT/bin/go2rtc`; invalid: exit as AC-001 | UT |
| AC-003 | E-P3, Q-15, M-021, F-104 | **H-3.** `SENTINEL_VERSION=1.2.3`: manifest `app_version` is `1.2.3`; unset in a repo checkout: the `git describe` value; unset with no `ROOT/.git`: `"unknown"`, and a `git` placed first on `PATH` that creates a marker file is **never executed** (marker absent). Value `x y` or 65 characters is ignored with a warning that does not print it. `tools/test_export.py` passes unchanged (the file is not edited) and a produced package still verifies (signature over the same manifest structure) | UT (`tools/test_export_version.py`, new) |
| AC-004 | M-002, E-001 | **H-4 (secret-gated).** Secret **unset**: `source_for` is byte-identical to `main` for every input, including paths with spaces (no quoting). Secret **set**: for space-free paths the string is byte-identical to today's; for `sys.executable=/a b/python`, `RELAY=/a b/hikrelay.py`, `SETTINGS_FILE=/a b/settings.json` it is `exec:"/a b/python" "/a b/hikrelay.py" stream --settings "/a b/settings.json" --channel-id c1 --kind main --out {output}` (transcode appends ` --transcode`). A path containing `"` or a newline raises `ValueError` and `desired_streams` omits that stream and logs without the path. **IT:** the bundled `go2rtc` v1.9.14 runs a script located under a directory named `sp ace` via that exact string (several quoted arguments) and the stream produces data | UT (`tools/test_go2rtc_exec.py`) + IT (`tools/mac_it_go2rtc_exec_space.py`) |
| AC-005 | B-016, Q-16, M-006 | **H-5 (secret-gated).** Secret **set**: for each of `/docs`, `/redoc`, `/openapi.json` and for each of: viewer, operator, admin, no-accounts (via `none` with the matching header), trusted-network bypass, anonymous: the response is never 200 and never contains `"paths"` or `"openapi"`; admin and no-accounts get 404; anonymous gets the gate's 302/401. Secret **unset**: the three paths answer exactly as on `main` (served). `tools/test_auth_http.py` and `tools/test_security_headers.py` pass unchanged. The app's own run-time probe of the same three paths is AC-120 | UT (`tools/test_docs_closed.py`) |
| AC-006 | E-P2, E-004, M-005, Q-4 | **H-6.** `render_config` golden: unset gives `webrtc:\n  listen: ":8555"` exactly as before; `SENTINEL_WEBRTC_BIND=127.0.0.1` gives `listen: "127.0.0.1:<port>"`; `0.0.0.0` is accepted; the empty string means unset; every other value that is not an IPv4 literal (`localhost`, `::1`, `1.2.3.4.5`, `a b`) exits at import | UT |
| AC-007 | E-P1, M-011, Q-3 | **SEC-a hygiene (M100).** After `import appsecret` with a 43-character secret: `os.environ` has no `SENTINEL_APP_SECRET`; a child started by `subprocess.run(["env"])` does not list it; a secret of 31 characters exits at import with a message that does not contain it; the full stdout/stderr of the server, `sentinel.log`, `go2rtc.log` and every file under the scratch data dir (grep -r) never contain the secret, **the rig's DVR password (sentinel string `rigpass-7f3a`) outside `settings.json`/`go2rtc.yaml`, nor either derived go2rtc password**, after a session that exercised login, export, a failed auth and a rejected recorder login. The guardian (AC-018 unit) additionally pops the secret from its own `os.environ` once the uvicorn environment dict is built; the test shows `os.environ` of the guardian lacks it while the uvicorn child has it (what a same-uid `ps -E` sees is out of scope and not claimed) | UT `tools/test_app_secret.py` (backend); `tools/mac_it_guardian.py` (guardian) |
| AC-008 | P-001, P-002, M-011 | **HTTP gate (M100).** Secret set, no accounts. Matrix over `{matching header, wrong header, empty header, header with trailing space, no header, header twice}` x `{GET /api/settings, PUT /api/settings (valid body, same-origin), GET /api/timeline/events, POST /api/auth/admin/users, GET /api/status, GET /api/auth/me, GET /, GET /docs}`: only the matching single header yields the admin principal (200/normal answers); all others: `/api/*` 401 `auth_required` except `GET /api/status` (`{"go2rtc":...}` only) and `/api/auth/me` (`{"auth_enabled":false,"via":"anon","role":null,...}`); `GET /` 302 to `/login?next=%2F`. A request with matching header **and** any header from `auth.PROXY_HEADERS` is anonymous. Each row is a separate `check()` so a mutant that flips any one comparison, branch or default fails. `GET /api/app/hello` is excluded from this matrix (AC-021) | UT (`tools/test_app_gate_http.py`) |
| AC-009 | W-001, W-005, M-011, P-002 | **WebSocket gate (M100).** Secret set, no accounts: `/ws?src=<valid>` and `/api/playback/ws?channel=<id>&start=<now>&speed=1` with a matching header on the upgrade are admitted (the handler proceeds to its normal checks); with no or wrong header the socket is accepted and closed with **4401** (never reaching `desired_streams` or the recorder). Verified with the Starlette test client against the real `_ws_admit`. `tools/test_ws_routes.py` passes with `KNOWN_WS_ROUTES` unchanged | UT (`tools/test_app_gate_ws.py`) |
| AC-010 | P-007, F-145, S-038, M-006, M-011 | **With accounts (M100).** Secret set, accounts exist: (a) a matching header with no cookie is anonymous (401 on `/api/*`, 4401 on sockets); (b) a valid session cookie works with or without the header; (c) `bypass_cidrs=["127.0.0.0/8"]` with `bypass_role=viewer`: a loopback request without a session is **anonymous** (bypass ignored for loopback peers), while a non-loopback peer in a listed CIDR keeps the bypass role; (d) a limited session still gets 403 `2fa_required`; (e) the header never changes the role of a session principal | UT |
| AC-011 | E-P1, P-001, P-007, X-009 | **Unset is unchanged (M100).** With the variable absent, `principal_for` returns for every cell of the matrix `{accounts on/off} x {cookie valid/invalid/none} x {peer loopback/LAN/in-bypass-CIDR} x {proxy header yes/no}` the same `(via, role)` as the unmodified function (the old implementation is kept as a reference inside the test); `tools/test_auth_core.py`, `tools/test_auth_http.py`, `tools/test_ws_routes.py` pass with no edits | UT |
| AC-012 | M-009, M-005, E-P1 | **go2rtc credential derivation (M100).** `HMAC-SHA256(key=secretBytes, msg="sentinel-eye/go2rtc-api/v1")`, base64url, first 43 characters, equals the committed vector in `tools/vectors/go2rtc_creds.json` in Python **and** in a Swift Testing test reading the same file; the rtsp label gives a different value; changing one byte of the secret changes both; the user name is `sentinel` | UT (Python) + UT (Swift) |
| AC-013 | M-009, M-005 | **Config rendering.** Secret unset: `render_config` output is byte-identical to the golden file captured from `main`. Secret set: `api:` and `rtsp:` blocks contain `username: "sentinel"` and the derived `password` (JSON-quoted) and, if the answer to SEC-b 2-ii requires it, the loopback-auth switch; the file mode is 0600 from creation (AC-017) | UT `tools/test_go2rtc_auth.py` |
| AC-014 | W-005, X-010, M-003 | **Backend's own go2rtc calls (M100).** With the secret set and a recording fake go2rtc HTTP/WS server that rejects requests lacking the right `Authorization: Basic`: `Go2rtc.up()` and `status()` succeed (and return the stream counts), `/api/status` reports `go2rtc:true`, and `ws_proxy` forwards an MSE session (`/ws?src=<valid>`) with the header attached; with a wrong password `up()` is false. Unset: no `Authorization` header is sent anywhere | UT |
| AC-015 | M-009, M-005, W-006 | **Rig probe (first failing test of the go2rtc-auth unit, M100).** Against the real bundled go2rtc v1.9.14 on the rig with the secret set: (a) `GET /api/streams` on the API port with no credentials from loopback is `401`; with the derived Basic credentials `200`; (b) RTSP `DESCRIBE rtsp://127.0.0.1:<rtsp>/t1_sub` without credentials is `401` and with them `200` and 5 s of RTP arrive; (c) an `exec:` stand-in source (ffmpeg `testsrc` -> `h264_videotoolbox` -> `-f rtsp {output}`) delivers a playable stream to an authenticated client; (d) the chained `ffmpeg:<id>_main#video=h264` source (AC-016) delivers video; **(e) (rev 2) argv scan:** with auth on, while (b), (c) and (d) run, `ps -ww -axo pid,ppid,args` of go2rtc and **every descendant** contains none of: the derived api password, the derived rtsp password, the rig recorder password `rigpass-7f3a`; from a second uid the same scan (`sudo -u _nobody ps -ww -axo args`, MR) is shown and the finding "does macOS show other users' arguments" is recorded. **(f)** the `WWW-Authenticate` schemes offered on the RTSP and API listeners are recorded (the Digest-only client of AC-022 needs Digest on RTSP; Basic-only stops the unit). If (a) or (b) cannot be made to fail unauthenticated, **or (e) finds any of the three strings with no config/env/fd alternative**, the unit stops and reports (SEC-b item 6; no accepted exposure) | IT (rig) + MR (second uid). (c) is **LO** with `h264_videotoolbox` (`PY tools/mac_it_go2rtc_auth.py --encoder videotoolbox`); CI fallback `--encoder libx264` writing to scratch only |
| AC-016 | M-009, S-005, S-007, Q-5 | **argv (H-10), all three secrets.** Rig recorder password `rigpass-7f3a`, unencrypted, secret set, `_main_h264` being watched, go2rtc auth on: `ps -ww -axo pid,ppid,args` of every pid in the guardian's tree (go2rtc, `hikrelay.py`, every ffmpeg incl. the chained one) contains **none** of `rigpass-7f3a`, the derived api password, the derived rtsp password (the three values are computed in the test from the test secret); the generated `go2rtc.yaml` `_main_h264` value is `ffmpeg:<id>_main#video=h264...`; `_main` still carries `rtsp://u:p@...` only inside the 0600 config. Secret unset: the source string is byte-identical to today's. **MR (second uid):** `sudo -u _nobody ps -ww -axo args` shows none of the three. If any is present and cannot be removed by config/env/fd, the unit stops (SEC-b item 2 (iv)) | IT (rig, `tools/mac_it_argv.py`) + MR |
| AC-017 | M-009, F-103 | **H-9 (secret-gated).** Secret set, with `umask 0` and `Path.chmod` patched to raise, `Go2rtc._spawn` leaves `go2rtc.yaml` mode `0600` and key generation leaves `export_signing_key.pem` `0600` (never created wider); pre-existing wider files are repaired to `0600`; the signing key bytes and fingerprint are unchanged for an existing key. Secret unset: today's write-then-chmod behaviour (the test pins it) | UT `tools/test_perms.py` |
| AC-018 | M-009, M-002 | **umask and tree modes.** With the guardian running the backend on the rig and a scratch data dir: after first start, a connection save, a thumbnail, an export, an enhance job (degraded path is fine) and a backup, `find <data> -type f` has modes in `{600,400}` and `find <data> -type d` has `700`; `stat -f %Lp` of `settings.json`, `auth.db`, `go2rtc.yaml`, `export_signing_key.pem`, `recorder_auth_failed.json` (induced by a rig 401), `recorder_login.lock` is `600`; a second local user (`sudo -u _nobody ls/cat`) gets permission denied | IT + MR (second user) |
| AC-019 | E-001, E-013, M-002 | The backend honours `SENTINEL_DATA=/tmp/.../Application Support/SentinelEye` (path with a space): settings saved, `auth.db` created, an encrypted-source relay launched by go2rtc reads `--settings` there (AC-004), export writes under it. Setting `SENTINEL_DATA_DIR` has no effect (a test sets only that and checks the default `ROOT/data` would be used, then removes it) | UT + IT |
| AC-020 | M-011, M-008 | **Client mutual authentication (M100; replaces rev 1's owner check).** Against a real backend started with the secret (`tools/mac_playback_fixture.py`) the `VerifiedConnection` completes the hello (SEC-a2) and only then sends credentials. A **recording squatter** (a listener on the port that records every byte it receives and answers like the real backend, including a spoofed `GET /api/auth/me` of `{auth_enabled:false,via:"none",role:"admin"}` and a hello-shaped `{"proof":"..."}` with a wrong value) receives **zero bytes** of `Cookie`, `X-Sentinel-App`, password or request body in each of: (1) squatter bound before the first start, (2) **swap during a restart gap** (real backend killed, squatter bound, the app's next request), (3) a listener of **unknown owner** on a random port the app was told to use, (4) a WebSocket upgrade attempt; in each the app shows the AC-109-family error "This isn't the Sentinel Eye video engine on port <p>" and never a role. A hello is observed **before every WebSocket upgrade** and on **every new connection** (counted on the real backend's access log), and a connection that was closed is not reused (the second request opens and verifies a new one). Unit level (fake transport): 1 s timeout, non-200, malformed JSON, wrong proof, proof for the other purpose, proof for a different nonce, and credentials-before-proof each fail closed; the proof is compared **only** through one helper, `ConstantTime.equal(_:_:)` (a grep test fails if any other `==` or `memcmp` touches proof, secret or password bytes in `mac/SentinelCore/Sources/**/Security` and `API/`), and that helper is unit-tested (equal, unequal at the first byte, unequal at the last byte, different lengths, empty). **Rev 2 (2026-12-18):** the squatter fixtures above must also include a **relay** (AC-026), the expected proof is the v2 channel-bound one (AC-025), and credentials are only ever written on the connection that was verified (AC-029). U-91's frozen tests and `tools/vectors/hello.json` change under U-98 (logged in `docs/mac/FROZEN.md`). **Red-team additions (2026-12-18):** (a) a **stub backend answering a v1-label proof** (valid under the old label) is refused with the AC-020 error and zero credential bytes (the client accepts only v2); (b) the "new random port, respawn" recovery is **rate-limited to 3 respawns per minute** (virtual clock); the next failure shows a user-visible error with Retry and respawns nothing, so a squatter cannot drive an endless respawn loop; (c) only `VerifiedConnection` opens sockets to the server port (AC-030) | UT (Swift) + IT (`tools/mac_it_squatter.py`) |
| AC-021 | M-008, M-011, E-P1 | **Hello endpoint (H-11; M100).** Secret **unset**: `GET /api/app/hello` answers exactly as an unknown `/api/` path does on `main` (anonymous 401, admin 404) and is not matched by `PUBLIC`. Secret **set**: public (no cookie, no header needed); a 43-character base64url `n` and `p` of `http` or `ws` give 200 and `proof` equal to the **v2** vector in `tools/vectors/hello.json` for the request's real server and client endpoints (also read by the Swift test; **rev 2:** the label is `sentinel-eye/app-hello/v2` and the v1 label never validates; a request carrying any proxy header (`X-Forwarded-For`, `Forwarded`, ... the AC-011 list) answers **400 and no `proof`**; two requests from different client ports get different proofs for the same nonce); `n` of length 0, 31, 33, 64, non-base64url characters, a missing `n`, a repeated `n`, `p` missing/`rtsp`/`HTTP` give **400 and no `proof` field**; the response has `Cache-Control: no-store`; the secret appears in no response, log or audit row. **Oracle test:** over a fuzz of nonces (all lengths 0..64, the ASCII labels `sentinel-eye/go2rtc-api/v1` and `sentinel-eye/go2rtc-rtsp/v1` encoded as nonces, the derived api and rtsp passwords as nonces) and both purposes, no accepted response's `proof` equals the derived api password or the derived rtsp password. `tools/test_ws_routes.py` unchanged | UT `tools/test_app_hello.py` |
| AC-022 | W-006, M-008, M-009 | **RTSP authentication and listener identity.** Against a scripted fake RTSP server: (a) a server offering **only Basic** (and one offering Basic first, Digest second without `qop`) receives **zero** `Authorization` bytes, the client closes and reports "unsupported authentication"; (b) a Digest challenge is answered with the standard response computed from the derived rtsp password, which never appears on the wire in clear, in the URL or in logs; (c) `RtspPortIdentity` (fake process table) refuses when the pid listening on the RTSP port is not in the guardian's tree, and is run before **every** connect and reconnect (a test with three consecutive reconnects counts three checks); (d) the documented residual (a process that wins the port after the check) is stated in SEC-b item 4 and the Digest-only rule bounds it to forged video, never credentials | UT (Swift) |
| AC-025 | M-008, M-011, E-P1 | **Channel-binding vectors (D-18 rev 2; M100).** **In the HMAC message, `nonceBytes` is the base64url-DECODED 32 bytes of `n` (not the 43 ASCII characters)**; a vector with a nonce containing `0x00` bytes pins this. A `NWConnection` whose local endpoint is **nil** or not an IP literal, or differs from what the backend saw, is a **hard failure, and the client never falls back to the URL's host or port** (unit test with a fake transport reporting nil, then a different port). `tools/vectors/hello.json` holds, for a fixed secret and nonce, expected v2 proofs for: IPv4 loopback (`127.0.0.1:P`/`127.0.0.1:C`), a LAN IPv4, `::1`, a compressed IPv6, an IPv6 with a zone id (`fe80::1%en0`, zone stripped), an IPv4-mapped IPv6 (`::ffff:127.0.0.1` equals the IPv4 vector), uppercase hex input (lowercased), and ports `1` and `65535`; each vector also lists inputs that must be **rejected** (no proof; backend 400, client hard failure): a hostname (`localhost`), an IPv4 with a leading zero (`127.000.000.001`), a port with a leading zero or sign, an empty host, a missing `scope["client"]`. The Python function and the Swift function read the same file and agree on every vector, and changing any one of the four endpoint fields, the nonce, the purpose or the label changes the proof (the oracle fuzz of AC-021 still holds with the v2 message). Run with the `NWConnection` of a real loopback connection to a real backend: the client's expected proof equals the backend's (the server side is measured, E2: `scope` equals `getsockname()`/`getpeername()`) | UT `tools/test_app_hello.py`; UT (Swift) `SC --filter HelloProof` |
| AC-026 | M-008, M-011 | **Relay refused (D-18 rev 2, SEC-a2; M100).** A **relay fixture** (`tools/mac_it_squatter.py --relay`): a listener the app is told to use that forwards every byte to the real backend started with the secret (so it returns the real valid proof, the real `me`, everything). For each of: (1) relay on the port before the first start, (2) relay replacing the backend in a restart gap, (3) relay on `127.0.0.1:P` while the backend listens on the wildcard `0.0.0.0:P` (the pre-rev-2 LAN shape; E1 showed a same-uid process with `SO_REUSEADDR` can bind it, so this case is reachable), (4) a WebSocket upgrade through the relay, (5) the relay adds `X-Forwarded-For` toward the backend: the client **refuses** (error of AC-109 family "This isn't the Sentinel Eye video engine on port <p>") and the relay's capture contains **zero bytes** of the secret, of `X-Sentinel-App`, of the cookie value and of any request body: only the hello `GET` (nonce and purpose, no credential header). The same test against a transparent direct connection passes (the relay case differs only by the relay). Accepted residual: a relay that drops or stalls the hello causes the same error and no credentials (denial of service by a local process is accepted, SEC-a2 Residual) | IT (`tools/mac_it_squatter.py`) + UT (Swift, fake transport reporting a different local endpoint) |
| AC-027 | M-005, M-004, E-P2 | **LAN bind (D-18 rev 2; M100).** LAN off: exactly one uvicorn listener, `127.0.0.1:P`. LAN on: exactly two uvicorn listeners, `127.0.0.1:18007` and `<chosen interface address>:18007`; `lsof -nP -iTCP -sTCP:LISTEN` of the guardian's tree shows **no `*:18007`, no `0.0.0.0:18007` and no `[::]:18007`**; a second process can neither bind nor receive connections on either of the two; the backend is started with proxy headers off (`proxy_headers=False` in `serve.py`'s `uvicorn.Config`, asserted by a unit test of `serve.py` and by a request carrying `X-Forwarded-For` that does not change `scope["client"]`, E3). The backend is started by `serve.py` through `uvicorn.Server(uvicorn.Config(app, proxy_headers=False)).serve(sockets=[...])` (E4: the CLI cannot do two sockets) and serves both sockets with lifespan, go2rtc start and the playback WebSocket working; with LAN off the socket list is loopback only. A bind of `127.0.0.1:P` by a second same-uid process (with `SO_REUSEADDR`) fails (E1). **`serve.py` never sets `SO_REUSEPORT`** (unit test of the socket options), and a second binder **with `SO_REUSEPORT`** on `127.0.0.1:P` and on `<LAN address>:P` is refused (U-98 IT). **MANUAL_TEST (MR):** a phone reaching `LAN-IP:P` (the LAN data path was not exercised in the sandbox), and the cross-uid bind attempt from the clean account (E1, not tested). AC-110 is amended to match | IT (`tools/mac_it_loopback_audit.py`, `tools/mac_it_guardian.py`) + UT (supervisor argv) |
| AC-028 | M-004, M-008 | **Listener ownership (D-18 rev 2; M100).** **Best effort, same-uid visibility only:** libproc cannot see other users' sockets, so an `EPERM`, an unreadable owner or a listener whose pid cannot be resolved is **"unknown owner" and refuses**, never "no foreign listener"; the hello is the **sole** defence against a cross-uid squatter (test first with a root-owned listener on `P`: the check refuses, and the hello still fails closed on its own). **The listening pid must equal the pid the supervisor recorded for the guardian's child** (`launch.py` runs the target in the same process, so there is no intermediate process; asserted in a real bundle launch, U-24/U-98). `ListenerOwnership` (libproc, fake process table in unit tests) refuses before **every** connect and reconnect when any listening socket on port `P`, on any address, belongs to a pid other than the spawned backend pid (matched on pid **and** start time), or when there is none; a unit test with three consecutive reconnects counts three checks; a second socket on `127.0.0.1:P` owned by another pid next to the backend's `0.0.0.0:P`-style socket is refused; after the backend dies and a squatter binds the same port, the next connect is refused before any byte is sent. The check never replaces the hello (a test with a passing ownership check and a failing proof still fails closed, and the reverse) | UT (Swift) + IT (`tools/mac_it_squatter.py`) |
| AC-029 | M-008, M-011 | **Credentials only on the verified connection (D-18 rev 2; M100).** In the real client with a recording server: the hello is the first request on each TCP connection and carries no `Cookie`, `X-Sentinel-App` or `Authorization`; every later request and the WebSocket upgrade carries credentials only if sent on **that same** connection (observed by the server as the same peer address and port); when the server closes the connection after the hello, or the verified connection is gone, the client opens a new one and sends a new hello **before** any credentialed request (the capture of the new connection shows hello first); the nonce is 32 bytes, unpadded canonical base64url (`=`, `+`, `/` absent), and differs on every connection and every upgrade (100 consecutive nonces distinct); the client follows no redirect (a 302 to a credentialed URL receives zero credential bytes); HTTP 200 with a wrong `purpose` echo, non-200, a body that is not the expected JSON, and a timeout are each a hard failure with no credential written and **no retry with credentials on that listener**. Keep-alive and upgrade as the second request on uvicorn are measured (E2); the IT keeps them as a regression guard, and a failure stops the unit and escalates to the UDS fallback | UT (Swift, fake transport) + IT (`tools/mac_it_squatter.py`) |
| AC-030 | M-008, M-011 | **Only `VerifiedConnection` talks to the server port (D-18 rev 2, red-team; M100).** (a) `VerifiedConnection` uses `NWConnection` with plain TCP only (no TLS, no proxy: `preferNoProxies` set and no proxy configuration, so a system HTTP proxy cannot see or forward the traffic), and writes the hello only after the state is `.ready`; a unit test with a fake transport asserts nothing is written before `.ready` and that a system proxy setting changes nothing. (b) `mac/build/check_app_sockets.sh` (U-21) greps the app targets and fails on any use of `URLSession`, `URLRequest` or `WKWebView` outside the allow-list file `mac/build/app_socket_allowlist.txt` (Sparkle, the enhancer wheel and model downloads, added by U-93 and U-62 with a reason each); a planted violation in a scratch copy makes it fail. Owner: U-92 for (a), U-21 for (b) | UT (Swift) + script test |
| AC-024 | F-103, E-P3 | **H-12 signing key atomic create (optional U-90; M100).** 16 processes call `_signing_key()` concurrently on a data dir with no key: exactly one key file results, mode `0600`, every caller returns the same public key, no temporary file is left; a pre-existing key that is truncated or unparseable makes `_signing_key()` raise and the file's bytes and mtime are unchanged (it is never regenerated or overwritten); the fingerprint of an existing valid key is unchanged; `tools/test_export.py` passes 12/12 | UT `tools/test_signing_key.py` |

### 6.2 Supervision, data, ports, LAN, bundle

| AC | Parity | Criterion | Verify |
|---|---|---|---|
| AC-101 | E-001, E-005..E-009, E-011..E-013, E-016..E-018, M-021 | **Clean environment.** `BackendEnvironment.make(...)` returns exactly the keys in section 1.6 for the given inputs; with a polluted parent environment (`SENTINEL_ADMIN_PASSWORD`, `SENTINEL_HWACCEL=cpu`, `SENTINEL_HWACCEL_RESOLVED`, `PYTHONPATH`, `PYTHONHOME`, `DVR_PASS`, `HIKRELAY_FFLOG`, `TZ`, `SENTINEL_DATA_DIR`, `PATH=/usr/bin:/opt/homebrew/bin`) none of them reaches the output; `PATH` is exactly `<bundle>/Contents/Resources/bin`; a `Process` launch of the bundled python with that environment cannot resolve `git` (`shutil.which("git")` is `None`). The bundle tree hash before and after a 5-minute run is identical (E-018: nothing written into the bundle) | UT + IT |
| AC-102 | E-002..E-004, E-012, M-004 | **Ports (rev 2, RT5/R14).** LAN **off**: `PortPicker` returns a random free loopback server port and three distinct free loopback ports for go2rtc, **different on every call** (two consecutive spawns in the supervisor test get different server ports with probability-1 injected sequences), none in `{8007,1984,8554,8555,8081,1990,1994,8654,8656,8664,8665,18007,18555}`; **with 18007 occupied by a listener the test opens, LAN off still starts** (on a random port) and the test asserts the port used is not 18007. LAN **on**: the server port is exactly 18007 and WebRTC 18555; with either occupied the picker reports "busy", picks no other, and the LAN switch stays off with AC-109's message. `serve.py` is invoked (D-18 rev 2) with the socket list `[127.0.0.1:<random>]` (LAN off) or `[127.0.0.1:18007, <LAN interface address>:18007]` (LAN on), **never `0.0.0.0`**, never via `SENTINEL_PORT`, which is absent from the environment. A bind failure of uvicorn/go2rtc on a random port respawns with a new port up to 5 times then shows the S1 error. **Port safety is re-evaluated on every respawn:** the picker, the forbidden-list check and the AC-020 handshake each run again (the test counts one picker call and one hello per spawn over three crash restarts) | UT |
| AC-103 | M-001, F-008, X-010 | **Start sequence.** Order asserted from `supervisor.log` with a fake backend: data dir created 0700, lock taken, probes clean, guardian spawned, `GET /api/status` polled every 500 ms until `go2rtc:true`, then the shell is shown. Not healthy within 60 s: the group is killed, S1 shows "Can't start the video engine" with a log tail that contains no secret, and Retry restarts | UT (fake server) + UI |
| AC-104 | M-003 | **Liveness.** Two consecutive failed probes (1 s apart) or `go2rtc:false` for 30 s trigger a restart; back-off sequence 1, 2, 4, 8, 16, 30, 30 s (virtual clock), reset after 30 s healthy; "Restarting video engine" is shown while down and cleared when healthy; go2rtc's own watchdog is not interfered with (a single `go2rtc:false` probe does nothing) | UT (virtual clock) |
| AC-105 | M-001, M-017 | **Guardian scenarios** (the four of SPIKE-4, run twice): Cmd-Q, SIGTERM to the app, SIGKILL to the app, SIGKILL to uvicorn with a fresh restart; each asserts all descendant pids dead within 15 s, ports free, and the intended mechanism line in `supervisor.log` (`signal`, `applicationShouldTerminate`, `pipe-eof` or `app-exit`, `backend-exit`) | IT (`test_lifecycle.sh` productised) |
| AC-106 | M-017 | **Orphan sweep (RT17).** The previous run recorded `(pid, process start time)` of the guardian and each child in `.app.lock`/`supervisor.log`. Seeded fake process table: a stale `go2rtc` and `python3.14` whose recorded pid **and start time** match are killed (TERM then KILL); an **unrelated `go2rtc`** (different pid) is untouched; a process whose pid equals a recorded pid but whose **start time differs** (pid reuse) is untouched; a stale process whose executable path is under a **translocated** or moved app path is still matched (the match never uses the path). **Ordering:** a second instance that fails `flock` kills nothing (asserted with a fake that records any kill call); the sweep runs only after `flock` succeeded. A stale pid record is removed | UT (fake process table) + IT |
| AC-107 | M-025 | **Single instance.** A second launch with the same data dir fails `flock` on `.app.lock`, activates the first instance's windows and exits within 2 s without spawning anything; `LSMultipleInstancesProhibited` is in `Info.plist`; after `kill -9` of the first app the lock is free for the next launch | UT + IT |
| AC-108 | M-004, M-025, F-008 | **Second-backend warning (before anything starts).** A listener answering `{"go2rtc":true,...}` on 127.0.0.1:8007 or any port in `foreignProbePorts` (or go2rtc `/api/streams` on 1984) makes the app show the SEC-c sheet **and spawn nothing** (no guardian process, no write to the data dir beyond the lock); "Check again" re-probes; "Start anyway" needs a second confirmation and writes a line to `supervisor.log`; with the listener gone the normal start proceeds. The probe runs before a recorder connection could be polled (asserted by a recording fake recorder that sees zero connections) | UT + IT |
| AC-109 | M-004 | **Port in use (LAN on only; LAN off picks another random port, AC-102).** Server port 18007 held by another process: S1 shows "Port 18007 is in use by `<name> (pid N)`" (parsed from `lsof -nP -iTCP:18007 -sTCP:LISTEN -Fpc`), Retry re-checks, Quit exits; nothing is spawned; the app never kills the holder | UT (parser) + UI |
| AC-110 | M-005, E-P2 | **Loopback audit against a defined allow-list (R12).** The **allowed listener set** is: LAN **off**: uvicorn TCP on the server port; go2rtc TCP on the API port, TCP on the RTSP port, TCP and UDP on the WebRTC port; **every one on `127.0.0.1` or `::1`**; nothing else (no other port, no `*`/`0.0.0.0`/`::` address, no listener of `hikrelay.py` or ffmpeg). LAN **on** (rev 3, D-18 rev 2): uvicorn TCP on exactly two sockets, `127.0.0.1:18007` and `<chosen LAN interface address>:18007` (**never `*:18007`**, AC-027), and go2rtc TCP+UDP `*:18555`; the go2rtc API and RTSP listeners stay on loopback; nothing else. The set is **measured, not assumed**: PLAN U-05 (`tools/mac_it_listeners.py`) runs the real go2rtc and writes the observed set to `tools/vectors/listeners.json`; U-14 re-measures it with auth on and the committed file must equal that; U-24/U-66 run `lsof -nP -iTCP -sTCP:LISTEN -iUDP` restricted to the guardian's process tree (`-a -p <pids>`) and fail on any listener outside the file; turning LAN off again returns to loopback only (re-measured) | IT (`tools/mac_it_listeners.py`, `tools/mac_it_loopback_audit.py`) |
| AC-111 | M-024 | **Sleep and wake.** With a fake `NSWorkspace` notification centre: `willSleep` pauses health probes (no restart during sleep); `didWake` runs one immediate probe within 1 s, restarts the backend if dead, and posts a "reconnect" event that makes every Live tile and Playback socket reopen; the display-awake assertion is re-evaluated (AC-803). Real sleep: MR | UT + MR |
| AC-112 | M-007, F-063, F-165 | **Local Network denied.** `LocalNetworkProbe` maps `NWConnection` `.waiting(.posix(EHOSTUNREACH))`/`policyDenied` to state `denied` and any other failure to `unreachable`; `denied` shows "Local network access is off for Sentinel Eye" with an "Open System Settings" button (URL `x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork`), `unreachable` shows the F-063 wording; the state re-evaluates when the app becomes active and every 5 s; `Info.plist` contains `NSLocalNetworkUsageDescription`. Prompt text and the real errno: MR | UT + MR |
| AC-113 | M-002, M-009 | **Data dir creation.** Absent: created `0700`; present `0755` and user-owned: tightened to `0700` before spawn; a symlink, a directory owned by another uid, or a path under `~/Documents`, `~/Desktop`, `~/Downloads` or iCloud Drive: the app refuses to spawn and shows why (SPIKE-4: Python hangs there) | UT (temp dirs) |
| AC-114 | M-018 | **Egress audit.** (a) Static (rev 3): a test fails on any URL/host literal in `mac/` sources other than loopback, RFC 1918 formats, **exactly the `SUFeedURL` string of AC-920 and the pinned enhancer release URL prefix of AC-704**, and licence text; **the only allowed third-party import is the one pinned Sparkle package** (grep of `project.yml`, `Package.swift`, imports: a second package, an analytics, crash-reporting or telemetry import, or `SUEnableSystemProfiling` set to anything but NO, fails). (b) Dynamic: a 10-minute rig session with a `pf`/`lsof -i` capture shows connections only to loopback and the configured recorder/rig address; **zero connections to the feed host before the user has answered Sparkle's permission prompt (a fresh `defaults` domain), and zero to the enhancer release host before an admin clicks Install**; no DNS query is issued by the app process in that window. **(verify:)** `releases/latest/download/appcast.xml` redirects to a GitHub asset host; **U-93 records the observed redirect chain from a real run and does not name a host from memory**; **fail-closed default:** until recorded, the dynamic check fails on any host other than `github.com` and the hosts the recorded chain lists. (c) After consent, the capture shows only the feed host chain (and the DMG host chain if the user accepts an update) | UT + IT |
| AC-115 | M-016 | **Logs and diagnostics.** Help > Open Logs reveals `<data>` logs; "Copy diagnostics" output (versions, ports, state, last 200 log lines) is run through a redactor and a seeded test proves it removes: the recorder host and username, the recorder password, the verification code, the app secret, the derived go2rtc passwords, cookie values, `Authorization` headers, and any `rtsp://user:pass@` URL; log rotation at 10 MB with one `.1` generation still passes `tools/test_log_rotation.py` | UT |
| AC-116 | M-002, Q-11 | **Import.** From a scratch source dir: copies `settings.json`, `auth.db`, `avatars/`, `playback.db`, `recorder_auth_failed.json` (if present) and, only if ticked, `export_signing_key.pem`; the source tree's checksums are unchanged (copy, never move); refused while the SEC-c probe finds a running source backend; refused to overwrite an existing destination `settings.json` without the typed confirmation; the fingerprint before and after is shown when the key is imported; resulting modes are `600`/`700`; the member allow-list, size caps and `settings.json`/`auth.db` validation of AC-129 apply to the imported directory too | UT |
| AC-117 | M-038, B-020 | **Backup and restore.** Round trip on a scratch dir: archive contains exactly `settings.json`, `auth.db`, `avatars/`, `playback.db`, `export_signing_key.pem`; excludes `exports/`, `thumbnails/`, `enhance/`, `models/`, logs; created `0600`; **the passphrase option is ON by default** (RT10; the archive holds the recorder password and the signing key): the Back Up sheet opens with the passphrase field required and a visible "Create an unencrypted backup" opt-out that needs a second confirmation naming the contents; an encrypted archive is not readable with a wrong passphrase (AES-256-GCM, PBKDF2-HMAC-SHA256 600 000 iterations) and reading it with no passphrase reports "This backup is encrypted"; restore stops the backend, replaces the files, restarts, and bookmarks and `calibration_history` rows survive (row counts equal); different signing-key fingerprints are shown before and after | UT |
| AC-118 | M-039 | The Help page and README section list the exact paths, Keychain service names and preference domain to remove (checked by a test that reads the strings from the code constants); "Erase all Sentinel Eye data…" (if RA-14 approved) stops the backend, requires typing `ERASE`, deletes the data dir, the Keychain items and preferences, and leaves nothing under the data dir path | UT + MR (clean VM) |
| AC-119 | M-002, Q-14 | After first start `exports/`, `thumbnails/`, `enhance/`, `models/`, `*.log` carry `NSURLIsExcludedFromBackupKey` (`URLResourceValues`), and `settings.json`, `auth.db`, `avatars/`, `playback.db`, `export_signing_key.pem` do not | UT |
| AC-120 | M-006, F-140, F-145, P-001 | **LAN opt-in logic.** Table test of `LanAccess.canEnable(me, docsProbe)`: no accounts -> disabled with "Create an admin account first"; accounts but viewer/operator or limited -> disabled with "Only an admin can change this"; admin person **and docs probe all-404** -> enabled; admin person with **any of `/openapi.json`, `/docs`, `/redoc` not 404, or the probe failing/timing out** -> disabled with "The video engine's documentation endpoint is open" (fail closed; RT7; stubbed with `tools/mac_stub_backend.py` serving 200 on `/openapi.json`, and with a real backend started without the secret to prove the probe sees the open docs); the probe runs again at every launch with the preference on. Enabling restarts the backend on 18007 with `--host 0.0.0.0`, no `SENTINEL_WEBRTC_BIND`; disabling restarts on a new random loopback port with `127.0.0.1`/`SENTINEL_WEBRTC_BIND=127.0.0.1`; at launch with the preference on and no accounts the app turns it off (notice) and `bypass_cidrs` is never written by the app | UT |
| AC-121 | M-006, M-010, M-028, F-087 | **LAN URL and web UI.** The address list contains the primary IPv4 and `<hostname>.local`; the QR decodes (Core Image detector in the test) to `http://<ip>:18007/`; with LAN on, an unsigned `curl http://<lanip>:18007/` returns the login page byte-identical to `web/login.html` (via redirect), `GET /api/status` returns `{go2rtc}` only, `/docs` is 404; the URL updates on `NWPathMonitor` change. A phone and a TV sign in and watch live; plain-HTTP Playback is unavailable and the note says so (MR) | IT + MR |
| AC-122 | M-010, M-021, E-017 | **Bundle layout.** `Contents/Resources/{app,web,bin/go2rtc,bin/ffmpeg,bin/ffprobe,python,guardian.py,launch.py}` exist and are siblings as `settings.ROOT` requires; the Release binary contains no `SENTINEL_EYE_DEV_BACKEND_URL` string (`strings` count 0, AC-814); `ffprobe` is next to `ffmpeg`; no `.env`, `data/`, `.git`, `git` binary or `*.pem`/`*.db` inside the bundle; `app/` and `web/` equal `git ls-files app web`; `otool -L` scan shows 0 references outside `/usr/lib`, `/System` and `@loader_path` (SPIKE-3 check) | UT (script) |
| AC-123 | M-022 | `codesign --verify --deep --strict` passes before and **after** the app has run 5 minutes; hardened runtime on; entitlements are exactly `com.apple.security.cs.disable-library-validation` (the only one SPIKE-3 found necessary; the app is not sandboxed, so no network entitlements) and, only if the enhancer manifest (D-11 (a)) contains numba, `com.apple.security.cs.allow-jit`; **Sparkle (rev 3):** its embedded helpers (`Autoupdate`, `Updater.app`, the XPC services if present in the pinned version) are signed inside-out with the **same identity** and hardened runtime, `codesign --verify --deep --strict` passes before and after the 5 minutes, and `codesign -d --entitlements -` of the app shows the set **unchanged by Sparkle**. **(verify:)** whether the pinned Sparkle needs an entitlement or a `mach-lookup` exception for a non-sandboxed app (it should not); **fail-closed default:** no entitlement is added without a recorded failing run that names it; `spctl` result is recorded (expected rejected: not notarised, D-09) | IT |
| AC-124 | M-019, E-007, E-008, F-053 | With VideoToolbox encode forced to fail (`SENTINEL_HWACCEL` is never set; the test uses a fake `ffmpeg` that fails the self-test) `/api/status` `hwaccel` is not `videotoolbox` and the app shows "This Mac can't encode video with VideoToolbox, so converted HD streams are unavailable"; the app never sets `SENTINEL_HWACCEL=cpu` and the bundle has no `libx264` (`strings`/`ffmpeg -encoders` check). The fake-ffmpeg part runs in CI; the check that a real Mac reports `hwaccel: "videotoolbox"` is **LO**: `curl` of the rig backend's `/api/status` under the guardian, output shown (a hosted VM may fail the VideoToolbox self-test, which is exactly the error state tested here) | UT + IT (CI); IT (LO) |
| AC-125 | M-015 | **About and Licences, as assertions.** (1) `AboutModel` fields equal their sources: `version` = `CFBundleShortVersionString` and the `SENTINEL_VERSION` given to the backend; `build` = `CFBundleVersion`; `python` = the output of the bundled `python3.14 -V` (e.g. `Python 3.14.11`); `go2rtc` = the output of `bin/go2rtc -version`; `ffmpeg` = the first line of `bin/ffmpeg -version`; a test with fake binaries proves each string is read, not hard-coded; a failing binary shows "unknown" for that field and nothing else changes. (2) `LicenceCatalog` has one entry per package name in `requirements.txt` (parsed from `name==version` lines, 100 % of them), each with a non-empty licence name read from the package's `*.dist-info/METADATA` and a licence text file that exists in `Resources/licences/`; the test fails if any package has no entry or an empty licence; plus go2rtc (MIT), ffmpeg (LGPL 2.1+, version, source-offer URL equal to `FFMPEG_SOURCE_URL` in `mac/build/pins.env`, and the text "build script: `build-ffmpeg.sh`"), CPython, `qrcode.js`, `video-rtc.js`, **and Sparkle (MIT) with the licence texts of every component bundled in its framework (read from the pinned Sparkle's own `LICENSE`; a test fails if the pinned package's licence file lists a component with no entry in `Resources/licences/`)**. (3) Licences window lists exactly the catalogue's names in alphabetical order (UI test reads the table) | UT + UI |
| AC-126 | (errors section) M-002 | **Disk full.** `DiskSpaceMonitor` (fake `statfs`): below 1 GiB shows the warning banner, below 100 MB blocks starting an export with the reason, back above 2 GiB clears; export `error` texts from the server are shown verbatim | UT |
| AC-127 | M-030, M-032 | **Display changes.** With fake screens: removing the display a window is on moves it to the main display and clamps the frame inside the visible area; a full-screen window on the removed display exits full screen first; the stored display id is replaced by main; adding it back does not move the window | UT + MR |
| AC-128 | E-018, M-021, M-017 | **Canonical launch form (R2).** `tools/test_launch_bootstrap.py` runs the **real** `Resources/launch.py` (from the source tree copy) with `python -I -B` against a scratch directory laid out like `Resources/app`: (a) `launch.py script app/flatimport.py` (path relative to the scratch `Resources/`) where `flatimport.py` does `from settings import DATA` / `import hwaccel`-style flat imports succeeds (control: `python -I -B flatimport.py` fails with `ModuleNotFoundError`, proving the bootstrap is what makes it work); (b) `launch.py module uvicorn --version` runs; (c) `PYTHONPATH=/evil` and `PYTHONHOME` in the environment are ignored (`sys.path` has no `/evil`); (d) nothing is written under the app directory (no `__pycache__`; `find` before and after); (e) a `script` target that resolves outside `Resources/` (absolute path, `..`, a symlink pointing out) or a missing target exits non-zero with one clear line and no secret or path leak in the message; (f) `sys.argv` seen by the target equals the arguments after the target; (g) `module` mode is allow-listed: `launch.py module uvicorn --version` runs, `launch.py module os` (or any module outside `uvicorn` and `Resources/app`) exits non-zero with one clear line. `tools/mac_it_reset_signin.py` (PLAN U-60) runs the **real CLI** this way: `launch.py script app/auth.py list-users` and `... reset-password <user>` with the password on stdin against a scratch data dir, and a login with the new password succeeds; the same strings are what `ResetRunner` produces (AC-233). The relay's no-flag launch by go2rtc is not part of this AC (section 1.1) | UT + IT |
| AC-129 | M-038, M-002, Q-11, Q-14 | **Restore and import hardening (RT9; M100 for the validator).** Fixture archives built in the test, each of which must be **rejected with nothing changed in the live data dir** (compare a tree hash before and after): a member `../x`, an absolute path, a member that is a symlink, a hard link, a duplicate name, a name with a control character or NUL, a member outside the allow-list that would overwrite `go2rtc.yaml`, one over 512 MiB (sparse), a total over 2 GiB, more than 5 000 members, `settings.json` that is not JSON or fails the schema (e.g. port 70000), `auth.db` that is not SQLite or fails `integrity_check`, a truncated encrypted archive. A valid archive restores via **stage then atomic rename**; a fault injected after the stage and before the swap leaves the old directory in place and a fault after the swap but before the backend is healthy **rolls back** to `<data>.pre-restore`. After a successful restore or import `lanAccessEnabled` is false and the backend starts on loopback; if the restored configuration has a non-empty `bypass_cidrs` the sheet lists the CIDRs and requires the explicit confirmation text before the backend starts, and **declining** leaves the old data restored (not the new). Modes of everything created are `600`/`700` | UT |
| AC-131 | M-001, M-017 | **Guardian death (red-team U-19).** The supervisor watches the guardian's own pid (kqueue `NOTE_EXIT` or `waitpid`), not only the backend's health. Test with a fake guardian that spawns a child and a grandchild in its group: `SIGKILL` the guardian, and the supervisor calls `killpg(guardian_pgid)` so every pid in the group is dead within **N = 10 s** (the 8 s TERM-to-KILL grace is not used: the guardian is already gone, so TERM, 2 s, KILL), `supervisor.log` records the mechanism `guardian-exit`, and ports are free. The kill targets the recorded pgid only, never `-1` and never a pgid that is not the one spawned (a fake process table records every kill call). A guardian that exits normally after its own cleanup produces no extra kill | UT (fake process table) + IT (`mac/build/test_lifecycle.sh` scenario 5) |
| AC-132 | M-001, M-021, E-018 | **Guardian environment built from scratch (red-team U-19).** The `Supervisor` constructs the environment passed to `posix_spawn` as an explicit dictionary of exactly the section 1.6 allow-list plus `SENTINEL_APP_SECRET` and `SENTINEL_APP_MODE=1`; it never copies `ProcessInfo.environment`. Test: launch with `DYLD_INSERT_LIBRARIES`, `DYLD_LIBRARY_PATH`, `PYTHONPATH`, `PYTHONHOME`, `LD_PRELOAD` and `HTTP_PROXY` set in the app's own environment; the environment recorded at the spawn call has none of them, and its key set equals the allow-list exactly (no extra key) | UT (`SC --filter Supervisor`) |
| AC-133 | M-022, M-021 | **Hardened runtime on the bundled python (red-team U-19).** `codesign -d --entitlements - --verbose=4 SentinelEye.app/Contents/Resources/python/bin/python3.14` shows `flags=...(runtime)`, and the entitlements do **not** include `com.apple.security.cs.allow-dyld-environment-variables`. Behavioural check on the signed bundle: starting the bundled python with `DYLD_INSERT_LIBRARIES=<a test dylib that writes a marker file>` does not load the dylib (marker absent). The same applies to the bundled `go2rtc` and `ffmpeg` | IT (CI dry run, U-72) |
| AC-130 | M-004, M-025, F-008 | **Second instance, periodic.** With a virtual clock: a foreign backend (fake `{"go2rtc":true}` on a port in `foreignProbePorts`, default `[8007]`) that appears **after** a clean launch raises the banner within one 30 s probe interval, and again every 30 s until it disappears; adding a port to `foreignProbePorts` makes the probe cover it; the app's own server, API, RTSP and WebRTC ports are never reported. **"Start anyway"** is disabled while the foreign `/api/status` carries a recorder host equal to ours (case-insensitive, trailing dot ignored) **or** `recorder_auth_failed.json` exists in our data dir or the import source; when the foreign answer carries no host, "Start anyway" is enabled only after typing `LOCK MY RECORDER` exactly, and the confirmation is written to `supervisor.log` without the host. "Stop my video engine" stops our guardian group and nothing else | UT (virtual clock) + UI |

### 6.3 API client, sign-in, accounts, roles, shell

| AC | Parity | Criterion | Verify |
|---|---|---|---|
| AC-201 | F-160, X-010, M-011 | **API client.** Built on `VerifiedConnection` (AC-020) with no shared cookie storage and no disk cache; every request **after the hello of its connection** carries `X-Sentinel-App`; the session cookie is added from the Keychain as a `Cookie` header, never via `HTTPCookieStorage`; no `Origin` or `Referer` header is sent; the hello itself carries none of them; `APIError` carries `status`, `code` (`auth_required`, `2fa_required`, `forbidden`, `cross_site`, `rate_limited`) and `detail` (a string, or `field: msg; field: msg` joined from a validation array); 401 `auth_required` raises "signed out", 403 `2fa_required` raises "enrol", `Retry-After` is parsed for 429 | UT (URLProtocol fake) |
| AC-202 | B-002, F-008, F-009, F-024, P-001, P-002, R-035 | **Launch decision tree (`me`).** `{auth_enabled:false, via:"none", role:"admin"}` -> shell with the sign-in-off state; `{auth_enabled:true, via:"session"}` -> shell; `{auth_enabled:true, via:"anon"}` -> S2; `{auth_enabled:false, via:"anon"}` -> "This backend isn't accepting this app" error (no role assumed); network error, timeout, 5xx, malformed JSON -> F-008 "Can't reach the server" with the error and Retry, **never admin**; a stored Keychain cookie that is rejected is deleted and S2 shown | UT (table) + UI |
| AC-203 | F-020, F-026, R-036 | Empty username or password: "Enter your username and password." with no request; 401 "Wrong username or password" selects the password field; 429 shows "Too many attempts; try again in N s" with a live countdown from `Retry-After`, the button disabled until 0; 409 "Sign-in is off" returns to the shell; the request body is `{"username","password","remember":true}` | UT + UI |
| AC-204 | F-021, R-037 | 2FA step: field accepts 6 digits (and a `xxxx-xxxx` recovery code after "Use a recovery code"); a 401 whose detail contains "start again" returns to step 1 with the message; "That code isn't right" stays; 429 as AC-203 | UT + UI |
| AC-205 | L-016, F-045, R-038, M-008, M-011 | **Session storage (M100).** After login/bootstrap the `se_session` value is stored as a generic-password Keychain item (service `com.sentineleye.session`, account `session`) in the **legacy file-based keychain with an access-control list bound to the app's designated requirement** (the keychain class is fixed by AC-234) and **never** in UserDefaults, files, logs or `HTTPCookieStorage`; sign-out calls `POST /api/auth/logout`, deletes the item even if the call fails, and closes sockets; a `Set-Cookie` refresh replaces the stored value; a launch with no item and accounts present shows S2; two item reads return the same value (idempotent); a test greps UserDefaults, the data dir and logs for the token | UT (fake Keychain) + IT |
| AC-206 | F-010, P-008, B-013, R-043, R-044 | **Forced 2FA.** `limited:true` opens S3; Esc, Cmd-W, scrim click and interactive dismissal do nothing in both the enrol step and the recovery-codes step; "Sign out" works; after "I saved them" `me` is re-fetched and the shell opens (no relaunch); every other API call while limited is 403 `2fa_required` and shows S3 again | UT + UI |
| AC-207 | F-040, P-006, P-007 | **Account variants from stub `me` payloads.** The UI test drives `tools/mac_stub_backend.py` with exactly these `me` payloads (keys as `auth_api._me`: `auth_enabled, via, role, limited, session_id, user{id,username,kind,label,role,has_totp,avatar}`): **none** `{auth_enabled:false, via:"none", role:"admin", user:null}`; **bypass** `{auth_enabled:true, via:"bypass", role:"viewer", user:null}`; **device** `{auth_enabled:true, via:"session", role:"viewer", user:{kind:"device", label:"Lounge TV"}}`; **person** `{auth_enabled:true, via:"session", role:"operator", user:{kind:"person", username:"sam", has_totp:false}}`. For each, the set of accessibility identifiers visible on the Account page equals exactly: none = `{account.signinOff.note, account.turnOnSignin}` (the button only for role admin); bypass = `{account.trusted.note, account.signIn}` with the note containing the role word `viewer`; device = `{account.device.label}` showing "Lounge TV" and the role, and **no** password, 2FA, sessions or sign-out control; person = `{account.profile, account.password, account.twofactor, account.sessions, account.signOut}`. The copy comes from PARITY F-040 (read from the web source `web/js/account.js` by the unit and committed as a fixture); no identifier outside the set exists (the test enumerates the tree) | UT + UI + SS |
| AC-208 | F-041, F-175, R-040, R-041, R-042, X-003 | Profile editor: rename needs the current password ("Enter a username", "Enter your password to change your username" focus the field); rename then avatar order; photo: chosen image is square-cropped, downscaled to ~256 px JPEG and `<= 400 000` bytes before upload (a 4000x3000 PNG fixture); 422 "That photo couldn't be read" shown; avatar fetched with the session; toasts "Profile updated" / "Nothing to change" | UT + UI |
| AC-209 | F-042, F-176, R-039 | Change password: "Enter your current password", "The new password needs at least 10 characters" (9 chars rejected locally, 10 accepted), 400 "The current password isn't right" shown, success toast "Password updated — your other devices were signed out." and the stored cookie still works (this session is kept) | UT + UI |
| AC-210 | F-043, F-174, F-177, R-043..R-046 | Two-factor manager: enrol shows QR from the `otpauth://` URI (decodes back in the test) and the secret in groups of 4; confirm shows recovery codes once with Copy ("Copied") and Download (`sentinel-eye-recovery-codes.txt` via save panel); disable asks the confirm text and shows the server's 409 "Two-factor authentication is required for admins"; toast "Two-factor authentication is off." | UT + UI |
| AC-211 | F-044, F-143, R-047..R-049 | "Signed in on" lists sessions with "This device", "Active now"/"Last active …", IP; per-row Sign out (404 "No such session" handled); "Sign out everywhere else" shown only with more than one other session and toasts "Signed out N other session(s)." with correct singular/plural; admin also sees paired screens with Remove ("Screen removed.") | UT + UI |
| AC-212 | F-045, F-007 | Account menu variants (auth off, trusted network, person, device) have exactly the items and wording of F-007; Sign out returns to S2 and Keychain is empty (AC-205) | UI |
| AC-213 | F-001, F-002, F-003, F-006, F-111, P-003, P-004, P-005, P-013, K-020, B-008 | **Role matrix (presentation only).** The inputs are the stub scenarios `viewer`, `operator`, `admin`, `device-viewer` (`user.kind:"device"`, role viewer) and `bypass-viewer` (`via:"bypass"`) of `tools/mac_stub_backend.py` (payload keys as AC-207); the UI tests assert what the app **shows**, never what the server permits (that is `tools/test_auth_http.py`), and the stub counts requests so "no request to admin routes for non-admins" is observable. For those five: destinations enabled/locked, locked tooltip and F-002 toast wording ("Playback needs an Operator or Admin account — ask an admin to change your role."), Exports button, Bell, bookmark buttons, "Open in Playback", layout picker persistence, Settings panes, model Download buttons, menu items (K-020) each match the table of P-003..P-005; a viewer opening a deep link to Playback/Events is bounced to Live with "Your account can watch live only; ask an admin for more access"; a viewer's layout/arrangement changes are kept locally (RA-10) and never produce an error toast | UT (matrix) + UI |
| AC-214 | F-004, C-012 | Typed `Route` values and `sentinel://` URLs round-trip: `live/<id>`, `playback/<id>/<epoch>`, `events`, `settings/<tab>`, `account`; unknown ids and unknown tabs fall back to the destination root; a bell/event row whose channel number matches no camera shows "Channel <n>" with the action disabled | UT |
| AC-215 | F-005 | Leaving Settings with edits (switching pane, closing the window, Cmd-Q) asks "Discard changes?"; Cancel stays on the pane; Discard continues; no prompt without edits | UI |
| AC-216 | F-011, B-003, K-009 | `?` and Help > Keyboard Shortcuts open the overlay window; its rows are generated from the same `KeyBindingTable` the app dispatches from (test: every binding in K-001..K-016 appears, none that is not bound appears, `?`, `/`, timeline, trim and enhancer keys included, the text "Works on any Live or Playback screen." is absent); Esc or `?` closes | UT + SS |
| AC-217 | W-007, R-038 | A WebSocket closed with 4401 or an HTTP 401 `auth_required` during a session closes all sockets, deletes the Keychain item, shows S2 within 2 s; re-signing in restores the previous route | UT + IT |
| AC-218 | F-012, F-172..F-186 | **Toast catalogue.** A table-driven test holds all 88 call sites as `(id, kind, ms, text, source)` rows (data checked into the test, with the `grep -rn 'toast(' web/js` count as a comment) and asserts the Mac `ToastCenter` produces the same text and kind and duration for each triggering event; newest first, at most 3 visible (older removed), click dismisses and runs its action, default 4200 ms; F-179's H.265 wording is the one intentionally absent row; the Mac wording variants of F-053/F-165 are listed in the same table | UT |
| AC-219 | F-013, K-010 | Confirm (danger variant) and bookmark editor (title, note, severity) are system sheets: Esc closes the innermost, Tab is trapped, Return submits the title field, focus returns to the invoking control | UI |
| AC-220 | F-014, S-025, M-035 | **Theme mapping and persistence.** `ThemeController.apply(theme)`: `auto` -> `NSApp.appearance = nil`; `dark` -> `NSAppearance(named: .darkAqua)`; `light` -> `.aqua`; applied to **every open window** (3 windows in the test) within one run-loop turn and to a window opened afterwards. Persistence: for operator and admin the change sends exactly one `PUT /api/display` whose body contains `"theme":"dark"|"light"|"auto"` (stub counter = 1); for a **viewer** it writes UserDefaults `themeOverride` and the stub counter stays 0 and no error toast appears; after a relaunch each role gets the stored value back. A server value other than `auto|dark|light` (e.g. `"blue"`) falls back to `auto` without a crash. Screenshots of Dark/Light/Auto-with-system-dark for Live are stored (SS, review only; the assertions above are the criterion) | UT + UI + SS |
| AC-221 | F-063, F-069, F-088, F-161, P-010, R-009, R-005 | **Recorder notice.** State mapping table over `/api/status` payloads (anonymous, viewer, operator, admin; healthy, unreachable, rejected): the exact F-063 wordings incl. "Ask an admin to fix it." for non-admins, buttons "Try again" and "Settings" (admin) and "Status"; dismissal per launch; suppressed on Live when every tile is streaming; "Try again" calls R-005 and toasts "Trying the recorder again…", re-polls after 8 s; viewers never see an error string or address (P-010) | UT + UI |
| AC-222 | P-010, X-010, M-003 | `StatusModel` decodes the three payload shapes (anonymous `{go2rtc}`, non-admin, admin) without failing on missing keys, and exposes `recorder` health to non-admins only as yes/no | UT |
| AC-223 | P-011, R-003, B-009 | `Settings` decoding handles the redacted connection (`{channel_zero, configured}`) for non-admins; the app never writes the admin's connection block to disk, logs or UserDefaults outside `settings.json` (test greps); channel path overrides are shown only to admins | UT |
| AC-224 | R-001..R-067, X-001..X-012 | **Route manifest.** `tools/dump_routes.py` (new, read-only, imports `server`; **forces `SENTINEL_DATA` to a scratch directory it creates and removes, and refuses to run if that would resolve to `ROOT/data`**, so it can never touch real settings or `auth.db`; R15) writes `mac/SentinelCore/Tests/Fixtures/routes.json` (secret **unset**: method, path, gate role from `required_role` for all 67 routes plus the 2 WebSockets) and `routes_secret.json` (secret set: those plus exactly one more, `GET /api/app/hello`, public and marked conditional); a Swift test asserts: every route the app calls (the `Endpoint` enum) is in the manifest with the same method and role; every manifest route is either an `Endpoint` case or on the list of routes the app does not call (`/login`, `/pair` page routes R-001, R-002, `/api/timeline/calibration` R-014, `pair/start` R-050, `pair/poll` R-051), and `GET /api/app/hello` is covered by `HandshakeEndpoint` (used only by `VerifiedConnection`); the fixtures are regenerated in CI and the diff must be empty; running the dump leaves the real `data/` byte-identical (test compares a listing before/after when a `data/` exists) | UT (Python + Swift) |
| AC-225 | C-001..C-012, S-010, S-011 | **Channel identifiers.** `ChannelMap` translates only through the current `settings.channels`: events/coverage/bookmark-GET/CSV by number; bookmark POST, export POST, playback WS, `chan0_*` by our id; the response numbers of POST bookmarks are mapped back; a test with channels `[{id:"x9",channel:3},{id:"c3",channel:7}]` proves nothing is derived from `"c"+n`; duplicate numbers (server allows them) map events to the first match (C-011); thumbnails use the first configured channel with that number | UT |
| AC-226 | F-141, R-053..R-058, P-012, M-014 | Accounts table and actions with the server's strings: role change "Role changed", add "Added <username>", validation "Enter a username and a password of at least 10 characters", reset 2FA confirm, disable/enable toasts, delete confirm "They are signed out everywhere. Their bookmarks keep their name.", set password dialog "New password for <user>" (min 10, "They're signed out everywhere and use this from now on."); the last admin's demote/disable/delete are pre-disabled and, if forced, the 409 "That's the last admin: add another admin first" is shown | UT + UI |
| AC-227 | F-030..F-033, F-142, F-147, R-052, R-060..R-062, M-012 | **Pairing approval.** Code field normalises `abcd efgh`, `abcd-efgh`, `ABCDEFGH` to `ABCD-EFGH` and rejects characters outside `ABCDEFGHJKMNPQRSTUVWXYZ23456789`; name max 64; access cards Watch live (viewer, default) / Watch and review (operator); empty -> "Enter the code and a name for the device."; 404 shows "That code is wrong or has expired; get a new one on the TV"; success shows "<name> is paired — …" with "Back to Sentinel Eye" and "Pair another"; sign-in off shows the F-032 state with "Open Settings"; non-admin shows "Ask an admin"; devices list Rename/Remove with the confirm text; a code is valid for 600 s, max 5 outstanding per IP (backend, tests exist) | UT + UI |
| AC-228 | F-143, R-059, R-063, R-064, M-013, X-002 | Session management lists every session (user or device label, client, IP, last active, "remembered", "this device"), Sign out one (404 handled), Sign out all of a user (R-059, new use), "Sign out everywhere else" (R-049); revoked sessions disappear after refresh | UT + UI |
| AC-229 | F-144, F-145, R-065, R-066, S-037..S-042, P-007 | **Sign-in rules form, field by field.** (S-037) `require_2fa_admin` switch round-trips (default off) and enabling it shows the F-144 text; (S-041) `session_hours` accepts 1..720 and rejects 0 and 721 locally with the message, default 12; (S-042) `remember_days` accepts 1..365, rejects 0 and 366, default 30; (S-039) `bypass_role` offers only viewer and operator (a stub 422 for `admin` is shown verbatim); (S-038) `bypass_cidrs` is parsed one CIDR per line, blank lines ignored, an invalid line (`10.0.0.0/33`) names the line number, empty list means "everyone signs in", and the server's `warnings` (loopback overlap) are rendered in the warning colour; (S-040) `trusted_proxies` is parsed the same way, kept separate from `bypass_cidrs`, and a stub 422 is shown verbatim; one "Saved" toast on a single `PUT`; the body contains exactly the six keys of S-037..S-042. When LAN is on and `bypass_cidrs` is non-empty the SEC-f 6 warning shows | UT + UI |
| AC-230 | F-146, R-067, B-007 | Activity log shows the last 100 rows with When/Who/What/From; the label map includes the three added labels "Edited a bookmark" (`bookmark.update`), "Exported events as CSV" (`events.export_csv`), "Cancelled an export" (`export.cancel`) and a test asserts every action string emitted by `app/` (`grep -rn 'audit(' app`) has a label | UT |
| AC-231 | F-140, R-054, M-006, P-001 | "Turn on sign-in" with sign-in off: username default `admin`, password >= 10, matching confirmation ("The password needs at least 10 characters", "The passwords don't match"), confirm text "Turn on sign-in? Every device will need to sign in (or be paired). You'll stay signed in here as <user>."; the response cookie (remember true) is stored in the Keychain; the app's next `me` is `via:"session"`, `role:"admin"` and the header alone no longer grants anything (AC-010) | UT + IT |
| AC-232 | F-161, M-023, X-011, L-006, R-034 | 503 handling: bodies equal to `TZ_UNKNOWN` or `recorder_guard.MESSAGE` put the affected view into `time-unknown` or `recorder-locked` (not a generic error), retry every 5 s, and clear on success; `GET /api/timeline/tz` `ready:false` blocks Playback/Events/CSV/export actions; the cached `recorderUtcOffsetMinutes` (L-006) is stored with its fetch time and is **valid for display for at most 24 h**; **before the app labels evidence** (the range shown in the export sheet, the manifest's first-frame label, the CSV range, the "Recorder time, UTC+hh:mm" tag) it is **refreshed from `GET /api/timeline/tz`**; if the refresh fails the cached value is shown with "not confirmed" and evidence labels wait (waiting state) instead of using a stale or default offset; an offset older than 24 h is never used for evidence; it is never defaulted when absent (nil -> waiting state). Test with a virtual clock at 0 h, 23 h 59 m (display allowed, evidence label triggers a refresh), 24 h 01 m (display waits) and a refresh returning a changed offset (+05:30 -> +06:00: all labels change) | UT + UI |
| AC-233 | NA-015, B-010, Q-9 | **Reset sign-in (RA-09).** S2's "Forgot password? Reset sign-in…" first requires the macOS user to authenticate (`LAContext` policy `deviceOwnerAuthentication`; a test double proves the action never runs on failure or cancel), then stops the backend, runs the **canonical launch form** `python3.14 -I -B Resources/launch.py script app/auth.py list-users` against the data dir (with `SENTINEL_DATA`; a bare `-I -B Resources/app/auth.py` would fail on `from settings import DATA`, `auth.py:15`, so it is never used) to list accounts, and for the chosen user sends the new password (>= 10 characters, typed twice) **on stdin** to `launch.py script app/auth.py reset-password <user>` (the password never appears in argv, env or logs; the CLI's non-tty branch reads one line from stdin, `auth.py:909-910`, so the runner always supplies stdin as a pipe, never a terminal; the password is followed by one `\n` and contains no newline, which the validator rejects locally); optional "Turn off two-factor for this account" runs `disable-2fa`; the backend restarts and the app returns to S2. "Turn on sign-in" shows the Mac recovery sentence instead of `python app/auth.py ...` (B-010). **IT (real CLI, AC-128):** `tools/mac_it_reset_signin.py` runs exactly these argv lists with the bundled (or `.venv`) interpreter against a scratch data dir with two users and verifies `list-users` output, that a login with the new password succeeds and with the old fails, and that `ps` during the run shows no password | UT (fake runner, argv/stdin assertions) + IT (scratch data dir, real CLI) |
| AC-234 | L-016, M-008, M-011, D-09 | **Keychain class and failure behaviour (RT6).** (verify:) experiment in PLAN U-27, output shown: can an app signed with the self-signed, Team-ID-less identity add and read a generic-password item with `kSecUseDataProtectionKeychain = true`? **Fail-closed default until shown: the legacy file-based keychain** (`SecKeychainItem`/`SecItemAdd` without the data-protection flag) with an access object whose trusted application list is the app, i.e. bound to its designated requirement (`codesign -d -r-` output recorded; a re-signed binary with a different requirement cannot read the item without a prompt). Behaviour: a Keychain **read error or any read that takes more than 2 s** (a prompt nobody answers, a locked keychain) is treated as **signed out** (S2 shown, no hang: the read runs off the main actor with a 2 s deadline, the test injects a read that blocks for 3 s and sees S2 within 2.5 s); a **write** error shows "Couldn't save your sign-in on this Mac" and the session continues in memory only; the token is never written to any file as a fallback; deleting the item on sign-out works even when the keychain is locked (error ignored, in-memory cleared). Mutation target 100 % for the 2 s deadline and fallback branches | UT (fake Keychain with injected delay/error) + IT (real keychain, LO: `swift test --filter KeychainReal` on the developer's Mac) |
| AC-235 | M-038, L-016, F-043 | **Concealed, expiring pasteboard (RT10).** Copying a **recovery code**, the **TOTP secret/otpauth URI**, or a **password** writes the `NSPasteboard` item with the type `org.nspasteboard.ConcealedType` (and `org.nspasteboard.AutoGeneratedType` where applicable) and schedules a clear after **60 s** (only if `changeCount` still equals the value after our write, so the user's later copy is never wiped); the "Copied" toast text states "cleared in 60 s". Test with a fake pasteboard and a virtual clock: concealed type present; cleared at 60 s; not cleared when `changeCount` moved; cleared on quit. Also: the backup sheet's passphrase default is AC-117 | UT |

### 6.4 Live

| AC | Parity | Criterion | Verify |
|---|---|---|---|
| AC-301 | W-006, D-02 | **RTSP client.** Against a scripted fake RTSP server: DESCRIBE/SETUP (TCP interleaved)/PLAY of `rtsp://127.0.0.1:<port>/<id>_sub`; answers a 401 **Digest** challenge with the derived credentials (AC-012; the password never appears in the URL or logs) and **never answers a Basic challenge** (AC-022: zero credentials sent, "unsupported authentication"); runs `RtspPortIdentity` before every connect and reconnect; parses SDP for H.264/H.265 (`sprop` sets optional: in-band parameter sets handled); tolerates RTCP and keep-alives; teardown on cancel closes the socket. W-005 (the `/ws` MSE proxy) is not used by the app and stays covered by AC-014/AC-009 | UT + IT (rig) |
| AC-302 | W-006, M-020 | **Depacketizer.** Vectors for H.264 (single NAL, STAP-A, FU-A) and H.265 (single, AP, FU): output access units are byte-identical to the fixture; a sequence gap drops the access unit and waits for the next keyframe; a stream with only in-band parameter sets builds a format description | UT |
| AC-303 | F-053, M-019, M-020, S-022 | **Decode.** H.264 uses a hardware `VTDecompressionSession`; H.265 uses software by default (hardware only through the per-recorder toggle, default off); a hardware session that reports `n` decode errors in 2 s, or no output for 2 s while input flows, is recreated in software and the tile shows `wait` meanwhile (fake decoder drives it); `display.main_codec` default stays `h264` (server-converted) and the app never persists an HEVC flag. The fake-decoder fallback logic runs in CI. **LO:** hardware decode and the rig run of 16 tiles x 25 fps for 60 s, 0 dropped, 0 errors (`PY tools/mac_it_tile_soak.py --tiles 16 --seconds 60`; CI fallback: software decode, asserts 0 decode errors only). Real DVR H.265 behaviour: MR | UT (CI) + IT (LO) + MR |
| AC-304 | F-164, F-166, F-069 | **Tile status machine.** `status(now, lastMove, born)`: `live` when frames advanced within 6 s; `off` only when `now-lastMove > 6000 ms` **and** `now-born > 8000 ms`; otherwise `wait`; vectors at 5.999/6.001 s and 7.999/8.001 s. Reconnect: when not live and no frame for more than 12 s and not reconnected in the last 12 s -> reconnect (repeat every 12 s); a pending HD/SD switch with no picture after 30 s is dropped (keeps the current stream, toast "<camera>: the HD stream could not be started. Keeping the current stream."); reconnect immediately on `didWake`/app activation; go2rtc killed with 16 tiles: first tile back within 2 s and all within 4 s, back-off 0.25/0.5/1 s then 2 s (rig). The state-machine vectors run in CI on a virtual clock; the **wall-clock timings are LO** (`PY tools/mac_it_tile_soak.py --tiles 16 --seconds 60 --kill-go2rtc`, SPIKE-1 measured 1.9 s and 3.9 s; a hosted VM's timings are not evidence, so CI asserts only that every tile returns within 30 s) | UT (virtual clock, CI) + IT (LO) |
| AC-305 | F-165 | **Veil messages.** `ErrorBucket(error)`: none -> "Connecting…"; containing `codecs not matched`/`h265`/`hevc`/`hvc1` -> "This Mac can't play this camera's video format"; `timeout`/`timed out`/`unreachable`/`refused`/`no route`/`network` -> "Can't reach the camera — retrying"; `auth`/`401`/`unauthorized` -> "The recorder rejected the login"; else "Connecting…"; `off` shows "No signal — retrying" (tooltip: the raw error, else "The camera is not responding — retrying"); hidden when `live`; the HD/SD badge and "Loading HD…/SD…" | UT + SS |
| AC-306 | F-050, S-020, R-006 | **Layouts.** `LayoutMath` returns the exact tile rectangles for each of `1x1 2x2 3x2 3x3 4x3 4x4 1+5 1+7 2+8` for a 1600x900 container (golden file ported from `web/js/layouts.js` output); changing the layout calls `PUT /api/display` (operator+) and a viewer's change is local only; the saved default applies at launch | UT |
| AC-307 | F-051, S-024, K-001 | **Paging and auto-rotate, as a table (ported from `live.js:112,606-635`).** `pages = max(1, ceil(cameras / slots))`; vectors: 20 cameras on 3x3 (9 slots) = 3 pages, 9 cameras = 1, 0 cameras = 1. `goPage(p)` **wraps**: page 2 of 3 + Next -> page 0; page 0 + Previous -> page 2; any paging action resets the rotation timer. The indicator "page x of y" is shown only when `pages > 1`; a layout change goes to page 0; if the camera count shrinks the page is clamped to `pages - 1`. Auto-rotate: with `rotate_seconds` = 0 never rotates; a value 1..9 is normalised to 10 by the server (the app shows what the server returns); with 10 s on 3 pages the page advances at 10.0 s after the last paging action (virtual clock vector at 9.9 s no, 10.0 s yes); it **does not advance** (and the timer resets to now) while: auto-rotate is paused, Arrange mode is on, a Focus view is open, there is only one page, the window is hidden/occluded, or a popover or sheet is open. The next page's tiles are prewarmed `min(3.5 s, 0.6 x rotate_seconds)` before the switch (vectors for 10 s -> 3.5 s and 4 s -> 2.4 s). Left/Right keys page (when no text field focus, no sheet); rotation is a cut under Reduce Motion; keys `1`-`9` open the Nth tile of the **current page** (key `5` on the second page of a 9-slot layout opens the 14th camera, 0-based index 13) | UT (virtual clock) + UI |
| AC-308 | F-052, K-013, S-026 | Arrange mode (`E` or button): dragging tile A onto B swaps order, toast "Drag a camera onto another one to change the order." on entry, "Finish arranging (E or Esc)"; saves `display.order` (operator+); Esc leaves; viewers' arrangement is local | UI |
| AC-309 | F-053, S-021, K-002 | Quality: Auto (HD for Focus and large tiles, SD for small tiles — the threshold is the web's tile-size rule), Always SD, Always HD, per-tile toggle (`H`, not on the Overview); stream names `<id>_sub`, `<id>_main`, `<id>_main_h264`; failure toast per F-179 | UT + UI |
| AC-310 | F-054, S-023 | Fit/Fill toggle is per launch and starts from `display.fit` | UT |
| AC-311 | F-055, K-002 | Focus: click or `1`-`9` opens; header actions per S6; Left/Right previous/next camera; Esc: reset zoom first, then back to the wall, not while in native full screen | UI |
| AC-312 | F-056, K-012 | **Zoom/pan transform.** `ZoomTransform` clamps scale to [1, 8], keeps the point under the cursor fixed while zooming (wheel, trackpad magnify), drag pans within bounds, double-click toggles 1x/2x-to-fit, `+ - 0` keys, minimap rectangle; vectors from `web/js/zoom.js` behaviour | UT + UI |
| AC-313 | F-057, S-028, M-027 | Snapshot writes a JPEG with quality `display.snapshot_quality` through the save panel (default folder Downloads); with no frame: "No picture to save yet."; file is a valid JPEG of the displayed frame size | UT + UI |
| AC-314 | F-058, R-017, F-178 | Bookmark (`B`): dialog title (<=200), note (<=4000), severity info/warning/critical; POST with **our ids**; "Bookmark saved."; Overview: all enabled cameras, "Bookmark saved on every camera."; viewers: control absent and, if reached by key, "Your account can't add bookmarks"; failure "Could not save the bookmark" | UT + UI |
| AC-315 | F-059, K-003, W-001, F-180 | Instant replay: opens a playback socket starting 15 s ago at 1x (viewers allowed because the start is inside the 120 s window; the 30 s future tolerance is respected); Space, Home, Esc; errors "Instant replay: <message>" and "Instant replay unavailable: <reason>" (overlay removed); a viewer's `speed` messages are never sent (ignored by the server) | IT (fake WS) + UI |
| AC-316 | F-060, F-086, S-029, B-011, L-009, L-010 | **Picture adjustments.** `FilterParameters` table has the 8 built-in presets with the exact numbers from `enhance.js:221-253` (including `nightclarity`: brightness 0.1, contrast 1.08, gamma 1.3, shadowLift 0.3, denoise 0.45, whiteBalance 0.6, sharpen 0.12) plus Custom; the Core Image pipeline for each preset produces, on a fixed test image, output within a tolerance of the golden image; "Live filters active" badge when not Off; the starting-preset picker offers exactly the 7 server values (`off night haze sharpen wdr retinex rainsnow`) and `nightclarity` is never sent in a `PUT` (test intercepts bodies); group-open state and Custom persist (L-009, L-010) | UT + SS |
| AC-317 | F-061, F-062, R-011 | Badges: poll `GET /api/timeline/events` every 4 s for the last 20 s (operator+ only; never for viewers; bookmarks never badge); event toast "Motion at <camera>, just now" 1 per camera per minute and 1 per 15 s overall, only for events starting after Live opened; click opens that camera in Focus | UT (virtual clock) + UI |
| AC-318 | F-064, L-005 | Overview (channel zero): toolbar toggle persisted as `overviewOn`; shows `chan0_*` streams; off by default; absent when `channel_zero` is false | UT + UI |
| AC-319 | F-065, F-168, F-169, K-001 | **Auto-hide policy as vectors.** Full screen is macOS full screen (own Space). `AutoHide.delay(setting)` = `max(0.5, setting)` seconds: vectors 0.2 -> 0.5, 1.0 -> 1.0, 2.6 -> 2.6, 10.0 -> 10.0, absent -> 2.6. State table (virtual clock) for Focus, instant replay, expanded wall and expanded Playback: controls visible at t=0; with no input they hide at exactly `delay` (at `delay - 0.01` visible, at `delay` hidden); **any pointer motion, key press or VoiceOver focus change** shows them and restarts the timer; they **never hide** while Playback is paused, a sheet is open, the ROI box is active or the trim bar is active, and the timer restarts when that condition ends; in a plain (non-expanded) window nothing hides. Exit controls carry the accessibility labels "Exit expanded view", "Exit full screen", "Close instant replay". Esc: in the expanded view, not in native full screen and with no overlay above, it leaves the expanded view (one level); in native full screen the Esc event is left to the system; with an overlay (sheet, popover, replay) Esc closes only that overlay. Reduce Motion: show/hide is a cut (no animation object created, asserted through the `MotionPolicy` seam) | UT (delay fn, state table) + UI |
| AC-320 | F-067 | **Empty states, three scenarios from the stub backend.** (1) `admin` + settings `redacted`-style without a recorder (`connection.host` empty): title "No cameras yet", body "Add your recorder's address to start watching.", exactly two buttons, "Add recorder" (opens S17, asserted by the sheet's identifier) and "Open settings" (opens the Settings window on the Recorder pane); (2) `viewer` or `operator` with no recorder: title "No recorder yet", body "An admin needs to connect the recorder before the cameras show up here.", **zero buttons**; (3) recorder configured but every channel disabled: title "No cameras yet", body "Add or enable channels to start watching."; for `admin` one button "Manage channels" (opens Settings on the Channels pane), for others none. In every case no tile and no Retry control is on screen, and the strings equal the `live.js:120-143` strings (a test reads them from the web source into a fixture) | UI + SS |
| AC-321 | F-068, B-014, Q-17, R-004, R-007, R-008 | **Onboarding.** Steps and copy as F-068. On a fresh data dir (8 seeded placeholders `c1..c8`, "Camera n", empty paths) and a recorder reporting channels `{1:"Front", 2:"Yard", 9:"Gate"}`: result channels are `c1:"Front"`, `c2:"Yard"` (ids kept), a new channel 9 "Gate", placeholders `c3..c8` removed, `display.order` cleaned; a renamed or path-overridden channel `c4` is untouched even if the recorder lacks channel 4; discovery returning nothing keeps all placeholders and says so; the settings saved via `PUT /api/settings` pass the server validators; no secret in logs | UT + UI + MR |
| AC-322 | F-167, B-017 | Toolbar summary "N cameras · page x of y" (singular "1 camera"; page part only when pages > 1) refreshed every 15 s; no wall-clock is shown; any absolute time shown next to camera data is recorder time (AC-811) | UT |
| AC-323 | F-165, P-010, S-005 | **Non-admin tile messages (RT14).** For a viewer or operator (`me.role != admin`) the tile veil, its tooltip, the accessibility value and the Status/diagnostic strings show **only the bucketed text** of AC-305 ("Connecting…", "This Mac can't play this camera's video format", "Can't reach the camera — retrying", "The recorder rejected the login", "No signal — retrying" with the generic tooltip "The camera is not responding — retrying"); the raw error string is never shown to them. For an admin the raw error may appear in the tooltip but is passed through `ErrorRedactor`, which replaces every IPv4/IPv6 literal with `<address>`, every `user:pass@` or `user@` URL userinfo with `<credentials>@`, and any hostname equal to the configured recorder host with `<recorder>`. Table test: `"dial tcp 192.168.1.10:554: i/o timeout"`, `"rtsp://admin:hunter2@10.0.0.5:554/x 401"`, `"EHOSTUNREACH fe80::1%en0"`, `"auth failed for admin"` produce no digit-dotted address, no `hunter2`, no `admin:` and keep the bucket | UT |

### 6.5 Playback

| AC | Parity | Criterion | Verify |
|---|---|---|---|
| AC-401 | W-001, W-008, F-088, D-03 | **Client against the real handler (U-03).** `tools/mac_playback_fixture.py` starts the **real** `server.playback_ws` with `hikrelay.RtspClient` faked (pattern of `tools/test_playback_feed.py`), a scratch `SENTINEL_DATA` with calibration rows and the secret enabled; the Swift `PlaybackSocket` observes: not signed in -> accept + close 4401; role too low or limited -> 4403; bad start/speed -> 1008 "Invalid start time"/"Invalid speed"; recorder blocked -> `error` JSON then close; unknown channel / uncalibrated -> handshake refused (HTTP 403, no code) -> retry every 2 s up to 30 times then "can't open"; normal end -> close 1000 treated as feed ended; max message size >= 64 MiB; a hello (`p=ws`) precedes each upgrade on the same connection (U-92), then header and cookie are sent on the upgrade, no `Origin`; the pre-U-92 cases run through a plain `URLSession` (test transport only) | IT |
| AC-402 | W-002, W-003, W-004 | **Message codec (M100 for the frame parser).** Binary: byte 0 key flag, bytes 1-8 big-endian float64 epoch seconds, rest Annex-B; table of malformed frames (short, NaN time) rejected; JSON: `playing` (scale), `segment`, `feed` (`refused`), `queued`, `error`; unknown types ignored; outgoing `seek`, `speed`, `hold`, `resume` serialise exactly as `wcplayer.js`; `speed` is not sent for viewers | UT |
| AC-403 | F-075, W-001 | **Master clock (M100).** All 56 cases of `tools/test_masterclock.mjs` are exported by a script to `tools/vectors/masterclock.json` (new, derived from the Node test) and the Swift port produces the identical frame choice, pane status (`off/connecting/gap/starved/decoding/ok`), waiting/restart (>= 1 s buffered) and gap-jump results, same case names in the same order (`diff` of the two outputs is empty); `EPS` 2 ms, `GAP_S` 2 s; shown-only-if `t > newest + 1 µs` | UT |
| AC-404 | F-074, F-075, D-03 | **Feed plan.** Vectors from `feedPlan` with the deliberate change: bytes counted for hold are those **ahead of T** only; hold above 14 s ahead, resume below 9 s, boost below 4 s, steady 2x between 4 and 8 s, hold when ahead-bytes > 48 MB; `maxSpeedFor(panes)` = 16/panes snapped down to a nice speed (1 -> 16, 2 -> 8, 3 or 4 -> 4); a 4-pane 4x simulation with 4 Mbit/s feeds reaches effective speed within 2 % of 4.00x with 0 waiting ticks (the web rule gives 1.22x, kept as a negative test) | UT |
| AC-405 | F-073, F-083, F-071 | **Seek.** A new socket per seek that needs new footage; panes covering `T..T+1` are reused; a paused seek lands on the exact frame `<= T` once all panes are `ok` (10/10 on the fake); frames before `display_from` are pre-roll (derived `t < display_from`), decoded but not shown past T; `display_from < seekTarget - 1` moves the clock back; the 2 s `shownIndex` rule; frame step uses the focus pane's neighbour frame time (waits up to 3 s for a next frame) and re-opens just before when stepping back beyond the buffer; progress shown for seeks (up to 50 s of pre-roll) | UT + IT |
| AC-406 | F-083 | Time labels come from the server frame time and `time_source`; `anchor` (or `approx`) shows "≈" before the time and the tooltip/VoiceOver value "Approximate time — no clock calibration covers when this was recorded. The clock in the picture is the reference."; pre-roll frames are labelled with their true time; the app never computes a label from a nearest calibration (no calibration data is fetched, X-001) | UT |
| AC-407 | F-170, F-163, F-084, R-016 | **Pane veil and bar status as tables (port of `playback.js:917-941,980`).** `PaneVeil.key(paneState, clockWaiting)`: `starved` or `decoding` -> `buffering` if `clockWaiting` else `ok`; every other state keeps its own key. Veil text by key: `buffering` -> "Buffering — waiting for this camera's footage to reach the others"; `gap` -> "No recording at this moment"; `ok` -> veil hidden; for pane states `connecting`/`off` while the player is `connecting`, `queued` or `error` the veil is left to the player-state overlay (no veil of this table is shown). Vectors: (starved, waiting) buffering; (starved, not waiting) ok; (decoding, waiting) buffering; (gap, any) gap; (ok, any) hidden. `BarStatus(playing, clockWaiting, waitingCameras)`: not playing -> "paused" (even if the clock waits); playing and not waiting -> "playing"; playing and waiting with cameras `["Front","Camera 7"]` -> `Buffering Front, Camera 7` (joined by `, `; a camera with no name uses `Camera <channel>`); waiting with an empty list -> `Buffering…`. Pane `queued` shows "waiting for a recorder session"; the pool pill text "The recorder's shared playback-session budget is full" appears iff `GET /api/playback/pool` reports full (stub both ways) | UT + UI + SS |
| AC-408 | F-070, F-071, C-006 | Up to 4 cameras chosen from chips in `display.order`, 5th refused with an explanation; default start 180 s before now; deep link `playback/<id>/<epoch>` starts there; no enabled cameras -> "No cameras — Enable a channel in Settings first." with "Open settings"; sockets use **our ids** of enabled channels only | UT + UI |
| AC-409 | F-072, R-010, C-002, M-042 | Day stepper and date/time picker work in **recorder-local** time using the recorder offset; coverage dots from `GET /api/timeline/coverage?channel=<number>&from_day&to_day`; 422 handled; DST-transition days and a Mac zone different from the recorder's (UTC+05:30 vs Mac UTC-08:00 fixtures) produce the right instants; time-unknown -> waiting state | UT |
| AC-410 | F-073, F-074, K-004, K-005, B-001 | Transport: play/pause, frame -/+, -/+10 s, previous/next event, Jump to now; speeds `0.125..16` greyed above the budget with toast "Playing at N× — the recorder can't go faster with N cameras."; `Shift+Digit1..6` are matched by **key code** (18,19,20,21,23,22) so they work on US, UK, German and French layouts (table test of key code -> action) with -5/-10/-30 s and +5/+10/+30 s | UT + UI |
| AC-411 | F-076, K-006, K-014, B-018 | **Timeline geometry as vectors (port of `timeline.js:195-280`).** (1) `x(t)` and `t(x)` are inverse for a 1000 pt track over a 3600 s span: `x(start)=0`, `x(start+1800)=500`, `t(250)=start+900`, round trip within 1 ms. (2) Zoom anchored at the cursor: zooming by `1.8` (in) or `1/1.8` (out) with the cursor at x=250 keeps `t(250)` unchanged within 1 ms and the new span is `span/1.8` (3600 -> 2000.0 s) or `span x 1.8` (any limit the web applies is copied from `timeline.js` with its source line). (3) Arrow step `max(1, round(span/100))` s, `x10` with Shift, `±span/2` for PageUp/PageDown: span 3600 -> 36 s (Shift 360), span 40 -> 1 s, span 49.9 -> 1 s, span 50 -> 1 s, span 150 -> 2 s, span 250 -> 3 s (round half up as `Math.round`). (4) Coverage and the five event lanes lay out into rectangles whose x-ranges equal the clipped `[start_utc, end_utc]` of fixture spans (a span entirely outside the view produces no rectangle; a span crossing the edge is clipped). (5) Keys: `+`/`=` zoom in, `-`/`_` zoom out; `Home`/`End` are **unbound** (no action, B-018). (6) Debounce: a burst of 10 arrow presses 50 ms apart sends **one** seek, after the keys pause for the interval the unit copies from the web handler (the unit records the constant and its source line in the report); a single press sends one. (7) Reduce Motion: zoom and pan are applied without an animation (asserted through `MotionPolicy`). (8) The legend lists the five lanes with the colour tokens of section 4.0 | UT + UI + SS |
| AC-412 | F-077, L-011 | **Skip empty.** Port of `eventspans.js`: all vectors of `tools/test_eventspans.mjs` exported to `tools/vectors/eventspans.json` pass; toasts "Skipped <len> with no events." (at most once per 6 s), the two "straight through" messages, on/off toasts; 8 s grace after a deliberate seek; persisted as `skipEmpty` | UT |
| AC-413 | F-078 | Previous/next event seeks a few seconds before the nearest event using `order=asc` for the forward look; toasts "No earlier events on the selected cameras.", "No later events on the selected cameras.", "No later recorded events yet.", failure "Couldn't look up events"; jump confirmation "<Kind> · <camera> · hh:mm:ss" | UT + UI |
| AC-414 | F-079, F-094, P-009, B-006, R-018..R-020 | Bookmarks list (L): edit title/note/severity (PATCH), delete with confirm; Edit/Delete offered only when allowed (admin, or session user whose id equals `author_user_id`; the app fetches `GET /api/bookmarks` data to know); a 403 text "Only whoever made this bookmark, or an admin, can change it" and a 404 "Unknown bookmark" are shown verbatim; toasts "Bookmark updated.", "Bookmark deleted.", failures per F-173 | UT + UI |
| AC-415 | F-080, F-081, B-015, K-007, K-015, R-021 | **Export clip UI.** Trim handles snap to whole seconds, arrows nudge 1 s, exact start/end fields; > 2 h disables Export with "Up to 2 hours per export"; packages Signed (default) / Plain; the **keyframe note** appears beside the Start handle and in the finished state with the first-frame time read from the signed manifest when the package is signed; multi-clip list with "Add to clips" ("Added to clips (N pending)."), Clear all, per-row remove, "Export all (N)"; cancel releases the job (`DELETE`); request body uses our ids; 422/429/503 messages verbatim; status text "Export continues in the background — it downloads when ready." | UT + UI + MR |
| AC-416 | F-085, R-015 | Retention: footage within 3 days of roll-off shows a dismissible warning (per launch); Export shows "The start of this range has already been overwritten by the recorder." / "The recorder will overwrite this footage …"; unknown retention (null) shows nothing | UT |
| AC-417 | W-004, M-020 | Playback decode: H.264 and H.265 Annex-B to AVCC/HVCC conversion (parameter sets from keyframes, start codes stripped, 4-byte lengths, AUDs dropped); a keyframe with new parameter sets rebuilds the session; decoded frames capped at 48 per pane with an 8-frame step-back window. The conversion and cap logic are UT in CI. **LO:** hardware 4 x H.265 1080p at 4x within the spike's CPU envelope (< 100 % of a core; SPIKE-2: 71 %) and the software fallback, and RSS < 600 MB in a 4x run (`PY tools/mac_it_playback_soak.py --hw --speed 4`); a hosted VM has no VideoToolbox decode and its CPU numbers are not evidence, so CI runs the same harness with the software decoder and asserts only frame choice and the 48/8 caps | UT (CI) + IT (LO) |
| AC-418 | F-082 | The Enhance button is enabled only when paused and a decoded frame exists ("No decoded frame available to enhance yet." otherwise) and sends the focus pane's frame (1..11 selected frames, base64 PNG) with the optional ROI | UT + UI |
| AC-419 | F-075, D-03 | Receive loop never blocks: a 4 x 4 Mbit/s fake feed with the main queue stalled for 3 s loses no frame; decode and store run off the main queue; presentation is driven by a display link (60 Hz tick, frame choice recomputed per tick). The 0-lost-frames result with a stalled main queue is deterministic and runs in CI with a fake decoder; **LO:** the same with real decoders and the display link at 60 Hz (`PY tools/mac_it_playback_soak.py --stall-main 3`), since a VM's display link and scheduling do not represent real timing | IT (CI, fake decoder) + IT (LO) |
| AC-420 | F-168, F-169 | Playback expanded view auto-hide policy as AC-319; controls stay while paused | UT + UI |
| AC-421 | F-086 | Picture adjustments apply to all panes; per-pane "Enlarge"; Fit toggle; Full screen | UI |

### 6.6 Events, bell, exports

| AC | Parity | Criterion | Verify |
|---|---|---|---|
| AC-501 | F-090, C-001 | Filters: cameras (>= 1 stays on, "Select all"), kinds as chips (`line` also queries `intrusion`; >= 1 on), presets Today (recorder-local midnight), 24h (default), 7d, Custom with "The end has to be after the start." and "Show events"; query uses recorder channel **numbers** and `start_utc`/`end_utc` | UT |
| AC-502 | F-091, R-011 | Paging: 200 per page newest first, `before=<start_utc>,<id>` keyset (rows with equal `start_utc` neither skipped nor duplicated: fixture with 450 rows sharing 3 timestamps), "Load more" and infinite scroll, footer "N shown · that's all" or "M of N loaded match"; the response is decoded as a bare array; look-ahead uses `order=asc` | UT |
| AC-503 | F-092, F-162, X-005, L-008, R-013 | **Cards, thumbnails and date labels as vectors.** (1) With 10 visible cards and a stub thumbnail endpoint that delays each answer, the **peak** number of in-flight thumbnail requests is exactly 2 and all 10 complete; a 404/500 thumbnail marks that card `failed` (placeholder, no retry loop) and produces **zero toasts**. (2) "Show thumbnails" persists as UserDefaults `eventsShowThumbnails` and, when off, zero thumbnail requests are made. (3) Date label function `EventWhen(startUtc, now, recorderOffset)` with recorder offset +05:30 and `now` = 2026-12-17 12:00:00 recorder-local: event at 2026-12-17 09:05:03 -> `Today · 09:05:03`; 2026-12-16 23:50:28 -> `Yesterday · 23:50:28`; 2026-10-01 14:00:00 -> `Oct 1 · 14:00:00`; a Mac zone of -08:00 gives identical strings (the Mac zone is never used); events across the recorder's midnight use the recorder's midnight (23:59:59 vs 00:00:00 on the same UTC hour). Formats other than these three are copied from `events.js:306-364` into the fixture by the unit. (4) Roll-off tag: shown when the event's start is earlier than that camera's oldest recording from `GET /api/timeline/retention` (text "Footage overwritten", or "Overwritten <phrase>" where `<phrase>` and its thresholds are copied from `events.js` into the fixture); not shown when the retention value is null or the event is newer | UT + UI + SS |
| AC-504 | F-093, K-008 | Search filters loaded rows (all words must match camera, kind, bookmark title/note/author, time); `/` and Cmd-F focus it; Esc clears; "No matches — Nothing loaded matches “<text>”." | UT + UI |
| AC-505 | F-094, F-097, F-098 | **Row actions and states.** (1) "Open in Playback" opens `playback/<our channel id>/<epoch>` with `epoch = event.start_utc - 3` exactly (event at 1 700 000 100 -> 1 700 000 097); for an event whose channel number matches no **enabled** camera the action is disabled and its tooltip/VoiceOver value is "This camera is not enabled". (2) "Delete" is offered iff the account is admin **or** `user.id == author_user_id` of the bookmark (table of 4: admin/other author -> yes, operator/own -> yes, operator/other -> no, viewer -> no, and non-bookmark events never show it); confirm text exactly "Delete bookmark? This removes the bookmark and its marker from the timeline. This can't be undone."; 403 and 404 texts as AC-414. (3) Empty states: no results -> title "No events", body "Nothing in this range for these cameras and types. Try a wider range, or turn more of them on."; search matching nothing -> title "No matches", body `Nothing loaded matches “<text>”.`; while loading "Searching…". (4) **Narrow window:** below `EventsLayout.narrowWidth` (the web's breakpoint value from `events.js:144-196`, recorded with its source line by the unit) the filters move into an inspector sheet behind a "Filters" button whose badge shows the count of non-default filters (cameras not all selected + kinds not all selected + range not 24 h); at exactly the threshold and above they stay in the sidebar (test at width = threshold - 1 and = threshold) | UT + UI + SS |
| AC-506 | F-095, Q-6, X-006 | Preview plays the event span padded 2 s (instants 4 s either side) with Restart, "Open in playback", status texts; "Download clip" creates a **plain** export (labelled "Unsigned clip"), a second click cancels ("Export cancelled."), result saved via the save panel | UI + MR |
| AC-507 | F-096, R-012, X-004 | CSV: toast "Exporting events as CSV — the download starts in a moment."; 503 -> "The recorder's clock isn't known yet — try again shortly."; the downloaded file equals the server stream (byte count and first line) and is saved through a save panel; formula-injection guard is the server's (test with a fixture row beginning `=`) | IT + UI |
| AC-510 | F-110, F-111, L-004, R-011 | Bell (operator+): 6 newest events from the last 24 h with "just now / N minutes ago", each opens Playback at the event start, "See all in Events", empty "Nothing in the last 24 hours."; the dot lights for events newer than `bellSeen` (per account id) and clears on open; absent for viewers (no request to the events API is ever made for a viewer) | UT + UI |
| AC-511 | F-100, F-101, F-102, F-182, R-022, R-024..R-026, X-006 | Exports tray: button hidden while the server lists no jobs, badge = in-progress count; rows newest first with camera names, recorder-time range, operator, state, progress; Download only when done and unexpired; Cancel when queued/running (404 and 409 "That export has already finished (<state>)" handled); polling 2 s while active else 30 s, none while the window is hidden; toasts "Export ready — <what>" (click downloads) and "Export failed — <what>"; footer "Exports run one at a time and are kept for 2 hours." | UT (`exportjobs` wording vectors from `tools/test_exportjobs.mjs`) + UI |
| AC-512 | F-103, R-023 | Signing key shown as the SHA-256 fingerprint in groups of 4 with Copy ("Copied"), in Settings > Status (admin) or This device (operator) | UT + UI |
| AC-513 | F-104, F-081, R-021 | **Export integrity (M100 on the backend side).** A signed package downloaded by the app is **byte-identical** (SHA-256) to `GET /api/export/{id}/download`; `verify.html` and `tools/test_export.py` verification pass on it; the manifest format is unchanged (golden manifest keys); streams are copied, never re-encoded (`ffprobe` codec of the clip equals the source); with the bundled ffmpeg and Python `tools/test_export.py` passes 12/12 | IT |
| AC-514 | M-027, M-040, M-041 | Save panel defaults to Downloads with the server-suggested name; "Show in Finder" enabled only after saving and while the file exists (else "Save it first" / "The file was moved or deleted"), via `activateFileViewerSelecting`, never revealing the internal `exports/` dir; dragging a finished, unexpired row yields a file whose SHA-256 equals the Download-button file and a signed package still verifies; running/expired rows are not draggable | UI + MR |
| AC-515 | M-037, F-110 | Dock badge = number of events newer than `bellSeen`, capped "99+", cleared when the bell opens, operator+ only, switch `showDockBadge` (default on); Dock menu items Live, Playback, Events, Settings, New Window with Playback/Events disabled for viewers | UT + UI |

### 6.7 Settings

| AC | Parity | Criterion | Verify |
|---|---|---|---|
| AC-601 | F-120, F-129, P-004, P-005 | Settings sidebar for admin: Recorder connection, Cameras & channels, Display & layout, Channel-zero overview, Enhancement, Status, Security & sign-in, This Mac, Account; for others: This device, This Mac, Account (only the signing key for operators); non-admin panes are never loaded (no request to admin routes) | UT + UI |
| AC-602 | F-121, F-122, S-001..S-004, S-006, S-009, S-011, S-012, S-014, S-015, S-017..S-019 | **Validation.** `SettingsValidator` returns, for each input in a table covering **every** message of F-122 (host empty / bad `HOST_RE`; ports 0, 65536, "x"; username empty; password blank with `has_password` false vs true; encryption on with blank code and none stored; code of 17 UTF-8 bytes; channel-zero path without `/`; per channel number 0/1000/duplicate (later row flagged), name 41 chars, fps 0.4/120.1/"auto"/"x", paths without `/` or with spaces/control chars), exactly the message text; the name field stops accepting characters at 40; Save is blocked while any error exists; saving PUTs the whole settings; toasts "Settings saved." / "Settings saved. Streams are restarting…" | UT |
| AC-603 | F-123, R-004, R-007, S-005, S-007, S-035, S-036, M-008 | Connection pane: password and code fields show "•••••••• saved — type to replace" from `has_password`/`has_key`; a blank value on save keeps the stored one; values are never logged or written by the app; Test connection with channel and SD/HD choice ("Not tested yet this session") shows codec, size, fps, encrypted; 422 "Enter the recorder's IP address first" shown; lockout banner with "Try again"; contacts only the rig in tests | UT + UI + MR |
| AC-604 | F-124, S-010..S-019, R-008, B-012, C-004 | Channels pane: table with enabled, number, name (40 max), SD/HD fps, move up/down, Test, remove; advanced paths; "Picture shape" `auto/16:9/4:3/native`; Detect channels ("Found N channel(s)", "Add N missing", "Use the recorder's names for N existing channels", "No channels responded. Check the connection settings first."); "Use measured fps"; empty "No channels yet — add one, or detect them from the recorder."; new ids are generated like the web (`c` + 6 hex) and never derived from numbers | UT + UI |
| AC-605 | F-125, S-020..S-028, S-024 | Display pane: theme, Fit/Fill, layout, auto-rotate (Off, 10, 15, 30, 60 s), quality, codec, "Hide controls after" slider 1..10 s, "Snapshot quality" slider 0.5..1; TV rows absent; every value round-trips through `PUT /api/display`; out-of-range values are impossible to enter | UT |
| AC-606 | F-126, S-008, S-009 | Channel-zero pane: switch, path (blank = `/Streaming/Channels/1`), "Test channel-zero" | UT + UI |
| AC-607 | F-127, F-171, S-029..S-034, B-011 | Enhancement pane: starting preset (7 values), mode (`auto face plate general`), fidelity 0..1 (0.5 recommended), upscaler/face/plate pickers from `GET /api/enhance/models`; model rows show Ready / Downloading N% / Not installed with reason / Download (admin only; size shown); card text "Couldn't check the models." on failure; re-check up to 60 s after a download starts | UT + UI |
| AC-608 | F-128, F-069, R-009 | Status pane polls every 3 s while visible: recorder rows (clock `UTC±hh:mm`, live events, history, index, oldest recording, clean-up, per-camera calibration Accurate/Approximate/Failed/Not measured yet), Video engine (running / "not responding", per-stream table, viewers); "Not set up — Add the recorder in Recorder connection first." | UT + UI |
| AC-609 | F-129 | This device pane: shortcuts and (operator) signing key only | UI |
| AC-610 | R-005, F-063 | Lockout flow on the rig: induce a 401 from the rig recorder, the breaker trips (`recorder_auth_failed.json`), the banner appears for all roles with role-appropriate text, **the app issues zero recorder logins of its own**, "Try again" (admin) clears and re-logs once; saving a changed connection clears it. Mutation target 100 % for any app-side code that decides blocked/clear (`RecorderHealth`); the 401-then-lock behaviour of the connection pane is AC-612 | UT (M100) + IT |
| AC-611 | S-001..S-042 | **Settings contract.** `tools/dump_settings_schema.py` writes `mac/SentinelCore/Tests/Fixtures/settings_schema.json` (field names, types, ranges, defaults from the pydantic models and `auth.CONFIG_DEFAULTS`); Swift `Codable` models decode `settings.json` fixtures (full, redacted, 8-placeholder seed) and re-encode keys identically; a test fails when the schema fixture and the Swift models disagree on any of the 42 rows | UT |
| AC-612 | R-004, R-007, R-005, F-123, F-124, M-009 | **One rejection locks the Test/Discover controls (RT18).** Against a stub whose `POST /api/test` (and `/api/discover`) answers a recorder-credential rejection (401-class `detail`, or the lockout message `recorder_guard.MESSAGE`): after the **first** rejection every control that contacts the recorder (Test connection, per-channel Test, Detect channels, Test channel-zero, onboarding Test, "Use measured fps") is **disabled** with the reason "The recorder rejected the login. Fix the password or code, then test again." until a credential field (host, username, password, verification code, encryption flag) is **edited**; the stub's request counter shows exactly **one** `/api/test` and zero `/api/discover` after the user clicks Test, then double-clicks it, presses Return in the field, and triggers the keyboard shortcut; editing a field re-enables the controls and allows exactly one further request. The same state applies when `/api/status` reports `recorder_auth_failed` (controls disabled, "Try again" for admins is the only recorder-contacting action). The state machine is separate from the view (`ConnectionPane`), 100 % mutation target on its transitions | UT (M100) + UI |

### 6.8 AI enhancer

| AC | Parity | Criterion | Verify |
|---|---|---|---|
| AC-701 | F-082, F-151, K-011, K-016, L-012, R-027, R-030..R-033, X-007 | Popup: frames 1..11 (413 over 25 MB handled), ROI box (move, rotate `[` `]`, Enter reads text), mode, fidelity, upscaler/face; poll job; show original and enhanced side by side with a splitter (Left/Right 5 %); "Save result" writes `frame_ENHANCED_<job>.png`, "Save the original frame" writes the source PNG; OCR with plate-only choice persisted as `ocrPlateOnly`; 503 "Reading text isn't available on this server (missing: X)…" shown inline | UT + UI |
| AC-702 | F-152, F-171, R-028, R-029, E-010, S-032..S-034, D-11 | Degradation: with no enhancer dependencies the model list shows "Not installed" with the backend's reason and Enhance answers with the 503 message; Download is visible to admins only (operator gets 403 shown); the on-demand installer (section 9.3, D-11 (a), decided) is offered; `SSL_CERT_FILE` points at the bundled certifi file only when the enhancer is installed | UT + UI |
| AC-703 | F-150 | **Provenance (non-negotiable).** A UI test asserts that any visible enhanced image carries the label text "ENHANCED — reconstructed detail, not the original recording. An investigative lead, not evidence." in the same view, cannot be dismissed while the result is shown, that the original is shown beside it and that the original's save action is enabled whenever the result's is; a snapshot test of the saved PNG name contains `ENHANCED` | UI + SS |
| AC-704 | E-010, F-152, D-11 | **Enhancer installer safety (D-11 (a), decided 2026-12-17; RT13).** The wheel manifest (name, URL, SHA-256, size per wheel) is **embedded in the signed app bundle** (`Resources/enhancer-manifest.json`, covered by the code signature; a test shows an edited manifest breaks `codesign --verify`) and nothing in `<data>` can replace it. Tests with a local fake wheel server: (a) a wheel whose bytes differ from the manifest hash -> aborted, nothing extracted, nothing installed; (b) a wheel not named in the manifest -> refused; (c) a wheel whose top-level module is not in the allow-list (e.g. `torch`, `numpy`, `basicsr`, `facexlib`, `gfpgan`, `realesrgan` and the exact names recorded in the manifest) -> rejected; (d) a wheel containing `sitecustomize.py`, `usercustomize.py` or **any** `*.pth` file at any depth -> rejected **before** install, with the file named; (e) a zip with `..`, absolute paths or symlinks -> rejected; (f) **no time-of-check/time-of-use gap**: each wheel is downloaded once into a private `0700` directory, hashed there, and installed from that same directory with `pip install --no-index --find-links <dir> --require-hashes --no-deps --target <data>/enhancer-site` (constraint file = `requirements.txt`); a test replaces the file between the hash check and the install and pip fails the hash; no second download happens (server request count = 1 per wheel); (g) free space >= 2 GiB is checked first; (h) the install is offered only to admins and only after the user clicks Install (AC-114 allows the pinned host for that moment only). The enhancer site dir goes **after** the bundle's `site-packages` on `sys.path`. Hash and rejection logic: mutation target 100 % | UT + IT (local fake server) |

### 6.9 Mac-only behaviour

| AC | Parity | Criterion | Verify |
|---|---|---|---|
| AC-801 | K-019, K-020, K-001..K-004, K-009, F-011 | **Menu tree equals a generated fixture.** `mac/build/gen_menus.py` generates `mac/SentinelEyeTests/Fixtures/menus.json` from the section 4.2 tables (menu title, item title, key equivalent, modifier mask, enabled-by-role flags); the UI test walks `NSApp.mainMenu` and asserts: (1) the top-level titles in order are Sentinel Eye, File, Edit (system standard Cut/Copy/Paste/Select All, needed by text fields; not listed in 4.2), View, Go, Camera, Playback, Window, Help; (2) every non-system item's title, key equivalent and modifiers equal the fixture row (a missing or extra item fails; the test prints the diff); (3) **no two items share a key equivalent + modifier mask**; (4) enabled state per stub scenario: with `viewer` the Playback menu items, Export Clip, Export Events as CSV and Bookmark Moment are disabled with the K-020 tooltip, with `operator` and `admin` they are enabled; with no window focused the Camera and Playback items are disabled; (5) key equivalents `Cmd-1/2/3/4` map to Live/Playback/Events/Account | UI |
| AC-802 | K-001..K-016, K-008, K-010 | `KeyBindingTable` maps key + context to action for every binding K-001..K-016 (single keys ignored when a text field has focus, a sheet is open or Cmd/Ctrl/Opt is held); table test with one row per binding | UT |
| AC-803 | M-029, L-018 | Display-awake: an `IOPMAssertion` `PreventUserIdleDisplaySleep` named "Sentinel Eye is showing cameras" exists (`pmset -g assertions`) only while Live has >= 1 `live` tile or Playback is `playing` **and** the window is key, visible and frontmost; released on pause, on Events/Settings/Account, on minimise/hide, on deactivation and on quit; switch off (`keepDisplayAwake`) releases it (default on); lifecycle table test with a fake provider | UT + UI |
| AC-804 | M-030, M-032, L-017 | "Full Screen on" lists all displays by name plus "This display"; choosing one moves the window and enters full screen on that display; remembered per window; absent display at launch opens on main; disabled with one display. The routing logic (fake screens) is UT in CI; the real-display behaviour is **LO**: `xcodebuild test -only-testing:SentinelEyeUITests/MultiDisplayTests` on a Mac with two displays (or a virtual display), output shown | UT (CI) + IT (LO) + MR |
| AC-805 | M-031 | New Window (Cmd-N) opens an independent window with its own route, layout, cameras and playhead; two Playback windows share the 4-session budget (the second shows queued with the pool pill); sign-in state, settings edits and the exports tray are shared. Multi-window logic is UI in CI; the two-display placement is **LO** (as AC-804) | UI (CI) + UI (LO) + MR |
| AC-806 | M-033, L-019 | Notifications: off by default; permission requested only on enabling; denied -> "Notifications are off for Sentinel Eye — open System Settings"; operator+ only; per-camera/per-kind filters (default: all cameras and kinds except Bookmark); throttle 1 per camera per minute, 1 per 15 s overall; title "<Kind> · <camera>", body recorder-local time; no thumbnail or footage; click opens Playback at the event start; posted from the 4 s polling with no network call; fake `UNUserNotificationCenter` | UT + UI + MR |
| AC-807 | M-034 | XCUITest walks every window and fails on any button, toggle, menu item or image with an empty accessibility label; tile and timeline values as in section 4.0; announcements posted for banners and toasts | UI + MR (VoiceOver walkthrough) |
| AC-808 | M-035, F-014 | **Appearance toggles, automated assertions plus a reviewed image set.** (1) **Reduce Transparency on:** a UI test walks Live, Playback, Events and Settings; every element whose accessibility identifier starts with `glass.` reports `opaqueFallback == true` and **none** is a translucent material (count of non-opaque `glass.*` = 0); off: at most the floating-chrome identifiers listed in section 4.0 are glass and **no** element over or around video is. (2) **Increase Contrast on:** for each text/background token pair in the token table the computed contrast ratio is >= 7:1 (normal text) and every border token resolves to width 1.5 pt with >= 3:1 against its surface; every status dot has an icon or text sibling (test enumerates `status.*` elements). (3) **Reduce Motion on:** `MotionPolicy.animation(for: id)` returns nil for every id in the transition table (page rotate, layout change, control auto-hide, zoom, timeline zoom, sheet presentation, toast, banner), and no `NSAnimationContext`/`withAnimation` call site exists outside `MotionPolicy` (grep test); progress spinners are exempt. (4) **Live reaction:** a fake `AccessibilityEnvironment` publishing each of the three changes updates the view model within 1 s with no relaunch (virtual clock). (5) **Image set (SS):** 24 images `docs/mac/screens/<screen>-<toggle>-<dark|light>.png` (4 screens x 3 toggles x 2 appearances, toggle on, synthetic footage, 1440x900), each non-blank (pixel standard deviation > 2 %), reviewed by eye; the automated assertions above are the criterion, the images are evidence | UT + UI + SS |
| AC-809 | M-036 | Launch at login uses `SMAppService.mainApp`; the switch reflects the real status when shown, reflects `requiresApproval`; off by default; fake service test; a login launch restores windows and starts the backend | UT + MR |
| AC-810 | M-037, L-020 | (merged into AC-515; kept for the preference key) `showDockBadge` default true | UT |
| AC-811 | M-042, L-006, F-167 | **Time presentation.** `TimeFormat` with recorder offset +05:30 and Mac zone -08:00: playhead, timeline header, event cards, bell, export range and Status clock show recorder time with the tag "Recorder time, UTC+05:30" and the VoiceOver/tooltip Mac-local equivalent; when the offsets are equal no tag; "Today"/"Yesterday"/presets use recorder-local midnight; unknown offset -> waiting state, never a default | UT (M100) + SS |
| AC-812 | L-004..L-006, L-008..L-012, L-014..L-020 | **Preference table as data.** `tools/vectors/preferences.json` (created by PLAN U-67 from the PARITY L rows, one entry per row with the row id: key, type, default, scope `global`/`account`/`window`/`memory`) is the single source; the Swift `PreferenceKeys` table must equal it (test fails on any missing, extra or renamed key). Fixed values this spec states: `showDockBadge` true (AC-515), `keepDisplayAwake` true (AC-803), `eventNotificationsOn` false (AC-806), `overviewOn` false (AC-318), `recorderUtcOffsetMinutes` absent (AC-232), `skipEmpty`, `eventsShowThumbnails`, `ocrPlateOnly`, group-open state, `customFilterPreset` take the default of their PARITY row. Tests on a fresh `UserDefaults(suiteName:)`: (1) every key reads its default; (2) a write reads back; (3) **account-scoped keys** (`bellSeen`, `eventNotificationsOn`, camera filter, kind filter) are stored as `<key>.<accountId>`: writing for account 1 is invisible to account 2; (4) L-014 (`recorderNotice` dismissal) and L-015 are **memory-only**: after setting them `dictionaryRepresentation()` contains neither; (5) after a full session against the stub backend (login, settings fetch, status poll) the dumped domain contains none of the seeded strings: the cookie value, the DVR password, the verification code, the app secret, either derived go2rtc password, `rtsp://`, `Authorization` | UT |
| AC-813 | M-027 | Snapshot, recovery codes, CSV, export package and enhancer PNGs go through `NSSavePanel` (default Downloads); Copy uses `NSPasteboard` | UI |
| AC-814 | M-026 | **Developer override, Debug only (RT16).** The code reading `SENTINEL_EYE_DEV_BACKEND_URL` is wrapped in `#if DEBUG`. Debug build: `http://127.0.0.1:8081` (environment only, loopback hosts only) makes the app skip the supervisor and talk to that backend with no secret (so it can use the rig or the stub); any non-loopback URL is ignored; unset, the supervisor path is used; every test target uses it. **Release build:** `xcodebuild -configuration Release build` then `strings <SentinelEye binary> \| grep -c SENTINEL_EYE_DEV_BACKEND_URL` prints `0`, and a Release-build UI smoke test launched with the variable set still starts its own backend and never contacts the given URL (a recording listener sees zero connections). Reason: an environment variable that makes the app send its session cookie to a different "backend" must not exist in a shipped binary | UT (Debug) + IT (Release `strings` and launch) |
| AC-815 | M-028 | A phone signs in through the LAN web UI while the app is signed in as a different user; neither session affects the other (sessions list shows both). Listed in `MANUAL_TEST.md` (PLAN U-76) with steps: enable LAN, sign in on the phone as user B, check Account > Signed in on in the app (two rows, "This device" on the app's), sign the phone out, the app stays signed in | MR |
| AC-816 | M-017 | "Keep running when the last window closes" (RA-12): default keeps the app and backend running in the Dock; the preference "Quit when the last window closes" quits and stops the backend (AC-105); notifications work only while running (stated in the preference text) | UT + UI |

### 6.10 Build, release and cross-cutting

| AC | Parity | Criterion | Verify |
|---|---|---|---|
| AC-901 | Q-1, D-15 | Toolchain: `xcodegen generate && xcodebuild -scheme SentinelEye -destination 'platform=macOS,arch=arm64' build test` and `swift test --package-path mac/SentinelCore` pass on the GitHub hosted macOS runner (label and Xcode version **verified by PLAN U-01** from the first run's `Runner Image`, `xcodebuild -version` and `swift --version` log lines; fallback label `macos-26`; nothing newer than the runner's toolchain may be used) and locally with Xcode 27.3; `SWIFT_VERSION=6.0`, `swift-tools-version: 6.0`, `MACOSX_DEPLOYMENT_TARGET=26.0`, `ARCHS=arm64`, strict concurrency complete, warnings as errors in CI; no use of APIs unavailable in the runner's SDK | IT (CI) |
| AC-902 | M-026 | `.github/workflows/ci.yml`: `git diff main` shows exactly **two changed lines** (the two `    branches: [main]` lines, under `push` and `pull_request`, each becoming `branches: [main, macapp, 'mac/**']`) and otherwise **only added lines** (the new `macos` job); `yaml.safe_load` of `main`'s file and the branch's file gives **equal** `jobs['syntax-check']` and `jobs['tests']`; a macOS job exists. (Rev 1 said "only added lines", which contradicted the two modified trigger lines.) Each later unit that edits `ci.yml` (U-20, U-80..U-83) shows the same property: its diff is added lines only | UT (workflow diff script, one-time command in the report) |
| AC-903 | F-104, R-001..R-067 | Every existing suite named in `AGENTS.md` and in `ci.yml` passes unchanged on the branch at each unit's merge; owned by PLAN U-01 (CI runs them) and re-shown in every unit report | IT (CI) |
| AC-904 | R-001..R-067, W-001, W-005 | **Exactly one conditional new route and no new WebSocket route.** `tools/dump_routes.py` (secret unset) equals `routes.json` (67 routes + 2 WebSockets: no new route at all); with the secret set it equals `routes_secret.json`, which differs by exactly `GET /api/app/hello` (public, conditional); `KNOWN_WS_ROUTES` in `tools/test_ws_routes.py` is unchanged and that test passes; no other `/api/` route or `PUBLIC` entry was added | UT |
| AC-905 | M-022, D-09 | **Build, sign, publish (dry run until the user's go-ahead).** `build/build-bundle.sh` from a clean checkout produces `SentinelEye.app` and a DMG; `hdiutil verify` is VALID; the SHA-256 is published on the release page **and committed in the repository in a signed tag or signed commit** (a tampered release page alone cannot change the expected hash); the ffmpeg source tarball's SHA-256 and **GPG signature** are verified on every build (a corrupted signature fails the build); signing uses the stable identity from the protected Environment (AC-912), never from the repo; **the README's first-open steps are the macOS 26 path: open the app once, then System Settings > Privacy & Security > Open Anyway**, and `grep -rniE 'com\.apple\.quarantine|xattr +-[a-z]' README.md mac/SentinelEye mac/build/dmg` finds **no** instruction (a CI check over the user-facing README, the app's strings and the DMG background sources; build scripts that legitimately clean extended attributes while building, and the `docs/mac/` planning documents that name the tool only to forbid it, are outside the checked set); **credentials (rev 3, user decision 2026-12-17):** the one credentials record is `~/Desktop/SentinelEye-release-credentials.md`, mode `0600` (the user accepts iCloud sync of it); it holds the identity name, the certificate leaf SHA-256 and SHA-1 fingerprints, the `.p12` password, the Sparkle key account (`sentineleye`), the GitHub secret and Environment names and recovery steps, and **never** the `.p12` itself or any private key. `sign.sh` (test with a temp HOME) writes the record only to exactly that path with mode 0600 (a wider mode, a different path or an existing file of another mode refuses), and **refuses to write any key material (`*.p12`, `*.pem`, `*.key`, the Sparkle private key export) under `~/Desktop`, `~/Documents`, `~/Library/Mobile Documents` or a path `brctl status` lists as iCloud** (by path prefix and `brctl status`, never by calling the forbidden `xattr` tool); the record is never committed, never printed, and a log grep of the dry run finds none of its contents. Creating the real identity, adding secrets, tagging and publishing happen **only after the user's explicit Phase 5 "approved"** | IT (CI, dry run) + MR |
| AC-906 | M-001, M-002, M-007 | **Clean-install smoke test (LO).** On a fresh local macOS user account (or the VM the user approves, STATUS checkpoint 10): `mac/build/smoke.sh` installs the DMG, first launch (< 15 s to the setup assistant), creates an admin, adds the rig recorder, shows 4 live tiles, quits, relaunches, uninstall steps leave no process, port or file outside the documented list. A hosted VM cannot stand in for it (no real Local Network prompt or VideoToolbox) | **LO** (`mac/build/smoke.sh`, output shown) + MR |
| AC-907 | M-003, M-017 | **Soak (LO):** 4 hours on the rig (16 tiles, 4 playback panes cycling, an export every 10 min, go2rtc killed hourly) ends with 0 orphan processes (**counted after the startup orphan sweep, AC-106, has run**: a descendant that left the guardian's process group is the sweep's job, section 1.1), RSS growth < 20 %, no fd growth, no log line containing a secret, **the DVR password or a derived go2rtc password**. CI runs only the 10-minute smoke of the harness | **LO** (`mac/build/soak.sh --hours 4`, report shown); CI: 10-minute harness smoke |
| AC-908 | all MR rows | `docs/mac/MANUAL_TEST.md` lists every MR item of this spec with steps and the expected observation, including D-02 H.265 on the real DVR, D-08 Local Network prompt, sleep/wake, VoiceOver, phone/TV, second-user `ps` | doc review |
| AC-909 | Q-1, D-01, X-009, M-010 | `git diff main -- web/` is empty; no source under `mac/` imports `WebKit` or `WKWebView`; the app never requests `/` or any `web/` file | UT (script) |
| AC-910 | M-015, D-05 | Licences complete (AC-125); with D-05 (a) (decided) the bundle contains no `libx264`/`libx265` (`find` and `strings` checks) and `av.codec.Codec("libx264","w")` raises; `tools/test_export.py` passes | IT |
| AC-911 | AGENTS.md "Always" | `README.md` and `docs/SPEC.md` mention the new env hooks, the Mac app, the hello route and the optional everyone-fixes in the same units that change them; **every hook unit lists `README.md` and `docs/SPEC.md` in its PLAN scope** (U-04, U-05, U-06, U-08, U-09, U-10, U-11, U-12, U-13, U-15, U-16, U-17, U-91, and the optional U-84..U-90) and any unit that adds a `.mjs` suite lists `.github/workflows/ci.yml` (U-20, U-80..U-83) | doc review |
| AC-912 | M-022, D-09 | **Signing only in a protected, tag-triggered job (RT11).** `tools/test_release_workflow.py` (pure Python, `yaml`) fails when: any job whose steps or `env` reference the `.p12` secret or the identity password has `pull_request`, `pull_request_target`, `workflow_run` or `push`-to-branch among the workflow's triggers (the workflow's `on:` must be tags and `workflow_dispatch` only); such a job lacks `environment:` naming a protected Environment; the secrets are declared at repository level instead of the Environment (the test cannot see the settings, so the README states the required Environment setup and the checkpoint question records it); any `uses:` is not pinned to a full commit SHA or an exact version tag; a downloaded tool has no checksum step; `permissions` is wider than `contents: read` outside the publish step; a step echoes a secret. A negative fixture workflow with the secret in a `pull_request` job must make the test fail. **Rev 3:** the Sparkle EdDSA private key (`sign_update` / `generate_appcast` input) is a `release`-Environment secret under the **same lint rules as the `.p12`** (never repository-level, never in a job with a branch or PR trigger, `environment:` required). **Where signing runs:** the `.p12` signs the app and DMG, and the EdDSA key signs the appcast, **both only inside the tag-triggered `release` job** on the runner; locally the key lives only in the login Keychain account `sentineleye`. The Environment `release` (required reviewer `dsameendra`) is created by PLAN U-73 through `gh api` **when the release is approved** (D-09, user-approved 2026-12-17); the negative fixture also covers the EdDSA secret | UT |
| AC-913 | D-09, M-022 | **Publishing the certificate's identity (RT11/RT12).** The README and the release-notes template contain the signing certificate's **leaf SHA-256 and SHA-1 fingerprints** and the commands `codesign -dvv /Applications/SentinelEye.app` and `codesign -d -r- /Applications/SentinelEye.app`, with the expected designated requirement; a test extracts the fingerprints from the dry-run signed app (`codesign -d --extract-certificates`, `openssl x509 -fingerprint`) and from the README and compares them; a release whose fingerprint differs from the README's fails the workflow's last step | UT + IT (CI, dry run) |

### 6.11 Updater (Sparkle, D-10; PLAN U-93)

Common inputs: the **exact feed** is `https://github.com/dsameendra/sentinel-eye/releases/latest/download/appcast.xml`. Tests never contact it: a Debug-only override (`#if DEBUG`, loopback hosts only, same pattern and Release `strings` check as AC-814) points Sparkle at a local fake appcast server that tests start. A Release build has no override.

| AC | Parity | Criterion | Verify |
|---|---|---|---|
| AC-920 | M-015, D-10 | **Configuration.** The built `Info.plist` has `SUFeedURL` equal to the exact feed above (string equality, no query string); `SUPublicEDKey` is present and equals the build variable's value, which must be a 44-character base64 string decoding to 32 bytes; **no literal public key appears in any committed file**; `SUEnableSystemProfiling` is `NO` (Sparkle's system profile is never sent); `SUEnableAutomaticChecks` is **absent** (so Sparkle's standard permission prompt decides); no `SUFeedURL` second feed; `SUAllowsAutomaticUpdates` is not forced on. The Sparkle package is pinned in `project.yml` to one **exact** version and revision recorded in D-17 (no range, no `branch`, no `upToNextMajor`) | UT (plist and `project.yml` assertions) |
| AC-921 | M-015, F-011, D-10 | **Menu item.** `Sentinel Eye > Check for Updates…` exists directly below About, is enabled whenever Sparkle's `canCheckForUpdates` is true and disabled while a check or install is running, and is available **for every role and while signed out** (updating is per Mac, not per account). Choosing it runs one check **now**, and that explicit action is itself the user's consent for that one request. Results are Sparkle's standard dialogs: "You're up to date", an update offer with release notes, or an error naming what failed (feed unreachable, signature invalid); About shows the version and build and the sentence "Updates are checked from this app's GitHub Releases." | UI (against the fake appcast server) |
| AC-922 | M-018, D-10 | **No check before consent.** With a fresh `defaults` domain for the app, launching it and leaving it for 60 s produces **zero requests to the feed host** (the fake server's counter and the AC-114 capture). Sparkle's **standard first-run permission prompt** is the only way automatic checks start: answering "Check Automatically" (or the equivalent in the pinned version) enables scheduled checks; answering "Don't Check" leaves them off and the 10-minute harness (Debug interval shortened by the test hook) sees **zero** scheduled requests; the answer is stored by Sparkle and the prompt does not return. **(verify:)** whether Sparkle shows the prompt on the first or the second launch; U-93 records it. **Fail-closed default:** no request is made until an answer or an explicit menu action, whichever launch the prompt appears on | UI + IT |
| AC-923 | D-10 | **EdDSA verification.** Against the fake appcast: (a) a correctly signed DMG enclosure is offered and installs; (b) the DMG with **one byte changed** after signing is rejected, nothing is installed and the running app is untouched; (c) an enclosure signed with a **different** EdDSA key is rejected; (d) an item with no `sparkle:edSignature` is rejected; (e) an appcast item whose `sparkle:version` is **not greater** than the running `CFBundleVersion` is not offered. Each rejection shows an error that names the cause and is logged without a secret | IT (local fake server) |
| AC-924 | D-10 | **Build number is monotonic.** `mac/build/make-appcast.sh` reads the **live** appcast (`curl` of the exact feed) and **fails** when the new `CFBundleVersion` is not strictly greater than the highest `sparkle:version` it lists (equal, lower, or non-integer all fail); a live-feed **404** is accepted only with the explicit flag `--first-release`; a network error, a malformed XML or a 5xx **fails** (never guesses). Test with a fake live appcast served locally (greater, equal, lower, 404 with and without the flag, 500, garbage) | UT (script) |
| AC-925 | D-09, D-10 | **Placeholder-key refusal.** `make-dmg.sh` and `make-appcast.sh` **fail** when `SUPublicEDKey` is unset, empty, not a 44-character base64 string of 32 bytes, or a documented placeholder, and fail when the EdDSA account is anything other than **`sentineleye`** (the key is dedicated and separate from the Downer and Earmark accounts). The private key is read only from the Keychain account `sentineleye` locally, or from the `release` Environment secret in CI (AC-912); it is never written to a file under the repository, `~/Desktop`, `~/Documents` or an iCloud path | UT (script, throw-away key) |
| AC-926 | D-09, D-10 | **One release carries all assets.** The release holds exactly `appcast.xml`, the DMG and `<dmg>.sha256`. In the appcast the enclosure URL is `https://github.com/dsameendra/sentinel-eye/releases/download/<tag>/<dmg>` for the **same tag**; `length` equals the DMG's byte size; `sparkle:version` equals `CFBundleVersion`; `sparkle:shortVersionString` equals `CFBundleShortVersionString`; `sparkle:minimumSystemVersion` is `26.0`; `<dmg>.sha256` equals `shasum -a 256` of the DMG and the README's published value (AC-905). Checked on the dry-run artifacts (nothing is uploaded before the user's Phase 5 "approved") | UT + IT (dry run) |
| AC-927 | M-008, M-038, M-039, D-10 | **An update keeps the user's data and grants.** Installing an update quits the app through the normal termination path (AC-105: the backend process group ends, no orphan, ports free); `~/Library/Application Support/SentinelEye` is byte-identical before and after (hash of the tree, excluding logs); the new app is signed with the **same identity** and designated requirement (so the Keychain item and Local Network grant still apply, `codesign -d -r-` equal); the relaunched app signs in without asking (**MR** for the Keychain and Local Network grant, `mac/build/smoke.sh` for the rest). Licences (AC-125) list Sparkle | IT (LO) + MR |

### 6.12 AirPlay to a TV (D-19; PLAN U-94 spike, U-95 implementation)

**Mechanism gate.** Whether content rendered through `AVSampleBufferDisplayLayer` / `AVSampleBufferVideoRenderer` can be routed through `AVRoutePickerView` and `AVSampleBufferRenderSynchronizer` to AirPlay on macOS 26 is **not known to the spec-writer (verify: U-94)**. **Fail-closed default (applies until U-94's output is shown):** presentation in **full screen on an AirPlay extended display** using M-030 "full screen on chosen display", and a toolbar button that opens the display / Screen Mirroring picker. Every AC below holds for either mechanism; where it names "the TV window" it means the window on the external display (fallback) or the routed renderer output (direct).

| AC | Parity | Criterion | Verify |
|---|---|---|---|
| AC-940 | M-043, M-044 | **Entry points.** A toolbar item labelled "AirPlay" (VoiceOver and tooltip) is present on Live (wall and Focus) and on Playback; the menu item `View > Send to TV (AirPlay)…` (AC-801 table) opens the same picker. On Events, Settings and Account the toolbar item is absent and the menu item is disabled with the tooltip "Open Live or Playback to send it to a TV". For a **viewer**, Playback and Events are already locked (AC-213), so the control cannot be reached there; Live works. The item is identical for operator and admin | UI |
| AC-941 | M-044 | **Route states** (pure state machine, fake route detector). Inputs: receivers found or none, user picks, connect result, receiver lost, user stops. States and the exact tooltip text: `noReceivers` ("No AirPlay TV found on this network"; the item is disabled with that reason), `available` ("Send to a TV"), `connecting` ("Connecting to <name>…"), `active` ("Showing on <name>"; the item shows an active tint plus a non-colour marker), `failed` ("Couldn't connect to <name>. <system reason>"). Every transition has a table row; `active` returns to `available` when the user stops, and to `failed` then `available` when the receiver is lost | UT |
| AC-942 | M-043 | **What the TV shows.** Casting **Live**: the current page of the current layout, the same tiles, order and statuses (AC-304 veils included) as on the Mac, filling the TV with no window chrome, toolbar or cursor; casting **Focus** shows the focused camera with the Mac's zoom and pan; casting **Playback** shows the panes of the current layout with the pane labels and the time label with the **recorder-time tag** (AC-811), and the transport stays on the Mac. Changing layout, page or camera on the Mac changes the TV within 1 s (UI with a fake external display; the real TV is **MR**). Pause on the Mac pauses the TV on the **same frame**; the master clock is the Mac's, so TV latency never alters frame choice (AC-403 vectors unchanged) | UI + MR |
| AC-943 | M-043 | **Provenance on the TV (AGENTS.md AI rule, AC-703).** An enhanced image cast to the TV carries the full ENHANCED label text of AC-703 in the same view and the original is shown beside it; the label cannot be hidden by the cast; a test inspects the external window's accessibility tree for the label text whenever an enhanced result is visible on the Mac | UI |
| AC-944 | M-043, P-001..P-013 | **Roles and secrets on the TV.** A tile veil on the TV shows the same bucket text a non-admin sees on the Mac (AC-305: no recorder address, no `user:pass@` URL); no credential, token or app secret is rendered or logged by the cast path; if the session ends (4401, 401, sign-out, role downgrade) the cast **stops within 2 s** and the TV shows only the neutral "Sentinel Eye" blank, never a stale picture of a view the user can no longer open | UI + UT |
| AC-945 | M-043, M-029, L-018 | **Lifecycle.** The display-awake assertion (AC-803) stays held while casting a view that shows live or playing video even if the Mac window is not frontmost; losing the receiver (TV off, network drop) returns the view to the Mac window within 3 s with the toast "The TV disconnected. Showing on this Mac." (kind bad) and no crash; the user can stop casting from the toolbar item and from the menu; Cmd-Q while casting follows AC-105 (backend group ended, no orphan); sleep/wake does not leave a dead cast window | UT (fake route) + UI + MR |
| AC-946 | M-043, M-044 | **Mechanism recorded (U-94).** `docs/mac/spikes/SPIKE-6-airplay.md` records with command output, on macOS 26: (1) whether sample-buffer output reaches an AirPlay receiver through `AVRoutePickerView` plus `AVSampleBufferRenderSynchronizer`; (2) whether an AirPlay extended display appears as an `NSScreen` that M-030 full screen can target; (3) whether either triggers the Local Network prompt (D-08) and whether `NSBonjourServices` is needed; (4) the added latency and whether HDCP or protected-content rules matter for synthetic footage; (5) whether any native Cast path exists (NA-016). U-95 implements the mechanism the document shows works, **or the fail-closed default** if (1) is NO | IT (LO) + doc |
| AC-947 | M-043, M-018 | **No new network exposure.** AirPlay discovery is the system's Bonjour on the LAN: the app adds **no** off-LAN request (the AC-114 capture during a fake-route cast shows no new host) and no AGENTS.md exception; no new entitlement beyond AC-123 unless U-94 names one with a failing run; the app still binds no new listener | IT |
| AC-948 | NA-016 | **No Cast control.** No Cast SDK or Cast button exists in `mac/` (grep of `project.yml`, `Package.swift`, sources); Chromecast devices keep using the web UI when LAN is on. Reopened only by AC-946 (5) | UT (script) |

---

## 7. Coverage: every PARITY row to its acceptance criteria

Mechanical rule: every row of `docs/mac/PARITY.md` has exactly one line below starting `| COV |`. The count of those lines must
equal the number of PARITY rows (**446** since 2026-12-17: 443 plus M-043, M-044, NA-016): `grep -c '^| COV |' docs/mac/SPEC.md` and
`grep -cE '^\| (F|R|X|W|S|P|K|L|M|NA|B|E|C|Q)-[0-9P]+ ' docs/mac/PARITY.md`. A row is either covered by at least one AC or is
on the N/A list (section 7.1) with a reason; there are no other states, so **uncovered = 0**. Q rows are decisions: Q-1..Q-4
(decided) cite the ACs that implement them, Q-5..Q-17 cite their recommended answer (section 10, `RA-nn`) and the AC that
tests it.

### 7.1 N/A list (not rebuilt natively; **approved by the user on 2026-12-17**, Q-9; Q-2 is a decided branch choice)

| Code | Reason | Rows |
|---|---|---|
| N-01 | TV mode / shared-screen mode is not rebuilt (a Mac has pointer and keyboard). **A TV is reached natively through AirPlay (M-043, M-044, AC-940..AC-947)**, plus full screen on a chosen display, Overview and display-awake. TVs without AirPlay keep using the web UI the backend serves | F-066, K-018, L-001, L-002, L-003, L-007, NA-012 |
| N-06 | **Chromecast / Google Cast.** No macOS Cast SDK exists (the user's reason, 2026-12-17); recorded N/A and reopened only if PLAN U-94 finds a native path. Chromecast devices can still open the LAN web UI | NA-016 |
| N-02 | The web sign-in page's "Pair this device" path: the Mac app is a **person** session with `remember:true`, never a paired device | F-022, F-023, F-025 |
| N-03 | Browser-only mechanisms replaced by native ones (PWA, service worker, shell revision, offline cache, iOS header, codec gating, MSE player, phone layouts, touch gestures, CSP/CSRF plumbing, web login pages, Fullscreen API, Docker/`run.sh`) | F-087, K-017, L-013, NA-001, NA-002, NA-003, NA-004, NA-005, NA-006, NA-007, NA-008, NA-009, NA-010, NA-011, NA-013, NA-014 |
| N-04 | Stale or unreachable web code and docs with no Mac behaviour (kept as notes) | B-004, B-005, B-019 |
| N-05 | Variables or decisions with no Mac behaviour (`SENTINEL_MODE`, `SENTINEL_GPU`; Q-2 is a branch decision) | E-014, E-015, Q-2 |

### 7.2 Coverage table

| Marker | Parity ID | Covered by |
|---|---|---|
| COV | F-001 | AC-213 |
| COV | F-002 | AC-213 |
| COV | F-003 | AC-213 |
| COV | F-004 | AC-214 |
| COV | F-005 | AC-215 |
| COV | F-006 | AC-213 |
| COV | F-007 | AC-212 |
| COV | F-008 | AC-202, AC-103, AC-108 |
| COV | F-009 | AC-202 |
| COV | F-010 | AC-206 |
| COV | F-011 | AC-216 |
| COV | F-012 | AC-218 |
| COV | F-013 | AC-219 |
| COV | F-014 | AC-220, AC-808 |
| COV | F-020 | AC-203 |
| COV | F-021 | AC-204 |
| COV | F-022 | N/A N-02 |
| COV | F-023 | N/A N-02 |
| COV | F-024 | AC-202 |
| COV | F-025 | N/A N-02 |
| COV | F-026 | AC-203 |
| COV | F-030 | AC-227 |
| COV | F-031 | AC-227 |
| COV | F-032 | AC-227 |
| COV | F-033 | AC-227 |
| COV | F-040 | AC-207 |
| COV | F-041 | AC-208 |
| COV | F-042 | AC-209 |
| COV | F-043 | AC-210 |
| COV | F-044 | AC-211 |
| COV | F-045 | AC-212, AC-205 |
| COV | F-050 | AC-306 |
| COV | F-051 | AC-307 |
| COV | F-052 | AC-308 |
| COV | F-053 | AC-303, AC-309, AC-124 |
| COV | F-054 | AC-310 |
| COV | F-055 | AC-311 |
| COV | F-056 | AC-312 |
| COV | F-057 | AC-313 |
| COV | F-058 | AC-314 |
| COV | F-059 | AC-315 |
| COV | F-060 | AC-316 |
| COV | F-061 | AC-317 |
| COV | F-062 | AC-317, AC-806 |
| COV | F-063 | AC-221, AC-610 |
| COV | F-064 | AC-318 |
| COV | F-065 | AC-319 |
| COV | F-066 | N/A N-01 |
| COV | F-067 | AC-320 |
| COV | F-068 | AC-321 |
| COV | F-069 | AC-221, AC-304, AC-608 |
| COV | F-164 | AC-304 |
| COV | F-165 | AC-305, AC-323 |
| COV | F-166 | AC-304 |
| COV | F-167 | AC-322, AC-811 |
| COV | F-168 | AC-319, AC-420 |
| COV | F-169 | AC-319 |
| COV | F-070 | AC-408 |
| COV | F-071 | AC-408, AC-405 |
| COV | F-072 | AC-409 |
| COV | F-073 | AC-410, AC-405 |
| COV | F-074 | AC-404, AC-410 |
| COV | F-075 | AC-403, AC-404, AC-419 |
| COV | F-076 | AC-411 |
| COV | F-077 | AC-412 |
| COV | F-078 | AC-413 |
| COV | F-079 | AC-414 |
| COV | F-080 | AC-415 |
| COV | F-081 | AC-415, AC-513 |
| COV | F-082 | AC-418, AC-701 |
| COV | F-083 | AC-406, AC-405 |
| COV | F-084 | AC-407 |
| COV | F-085 | AC-416 |
| COV | F-086 | AC-421, AC-316 |
| COV | F-087 | N/A N-03 |
| COV | F-088 | AC-401, AC-221 |
| COV | F-170 | AC-407 |
| COV | F-090 | AC-501 |
| COV | F-091 | AC-502 |
| COV | F-092 | AC-503 |
| COV | F-093 | AC-504 |
| COV | F-094 | AC-505, AC-414 |
| COV | F-095 | AC-506 |
| COV | F-096 | AC-507 |
| COV | F-097 | AC-505 |
| COV | F-098 | AC-505 |
| COV | F-100 | AC-511 |
| COV | F-101 | AC-511 |
| COV | F-102 | AC-511 |
| COV | F-103 | AC-512, AC-017, AC-024 |
| COV | F-104 | AC-513, AC-003 |
| COV | F-110 | AC-510 |
| COV | F-111 | AC-510, AC-213 |
| COV | F-120 | AC-601 |
| COV | F-121 | AC-602 |
| COV | F-122 | AC-602 |
| COV | F-123 | AC-603, AC-612 |
| COV | F-124 | AC-604, AC-612 |
| COV | F-125 | AC-605 |
| COV | F-126 | AC-606 |
| COV | F-127 | AC-607 |
| COV | F-128 | AC-608 |
| COV | F-129 | AC-609, AC-601 |
| COV | F-171 | AC-607 |
| COV | F-140 | AC-231 |
| COV | F-141 | AC-226 |
| COV | F-142 | AC-227 |
| COV | F-143 | AC-228, AC-211 |
| COV | F-144 | AC-229 |
| COV | F-145 | AC-229 |
| COV | F-146 | AC-230 |
| COV | F-147 | AC-226 |
| COV | F-150 | AC-703 |
| COV | F-151 | AC-701 |
| COV | F-152 | AC-702, AC-704 |
| COV | F-160 | AC-201 |
| COV | F-161 | AC-232, AC-221 |
| COV | F-162 | AC-503 |
| COV | F-163 | AC-407, AC-506 |
| COV | F-172 | AC-218 |
| COV | F-173 | AC-218 |
| COV | F-174 | AC-218, AC-210 |
| COV | F-175 | AC-218, AC-208 |
| COV | F-176 | AC-218, AC-209 |
| COV | F-177 | AC-218, AC-210, AC-211 |
| COV | F-178 | AC-218, AC-314, AC-414 |
| COV | F-179 | AC-218, AC-304, AC-308 |
| COV | F-180 | AC-218, AC-315 |
| COV | F-181 | AC-218, AC-410, AC-412, AC-413 |
| COV | F-182 | AC-218, AC-511 |
| COV | F-183 | AC-218, AC-507 |
| COV | F-184 | AC-218, AC-213 |
| COV | F-185 | AC-218, AC-221, AC-603 |
| COV | F-186 | AC-218, AC-226, AC-229 |
| COV | R-001 | AC-224, AC-121 |
| COV | R-002 | AC-224 |
| COV | R-003 | AC-223, AC-224 |
| COV | R-004 | AC-603, AC-321, AC-224, AC-612 |
| COV | R-005 | AC-221, AC-610 |
| COV | R-006 | AC-306, AC-605 |
| COV | R-007 | AC-603, AC-612 |
| COV | R-008 | AC-604, AC-321 |
| COV | R-009 | AC-222, AC-221, AC-608 |
| COV | R-010 | AC-409 |
| COV | R-011 | AC-502, AC-317, AC-510 |
| COV | R-012 | AC-507 |
| COV | R-013 | AC-503 |
| COV | R-014 | AC-224 |
| COV | R-015 | AC-416 |
| COV | R-016 | AC-407 |
| COV | R-017 | AC-314 |
| COV | R-018 | AC-414 |
| COV | R-019 | AC-414 |
| COV | R-020 | AC-414 |
| COV | R-021 | AC-415, AC-513 |
| COV | R-022 | AC-511 |
| COV | R-023 | AC-512 |
| COV | R-024 | AC-511 |
| COV | R-025 | AC-511 |
| COV | R-026 | AC-511, AC-513 |
| COV | R-027 | AC-701 |
| COV | R-028 | AC-607, AC-702 |
| COV | R-029 | AC-702 |
| COV | R-030 | AC-701 |
| COV | R-031 | AC-701 |
| COV | R-032 | AC-701 |
| COV | R-033 | AC-701 |
| COV | R-034 | AC-232 |
| COV | R-035 | AC-202 |
| COV | R-036 | AC-203 |
| COV | R-037 | AC-204 |
| COV | R-038 | AC-205, AC-217 |
| COV | R-039 | AC-209 |
| COV | R-040 | AC-208 |
| COV | R-041 | AC-208 |
| COV | R-042 | AC-208 |
| COV | R-043 | AC-206, AC-210 |
| COV | R-044 | AC-206, AC-210 |
| COV | R-045 | AC-210 |
| COV | R-046 | AC-210 |
| COV | R-047 | AC-211 |
| COV | R-048 | AC-211 |
| COV | R-049 | AC-211, AC-228 |
| COV | R-050 | AC-224, AC-903 |
| COV | R-051 | AC-224, AC-903 |
| COV | R-052 | AC-227 |
| COV | R-053 | AC-226 |
| COV | R-054 | AC-231 |
| COV | R-055 | AC-226 |
| COV | R-056 | AC-226 |
| COV | R-057 | AC-226 |
| COV | R-058 | AC-226 |
| COV | R-059 | AC-228 |
| COV | R-060 | AC-227 |
| COV | R-061 | AC-227 |
| COV | R-062 | AC-227 |
| COV | R-063 | AC-228 |
| COV | R-064 | AC-228 |
| COV | R-065 | AC-229 |
| COV | R-066 | AC-229 |
| COV | R-067 | AC-230 |
| COV | X-001 | AC-224, AC-406 |
| COV | X-002 | AC-228 |
| COV | X-003 | AC-208 |
| COV | X-004 | AC-507 |
| COV | X-005 | AC-503 |
| COV | X-006 | AC-511, AC-506 |
| COV | X-007 | AC-701 |
| COV | X-008 | AC-224 |
| COV | X-009 | AC-909, AC-011 |
| COV | X-010 | AC-222, AC-103 |
| COV | X-011 | AC-232 |
| COV | X-012 | AC-224 |
| COV | W-001 | AC-401, AC-009, AC-315 |
| COV | W-002 | AC-402 |
| COV | W-003 | AC-402 |
| COV | W-004 | AC-402, AC-417 |
| COV | W-005 | AC-014, AC-009 |
| COV | W-006 | AC-301, AC-302, AC-022 |
| COV | W-007 | AC-217 |
| COV | W-008 | AC-401 |
| COV | S-001 | AC-602, AC-611 |
| COV | S-002 | AC-602, AC-611 |
| COV | S-003 | AC-602, AC-611 |
| COV | S-004 | AC-602, AC-611 |
| COV | S-005 | AC-603, AC-611 |
| COV | S-006 | AC-602, AC-611 |
| COV | S-007 | AC-603, AC-611 |
| COV | S-008 | AC-606, AC-611 |
| COV | S-009 | AC-606, AC-602, AC-611 |
| COV | S-010 | AC-604, AC-225, AC-611 |
| COV | S-011 | AC-602, AC-225, AC-611 |
| COV | S-012 | AC-602, AC-604, AC-611 |
| COV | S-013 | AC-604, AC-611 |
| COV | S-014 | AC-602, AC-611 |
| COV | S-015 | AC-602, AC-611 |
| COV | S-016 | AC-604, AC-611 |
| COV | S-017 | AC-604, AC-602, AC-611 |
| COV | S-018 | AC-604, AC-602, AC-611 |
| COV | S-019 | AC-604, AC-602, AC-611 |
| COV | S-020 | AC-306, AC-605, AC-611 |
| COV | S-021 | AC-309, AC-611 |
| COV | S-022 | AC-303, AC-611 |
| COV | S-023 | AC-310, AC-611 |
| COV | S-024 | AC-307, AC-605, AC-611 |
| COV | S-025 | AC-220, AC-611 |
| COV | S-026 | AC-308, AC-611 |
| COV | S-027 | AC-319, AC-605, AC-611 |
| COV | S-028 | AC-313, AC-605, AC-611 |
| COV | S-029 | AC-316, AC-607, AC-611 |
| COV | S-030 | AC-607, AC-611 |
| COV | S-031 | AC-607, AC-611 |
| COV | S-032 | AC-607, AC-702, AC-611 |
| COV | S-033 | AC-607, AC-702, AC-611 |
| COV | S-034 | AC-607, AC-702, AC-611 |
| COV | S-035 | AC-603, AC-611 |
| COV | S-036 | AC-603, AC-611 |
| COV | S-037 | AC-229, AC-611 |
| COV | S-038 | AC-229, AC-010, AC-611 |
| COV | S-039 | AC-229, AC-611 |
| COV | S-040 | AC-229, AC-611 |
| COV | S-041 | AC-229, AC-611 |
| COV | S-042 | AC-229, AC-611 |
| COV | P-001 | AC-213, AC-202, AC-231 |
| COV | P-002 | AC-202, AC-008 |
| COV | P-003 | AC-213, AC-601 |
| COV | P-004 | AC-213, AC-601 |
| COV | P-005 | AC-213, AC-601 |
| COV | P-006 | AC-207 |
| COV | P-007 | AC-010, AC-229 |
| COV | P-008 | AC-206 |
| COV | P-009 | AC-414 |
| COV | P-010 | AC-221, AC-222, AC-323 |
| COV | P-011 | AC-223 |
| COV | P-012 | AC-226 |
| COV | P-013 | AC-213 |
| COV | K-001 | AC-307, AC-319, AC-802 |
| COV | K-002 | AC-311, AC-802 |
| COV | K-003 | AC-315 |
| COV | K-004 | AC-410, AC-802 |
| COV | K-005 | AC-410 |
| COV | K-006 | AC-411 |
| COV | K-007 | AC-415 |
| COV | K-008 | AC-504, AC-802 |
| COV | K-009 | AC-216 |
| COV | K-010 | AC-219, AC-802 |
| COV | K-011 | AC-701 |
| COV | K-012 | AC-312 |
| COV | K-013 | AC-308 |
| COV | K-014 | AC-411 |
| COV | K-015 | AC-415 |
| COV | K-016 | AC-701 |
| COV | K-017 | N/A N-03 |
| COV | K-018 | N/A N-01 |
| COV | K-019 | AC-801 |
| COV | K-020 | AC-213, AC-801 |
| COV | L-001 | N/A N-01 |
| COV | L-002 | N/A N-01 |
| COV | L-003 | N/A N-01 |
| COV | L-004 | AC-510, AC-812 |
| COV | L-005 | AC-318 |
| COV | L-006 | AC-232, AC-811 |
| COV | L-007 | N/A N-01 |
| COV | L-008 | AC-503 |
| COV | L-009 | AC-316 |
| COV | L-010 | AC-316 |
| COV | L-011 | AC-412 |
| COV | L-012 | AC-701 |
| COV | L-013 | N/A N-03 |
| COV | L-014 | AC-221, AC-812 |
| COV | L-015 | AC-812 |
| COV | L-016 | AC-205, AC-234, AC-235 |
| COV | L-017 | AC-804, AC-805, AC-127 |
| COV | L-018 | AC-803 |
| COV | L-019 | AC-806 |
| COV | L-020 | AC-515, AC-810 |
| COV | M-001 | AC-103, AC-105, AC-906 |
| COV | M-002 | AC-113, AC-018, AC-019, AC-116, AC-119, AC-004, AC-126, AC-129, AC-906 |
| COV | M-003 | AC-104 |
| COV | M-004 | AC-102, AC-108, AC-109, AC-130, AC-027, AC-028 |
| COV | M-005 | AC-110, AC-006, AC-013, AC-027 |
| COV | M-006 | AC-120, AC-231, AC-005 |
| COV | M-007 | AC-112, AC-906, AC-908 |
| COV | M-008 | AC-205, AC-603, AC-020, AC-021, AC-022, AC-234, AC-025, AC-026, AC-028, AC-029, AC-030 |
| COV | M-009 | AC-016, AC-017, AC-018, AC-012..AC-015, AC-022, AC-612 |
| COV | M-010 | AC-122, AC-121 |
| COV | M-011 | AC-007, AC-008, AC-009, AC-010, AC-201, AC-205, AC-020, AC-021, AC-234, AC-025, AC-026, AC-029, AC-030 |
| COV | M-012 | AC-227 |
| COV | M-013 | AC-228 |
| COV | M-014 | AC-226, AC-229, AC-230 |
| COV | M-015 | AC-125, AC-910, AC-920, AC-921 |
| COV | M-016 | AC-115 |
| COV | M-017 | AC-105, AC-106, AC-816, AC-907, AC-128, AC-131 |
| COV | M-018 | AC-114, AC-922, AC-947 |
| COV | M-019 | AC-124 |
| COV | M-020 | AC-303, AC-417 |
| COV | M-021 | AC-001, AC-002, AC-003, AC-101, AC-122, AC-128, AC-911 |
| COV | M-022 | AC-123, AC-905, AC-912, AC-913 |
| COV | M-023 | AC-232 |
| COV | M-024 | AC-111, AC-908 |
| COV | M-025 | AC-107, AC-108, AC-130 |
| COV | M-026 | AC-814, AC-902 |
| COV | M-027 | AC-813, AC-514 |
| COV | M-028 | AC-815 |
| COV | M-029 | AC-803 |
| COV | M-030 | AC-804 |
| COV | M-031 | AC-805 |
| COV | M-032 | AC-804, AC-127 |
| COV | M-033 | AC-806 |
| COV | M-034 | AC-807 |
| COV | M-035 | AC-808 |
| COV | M-036 | AC-809 |
| COV | M-037 | AC-515 |
| COV | M-038 | AC-117, AC-129, AC-235 |
| COV | M-039 | AC-118, AC-911 |
| COV | M-040 | AC-514 |
| COV | M-041 | AC-514 |
| COV | M-042 | AC-811, AC-409 |
| COV | M-043 | AC-940, AC-942, AC-943, AC-944, AC-945, AC-946, AC-947 |
| COV | M-044 | AC-940, AC-941, AC-946 |
| COV | NA-001 | N/A N-03 |
| COV | NA-002 | N/A N-03 |
| COV | NA-003 | N/A N-03 |
| COV | NA-004 | N/A N-03 |
| COV | NA-005 | N/A N-03 |
| COV | NA-006 | N/A N-03 |
| COV | NA-007 | N/A N-03 |
| COV | NA-008 | N/A N-03 |
| COV | NA-009 | N/A N-03 |
| COV | NA-010 | N/A N-03 |
| COV | NA-011 | N/A N-03 |
| COV | NA-012 | N/A N-01 (replaced by M-043, M-044) |
| COV | NA-013 | N/A N-03 |
| COV | NA-014 | N/A N-03 |
| COV | NA-015 | AC-233, AC-128 |
| COV | NA-016 | N/A N-06, AC-948 |
| COV | B-001 | AC-410 |
| COV | B-002 | AC-202 |
| COV | B-003 | AC-216 |
| COV | B-004 | N/A N-04 |
| COV | B-005 | N/A N-04 |
| COV | B-006 | AC-414 |
| COV | B-007 | AC-230 |
| COV | B-008 | AC-213 |
| COV | B-009 | AC-223 |
| COV | B-010 | AC-233 |
| COV | B-011 | AC-316, AC-607 |
| COV | B-012 | AC-602 |
| COV | B-013 | AC-206 |
| COV | B-014 | AC-321 |
| COV | B-015 | AC-415 |
| COV | B-016 | AC-005 |
| COV | B-017 | AC-322, AC-811 |
| COV | B-018 | AC-411 |
| COV | B-019 | N/A N-04 |
| COV | B-020 | AC-117 |
| COV | E-001 | AC-101, AC-019, AC-004 |
| COV | E-002 | AC-102 |
| COV | E-003 | AC-102 |
| COV | E-004 | AC-102, AC-006 |
| COV | E-005 | AC-101 |
| COV | E-006 | AC-101 |
| COV | E-007 | AC-101, AC-124 |
| COV | E-008 | AC-101, AC-124 |
| COV | E-009 | AC-101, AC-001 |
| COV | E-010 | AC-702, AC-704 |
| COV | E-011 | AC-001, AC-101 |
| COV | E-012 | AC-101, AC-102 |
| COV | E-013 | AC-019, AC-101 |
| COV | E-014 | N/A N-05 |
| COV | E-015 | N/A N-05 |
| COV | E-016 | AC-101 |
| COV | E-017 | AC-101, AC-122 |
| COV | E-018 | AC-101, AC-128 |
| COV | E-P1 | AC-007, AC-008, AC-009, AC-010, AC-011, AC-021, AC-025, AC-911 |
| COV | E-P2 | AC-006, AC-110, AC-027 |
| COV | E-P3 | AC-003 |
| COV | C-001 | AC-225, AC-501, AC-502 |
| COV | C-002 | AC-225, AC-409 |
| COV | C-003 | AC-225, AC-414 |
| COV | C-004 | AC-225, AC-314 |
| COV | C-005 | AC-225, AC-415 |
| COV | C-006 | AC-225, AC-408 |
| COV | C-007 | AC-225, AC-309 |
| COV | C-008 | AC-225, AC-416 |
| COV | C-009 | AC-225, AC-224 |
| COV | C-010 | AC-225, AC-603, AC-701 |
| COV | C-011 | AC-225, AC-503 |
| COV | C-012 | AC-214, AC-225 |
| COV | Q-1 | AC-909, AC-901 |
| COV | Q-2 | N/A N-05 |
| COV | Q-3 | AC-007, AC-008, AC-009, AC-010 |
| COV | Q-4 | AC-006, AC-110 |
| COV | Q-5 | RA-05, AC-016 |
| COV | Q-6 | RA-06, AC-506 |
| COV | Q-7 | RA-07, AC-702 |
| COV | Q-8 | RA-08, AC-121 |
| COV | Q-9 | RA-09, AC-233 |
| COV | Q-10 | RA-10, AC-801, AC-213 |
| COV | Q-11 | RA-11, AC-116 |
| COV | Q-12 | RA-12, AC-816 |
| COV | Q-13 | RA-13, AC-611 |
| COV | Q-14 | RA-14, AC-117, AC-118, AC-119 |
| COV | Q-15 | RA-15, AC-003 |
| COV | Q-16 | RA-16, AC-005 |
| COV | Q-17 | RA-17, AC-321 |

---

## 8. Toolchain

| Item | Requirement |
|---|---|
| Hosted CI | **Fact from the U-01 CI log (2026-12-17): runner label `macos-26`, Xcode 26.6, Swift 6.3.3.** The Swift code must build with **Swift 6.3 and the macOS 26 SDK**; no Xcode 27 SDK-only API is used, and the CI build is the proof. Hosted macOS runners are **virtual machines**: hardware-dependent checks are LOCAL-ONLY (section 0.1, D-16) |
| Local | Xcode 27.3 (Swift 6.4.4 per the orchestrator, not verified here). Anything that builds locally must also build on the runner's Swift 6.3 / macOS 26 SDK (CI proves it; features newer than Swift 6.3 and any Xcode 27 SDK-only API are not used) |
| Language | Swift 6 language mode, `swift-tools-version: 6.0` for every package, `SWIFT_VERSION = 6.0`, `SWIFT_STRICT_CONCURRENCY = complete`, warnings as errors in CI. **Do not use** features newer than Swift 6.3 (the runner's compiler) and, conservatively, features newer than Swift 6.0 unless a CI run on the hosted image proves them (examples to avoid unless proven: `nonisolated(nonsending)`, `@concurrent`, `InlineArray`, `Span`, default-actor-isolation build setting, Swift Testing exit tests, `#expect(processExitsWith:)`) |
| Platform | `MACOSX_DEPLOYMENT_TARGET = 26.0`, `LSMinimumSystemVersion = 26.0`, `ARCHS = arm64` only; no `#available` ladders below 26; Liquid Glass APIs (`glassEffect`) used directly |
| Project | `xcodegen` (MIT licence) generates `mac/SentinelEye.xcodeproj` from `mac/project.yml`; the generated project is git-ignored; CI runs `xcodegen generate` first. **New dependency, pre-approved by the user's brief (D-17), and pinned:** CI downloads the upstream release archive for an exact version and verifies its SHA-256 (`shasum -a 256 -c`) before use; `brew install xcodegen` is not used; the version, checksum and licence are recorded in `mac/build/pins.env` and DECISIONS D-17 by PLAN U-01 (the values are read from the upstream release page then, not invented here) |
| Packages | `mac/SentinelCore` is a SwiftPM package with no third-party dependencies. The app has **exactly one** third-party dependency: **Sparkle**, added through SwiftPM in `mac/project.yml`, pinned to an exact version and revision and licence-checked (D-10, D-17, AC-920). A second package fails AC-114 (a) |
| Tests | Swift Testing (`import Testing`) for unit tests; XCTest only where XCUITest needs it; `swift test --package-path mac/SentinelCore` runs the logic tests without a UI host; `xcodebuild test` runs the app and UI tests |
| Mutation | mutmut (Python, pinned, dev-only) and muter (Swift) or hand-made mutants, both pre-approved and pinned (D-17); M100 units must show 100 % killed, others 85 % |
| Concurrency design | `@MainActor` view models; decode, parsing and sockets on dedicated serial queues/actors; no `@preconcurrency` imports without a comment explaining why |

---

## 9. Decisions taken at the 2026-12-17 checkpoint

### 9.1 D-05 PyAV carries GPL libx264/libx265 (**decided: (a)**)

*User decision 2026-12-17: (a) build PyAV from its sdist against our own LGPL, shared-library ffmpeg inside `build-bundle.sh`.*

- The build pins PyAV `18.1.0` (same as `requirements.txt`), builds with `pkg-config` pointing at the LGPL ffmpeg's shared build, and installs the resulting wheel instead of the PyPI wheel; the bundle then holds one ffmpeg family.
- Acceptance (AC-910): `find SentinelEye.app -name 'libx26*'` is empty; `python3.14 -c "import av; av.codec.Codec('libx264','w')"` raises; `tools/test_export.py` passes 12/12 under the bundle; a signed export verifies; `otool -L` of every PyAV `.so` resolves inside the bundle.
- Options (b) and (c) were rejected by the user. U-71 is the PyAV build unit and gates U-73 as a normal dependency; U-72 still builds a private DMG until the Phase 5 go-ahead.

### 9.2 D-10 Updates (**decided: Sparkle, Downer/Earmark pattern**)

*User decision 2026-12-17: include a built-in updater. The user approved this off-LAN call; AGENTS.md and SECURITY.md carry the exception (PLAN U-96, done).*

- **Sparkle**, pinned to an exact version through SwiftPM (Earmark used 2.10.1; the **latest stable is verified at implementation time and pinned exactly** by U-93, recorded in D-17). `SUFeedURL` = `https://github.com/dsameendra/sentinel-eye/releases/latest/download/appcast.xml`; `SUPublicEDKey` from a build variable; the EdDSA key lives in the Keychain account **`sentineleye`** (dedicated, separate from Downer and Earmark). The appcast, DMG and `.sha256` are assets of one GitHub release (AC-926).
- **Release script guards** (Downer `make-dmg.sh` pattern): a build-number guard against the **live appcast** (AC-924) and refusal of a placeholder or malformed public key (AC-925).
- **Menu and consent:** "Check for Updates…" (AC-921). Automatic checks start only through **Sparkle's standard first-run permission prompt**; the user chooses, and nothing is requested before (AC-922).
- **Integrity:** only EdDSA-signed, newer-build updates install (AC-923). Updates replace the app; data and grants survive (AC-927).
- **Licence:** Sparkle's MIT licence and the licences of its bundled components appear in the Licences window (AC-125).
- A new version must open an older data dir (the backend migrates its own files); a downgrade is not supported and shows a warning if `settings.json` carries a newer schema marker (not present today, so only documented).
- **Replaces** rev 2's `SEReleasesURL` and "opens the releases page" behaviour (section 0.3 row 12).

### 9.3 D-11 AI enhancer on Mac (**decided: (a)**)

*User decision 2026-12-17: (a) our CI builds the enhancer wheels and attaches them to the GitHub release; the app downloads them on demand with a pinned SHA-256; model weights come from their original pinned URLs exactly as `app/enhance_models.py` does today.*

- v1 ships **without** the enhancer; the Enhancement pane shows "Not installed" with the reason and an **Install** button (admin only). Install: checks free space (>= 2 GiB), downloads the wheel set listed in a pinned manifest (name, URL, SHA-256, size) into `<data>/enhancer-site/` (0700), verifies each hash before extraction, never executes anything from the archive before verification, installs with the bundled Python from the **same private directory it hashed in** (`pip install --no-index --find-links <dir> --require-hashes --no-deps --target`, constraint file = `requirements.txt` so numpy stays pinned; AC-704 lists the rest: manifest embedded in the signed bundle, module allow-list, `sitecustomize`/`usercustomize`/`.pth` rejected), and puts `enhancer-site` **after** the bundle's `site-packages` on `sys.path` (via a `.pth` written by the guardian environment, not by editing the bundle).
- The AGENTS.md exception ("only model downloads are off-LAN") widens to these wheels (**approved; AGENTS.md and SECURITY.md already updated by U-96**); AC-114 allows exactly the pinned release host for this feature and only after the user clicks Install.
- Provenance rules are unchanged (AC-703). GFPGAN/RestoreFormer weights are never mirrored (non-commercial terms).
- Entitlements: `disable-library-validation` already present; `allow-jit` is added only if numba is in the manifest (AC-123 asserts the entitlement set equals the manifest's needs).
- Acceptance: with the installer fed a local test manifest and a fake wheel server, a wrong hash aborts with nothing extracted; a good manifest installs and `GET /api/enhance/models` reports the engine ready (degraded-path check without torch is enough in CI); real model use is MR.
- Options (b) (no enhancer) and (c) (Command Line Tools) were rejected by the user.

### 9.4 D-19 AirPlay to a TV (**decided as a requirement; mechanism by spike**)

See section 6.12 and D-19. TV mode on the Mac is not required; AirPlay replaces it (M-043, M-044). Chromecast is N/A (NA-016).

---

## 10. Answers to the open questions (RA-05..RA-20 **accepted by the user on 2026-12-17: Decided**)

| ID | Question | Recommended answer | Why / where tested |
|---|---|---|---|
| RA-05 (Q-5) | Recorder password and key into the Keychain? | **No, not in v1.** Keep `settings.json` (0600 in a 0700 dir, umask 077). The argv exposure is removed by the chained source (SEC-d), so the Keychain move is not needed for it. Revisit as a backend unit later | AC-016, AC-018 |
| RA-06 (Q-6) | Events "Download clip": plain or signed? | **Keep plain**, but label it "Unsigned clip" and add "For evidence, export a signed package from Playback" with a button that opens Playback with the range | AC-506 |
| RA-07 (Q-7) | AI enhancer packaging | **On-demand download (D-11 (a))**, not in the v1 DMG | section 9.3, AC-702 |
| RA-08 (Q-8) | HTTPS for LAN | **Not in v1.** Plain HTTP; the LAN screen says Playback needs HTTPS on phones and TVs. Revisit with a local CA | AC-121 |
| RA-09 (Q-9) | NA list approval and "Reset sign-in" | **Approved**: NA-001..NA-014 including NA-012 (replaced by AirPlay, M-043/M-044) and NA-016 (Chromecast, no macOS Cast SDK); **approved** NA-015 as the guarded Reset sign-in action (macOS user authentication, password on stdin) | AC-233 |
| RA-10 (Q-10) | Cmd-key equivalents; viewer layout | **Approve** section 4.2 as written (single keys keep working; Cmd-H and Opt-Cmd-H stay with macOS). A viewer's layout and arrange choices are **local-only** (UserDefaults) with no error toast | AC-801, AC-213 |
| RA-11 (Q-11) | Import existing `./data` | **Yes, offer once** at first launch when `./data` of a known checkout is found or the user picks a folder; copy not move; signing key is an unchecked option showing both fingerprints; refused while the other instance runs | AC-116 |
| RA-12 (Q-12) | When the last window closes | **Keep the app (and backend) running in the Dock** so notifications, the Dock badge and recorder event polling continue; preference "Quit when the last window closes" (default off); no menu-bar-only mode in v1 | AC-816 |
| RA-13 (Q-13) | The 42 S rows | **Confirm** all 42 belong to parity (34 leaf fields, 2 derived, 6 sign-in keys) | AC-611 |
| RA-14 (Q-14) | Backup passphrase; Time Machine; erase | (a) **Passphrase ON by default** (AES-256-GCM, key from PBKDF2-HMAC-SHA256 600 000 iterations) with an explicit, doubly confirmed "unencrypted backup" opt-out, because the archive holds the recorder password and signing key (rev 2, RT10); (b) **yes** exclude `exports/`, `thumbnails/`, `enhance/`, `models/`, logs from Time Machine and iCloud; (c) **yes**, in-app "Erase all Sentinel Eye data…" with a typed `ERASE` | AC-117, AC-118, AC-119 |
| RA-15 (Q-15) | Manifest app version | **Yes**: `SENTINEL_VERSION` supplies the Mac app's version; value only, format unchanged | AC-003 |
| RA-16 (Q-16) | Close `/docs`, `/redoc`, `/openapi.json` | **For the Mac app: yes, secret-gated** (no approval needed, AC-005). **For everyone: yes, as the optional unit U-88** (`docs_url=None` etc.); nothing in `web/` uses them. Alternative: admin-only via a `ROUTE_ROLES` entry and re-enabled docs | AC-005 |
| RA-17 (Q-17) | Onboarding replacement rule | **Confirm** the rule as written in F-068 and AC-321 | AC-321 |
| RA-18 | Deliver the app secret by file descriptor instead of environment | **Later hardening**: `SENTINEL_APP_SECRET_FD` read once and closed; removes the secret from `ps -E`, same-uid only; not in v1 | SEC-a |
| RA-19 | Server port | **Random loopback port while LAN is off (new on every spawn); 18007 fixed only while LAN is on**; with LAN on and 18007 busy the app refuses and says who holds it (the LAN URL must stay stable) | AC-102, AC-109 |
| RA-20 | Session lifetime for the Mac | **`remember:true`** (30 days sliding) as decided in L-016; the Mac signs out only on request or revocation | AC-205 |
