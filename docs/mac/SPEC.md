# Sentinel Eye for macOS: specification and acceptance criteria

Status: spec for phase 2 (written against `docs/mac/PARITY.md`, `DECISIONS.md`, `STATUS.md`, the four spikes and the
code at the commit of this branch). The code wins over this file; where this file corrects an earlier mac doc the
correction is listed in section 0.3. Every behaviour below is either read from the web UI/backend (cited) or is a
**new requirement** (marked "new"). Nothing here was executed by the spec-writer (no shell); every command quoted is
a command the implementer must run and show output for.

How to read it: section 1 architecture, 2 backend hooks, 3 security requirements, 4 screens and states, 5 errors and
recovery, 6 acceptance criteria (AC-xxx), 7 coverage table (every PARITY row to its AC), 8 toolchain, 9 pending
decisions, 10 recommended answers to the open questions. Work breakdown is in `docs/mac/PLAN.md`.

## 0. Conventions

### 0.1 Verification tags

| Tag | Meaning |
|---|---|
| UT | Unit test: Python (`tools/test_*.py`, standalone `check(name, ok)` style) or Swift (Swift Testing, `swift test` on the `SentinelCore` package or `xcodebuild test`) |
| IT | Integration test against the real backend (`tools/test_rig.sh`-style rig or the real `playback_ws` handler with a faked `RtspClient`); never the real recorder |
| UI | XCUITest against the rig and the fake playback WebSocket fixture |
| SS | Screenshot set (synthetic footage only), compared by eye and stored under `docs/mac/screens/` |
| MR | Manual on the real recorder, listed in `docs/mac/MANUAL_TEST.md`; never automated |
| M100 (MUTATION-100) | Mutation target is **100 %** of the unit's logic (mutmut for Python, muter or hand-made mutants for Swift, D-16). Everything else defaults to 85 %. Used for auth and session handling, the app secret, go2rtc auth, recorder lockout, export signing, timebase and master-clock frame choice |

### 0.2 AC format

`AC-nnn | parity IDs | observable criterion (inputs, expected outputs, errors, roles) | verification`. An AC is met
only when its verification passes in the session that claims it and the output is shown.

### 0.3 Conflicts between earlier mac docs and this task's brief (the brief wins; the orchestrator should know)

| # | Earlier text | This spec |
|---|---|---|
| 1 | D-13: the loopback app secret goes in the **Keychain** | The app secret is generated **per app launch, held in memory only**, passed to the guardian by environment, never persisted (SEC-a). Only the **session cookie** goes in the Keychain (L-016) |
| 2 | M-004/M-005/E-012: ports 8007, 1984, 8554, 8555 | The Mac app uses **its own ports** (section 1.5) so it can coexist with `run.sh`/Docker. `SENTINEL_PORT` is **not read by the backend** (E-012): it is the supervisor's own setting, passed to uvicorn as `--port` |
| 3 | D-15: "Xcode 27.3 with Swift 6.4" | The project must **build with Xcode 27.2's Swift** (hosted runners), Swift 6 language mode, tools version 6.0, no newer-only features (section 8) |
| 4 | E-018: set `PYTHONDONTWRITEBYTECODE`, `PYTHONHOME`, `PYTHONPATH` | The launcher uses `python3.14 -I -B` (D-04, SPIKE-3): `-I` ignores every `PYTHON*` variable, so none is set (AC-101) |
| 5 | M-009 "known window" is accepted because the directory is 0700 | Also **fixed at source** for everyone (AC-017: create `go2rtc.yaml` and the signing key with `os.open(..., 0o600)`), plus guardian `umask 077` (AC-018) |
| 6 | PARITY F-022 and others describe the web wording "pair this device" | Unchanged; N/A list N-02 |

---

## 1. Architecture

### 1.1 Process tree

```
SentinelEye.app (Swift, one process, the only thing the user launches; LSMultipleInstancesProhibited = YES)
 |  holds in memory: appSecret (32 random bytes), the session cookie (also in Keychain), ports
 |  stdin pipe (write end held ONLY by the app) ---------------------------+
 v                                                                         |
guardian.py   <- Contents/Resources/python/bin/python3.14 -I -B guardian.py  (process-group leader, umask 077)
 |  kqueue: pipe EOF | app pid exit | TERM/INT/HUP | uvicorn exit  ->  killpg(TERM), 8 s, killpg(KILL)
 v
python3.14 -I -B -m uvicorn --app-dir Resources/app server:app --host <127.0.0.1|0.0.0.0> --port <serverPort>
 |  FastAPI: HTTP, /ws (proxy to go2rtc), /api/playback/ws; lifespan starts go2rtc and PlaybackService
 +--> bin/go2rtc -config <data>/go2rtc.yaml   (api, rtsp, webrtc listeners; Basic/Digest auth when appSecret is set)
 |      +--> python3.14 -I -B hikrelay.py stream ...   (exec: source, one per watched encrypted stream)
 |      |      +--> bin/ffmpeg                        (decrypt/transcode, VideoToolbox encode only)
 |      +--> bin/ffmpeg                               (the unencrypted `_main_h264` transcode, chained, see SEC-d)
 +--> bin/ffmpeg / bin/ffprobe                        (export, thumbnails, clock calibration; short-lived)
```

The app talks to the backend over loopback only:

| Traffic | Path | Auth |
|---|---|---|
| REST | `http://127.0.0.1:<serverPort>/api/...` | `X-Sentinel-App: <secret>` on every request, plus the `se_session` cookie once accounts exist |
| Playback | `ws://127.0.0.1:<serverPort>/api/playback/ws?channel=<id>&start=<ISO>&speed=<n>` | same header (set on the upgrade `URLRequest`) plus cookie |
| Live video | `rtsp://127.0.0.1:<rtspPort>/<channelId>_sub` and `_main` (TCP interleaved) straight to go2rtc | RTSP Basic/Digest, credentials derived from the secret (SEC-b) |
| (not used by the app) | `ws://.../ws?src=` (W-005) | LAN phones and TVs only |

The app never loads `web/` and never uses `WKWebView` (D-01, AC-909).

### 1.2 Swift module map

Project generated by **xcodegen** from `mac/project.yml` (new dependency: ask-first, PLAN U-21). Pure logic lives in a
local SwiftPM package so it is testable with `swift test` without a UI host.

```
mac/
  project.yml                      xcodegen: one app target, one unit-test target, one UI-test target, deployment target 26.0, arm64
  SentinelCore/                    SwiftPM package (tools 6.0, Swift 6 mode), no AppKit/SwiftUI
    Package.swift
    Sources/SentinelCore/
      MasterClock/                 MasterClock, FeedPlan, PaneStatus  (port of web/js/masterclock.js; 56 vectors)
      Playback/                    PlaybackFrameParser (W-004), PlaybackMessage (W-003), CloseCodePolicy (W-008), TimelineGeometry, EventSpans
      Live/                        RTSPSession, RTPDepacketizer (H.264/H.265), TileStatusMachine (F-164..F-166), ErrorBucket (F-165), LayoutMath (F-050), ZoomTransform
      API/                         Endpoint table (R-*), APIError, Models (Codable, S-*), RouteManifest (generated), ChannelMap (C-*)
      Validation/                  SettingsValidator (F-122), PasswordRules, TimeFormat (M-042)
      Security/                    AppSecret, Go2rtcCredentials (HMAC derivation, AC-012)
    Tests/SentinelCoreTests/
  SentinelEye/                     the app target
    App/            SentinelEyeApp (App), AppDelegate (terminateLater, wake/sleep), Commands (menu bar), WindowScenes, Router (typed deep links)
    Backend/        Supervisor, GuardianLauncher, BackendEnvironment (clean env), PortPicker, InstanceGuard (lock + 8007 probe), DataDirectory,
                    LanAccess, PortOwnerCheck, DataImport, BackupArchive, Diagnostics
    API/            APIClient (URLSession, ephemeral, header injection), SessionStore (Keychain), WebSocketClient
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
  Info.plist                 LSMinimumSystemVersion 26.0, LSMultipleInstancesProhibited, NSLocalNetworkUsageDescription, SEReleasesURL
  Resources/python/          CPython 3.14.11 (python-build-standalone) + site-packages from requirements.txt (hash-based .pyc)
  Resources/app/  Resources/web/            from `git ls-files app web` only
  Resources/bin/go2rtc  ffmpeg  ffprobe     go2rtc v1.9.14, LGPL ffmpeg 9.0.3 (no libx264, no git)
  Resources/guardian.py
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
| server | uvicorn HTTP/WS (`--port`, supervisor setting, not read by the backend) | 18007 | fixed when LAN is on (the URL is shown to phones); otherwise fixed too, for predictability |
| go2rtc API | `SENTINEL_API_PORT` | random free port per launch | bound to 127.0.0.1 |
| go2rtc RTSP | `SENTINEL_RTSP_PORT` | random free port per launch | bound to 127.0.0.1 |
| go2rtc WebRTC | `SENTINEL_WEBRTC_PORT` | 18555 when LAN is on, else random free | loopback unless LAN (H-6) |

None of 8007, 1984, 8554, 8555 (the `run.sh`/Docker defaults) and none of the test-rig ports (8081, 1990, 1994, 8654, 8656,
8664, 8665) may be used. If the preferred server port is busy, the app shows AC-109 and does not pick another (the LAN URL
must be stable); the random ones are picked by binding port 0, closing and re-checking, retried up to 5 times.

### 1.6 Environment given to the guardian (built from scratch, never inherited, AC-101)

```
SENTINEL_DATA            <dataDir>
SENTINEL_API_PORT  SENTINEL_RTSP_PORT  SENTINEL_WEBRTC_PORT
SENTINEL_WEBRTC_BIND     127.0.0.1 when LAN is off; absent when LAN is on
SENTINEL_FFMPEG  SENTINEL_FFPROBE  SENTINEL_GO2RTC     absolute bundle paths
SENTINEL_VERSION         CFBundleShortVersionString
SENTINEL_APP_SECRET      43 characters, base64url of 32 random bytes
PATH                     <bundle>/Contents/Resources/bin            (nothing else: /usr/bin/git stub unreachable, M-021)
HOME  TMPDIR  LANG=en_US.UTF-8
```
Never set: `SENTINEL_ADMIN_USER`, `SENTINEL_ADMIN_PASSWORD`, `SENTINEL_HWACCEL`, `SENTINEL_HWACCEL_RESOLVED`, `HIKRELAY_FFLOG`,
`SENTINEL_DATA_DIR`, `SENTINEL_MODE`, `SENTINEL_GPU`, `TZ`, any `PYTHON*`, any `DVR_*`.
`SENTINEL_PORT` and `SENTINEL_HOST` are not set either (the backend never reads them; the supervisor passes `--host/--port`).

---

## 2. Backend hooks and everyone-fixes

Rules for all of them: each is its **own unit, test first** (the failing test is committed and shown failing before the fix);
**every hook is opt-in**: with its variable unset the behaviour is byte-for-byte what it is today under `run.sh` and Docker
(acceptance for every unit: `tools/test_auth_core.py`, `tools/test_auth_http.py`, `tools/test_ws_routes.py` and the suite for
the module touched pass **unchanged**, and `git diff` of existing test files is empty except for added checks).
No new `/api/` route and no new WebSocket route is introduced by any hook (so `ROUTE_ROLES` and `KNOWN_WS_ROUTES` are unchanged,
AC-904). `README.md` and `docs/SPEC.md` get a short note in the same unit.

| Hook | Variable | Behaviour set | Behaviour unset | New tests | AC |
|---|---|---|---|---|---|
| H-1 binary paths | `SENTINEL_FFMPEG`, `SENTINEL_FFPROBE` | new `app/binpath.py` exposes `FFMPEG`, `FFPROBE`. Value must be an absolute path to an executable file, else the server exits at import with `SENTINEL_FFMPEG must be an absolute path to an executable` (the path itself is not echoed). Every `["ffmpeg", ...]` / `["ffprobe", ...]` in `hwaccel.py`, `hikrelay.py`, `thumbnails.py`, `timebase.py`, `export.py` uses it as argv[0]. `go2rtc.render_config` adds `ffmpeg:\n  bin: "<path>"` | `"ffmpeg"` / `"ffprobe"` exactly as today; config has no `ffmpeg:` block | `tools/test_binpath.py`: scan of `app/` finds no remaining literal `"ffmpeg"`/`"ffprobe"` argv[0] except in `binpath.py`; fake-executable test per module that records argv[0]; golden config | AC-001 |
| H-2 go2rtc binary | `SENTINEL_GO2RTC` | `go2rtc.BIN = Path(env)` (same validation) | `ROOT/bin/go2rtc` | `tools/test_binpath.py` | AC-002 |
| H-3 version | `SENTINEL_VERSION` | `export.app_version()` returns the value (`[A-Za-z0-9._+-]{1,64}`; any other value is ignored with a warning that does not print it). **`git` is not run when `ROOT/.git` does not exist** (a clean Mac's `/usr/bin/git` is the Command Line Tools installer stub). Only the *value* of the existing manifest field changes (Q-15) | unchanged: `git describe` in a checkout, `"unknown"` without git | extend `tools/test_export.py`: with a scratch ROOT lacking `.git` and `PATH` containing a `git` that writes a marker file, the marker is never created; manifest verifies; field equals the variable | AC-003 |
| H-4 exec quoting (everyone) | none | `go2rtc.source_for` wraps `sys.executable`, `RELAY` and `SETTINGS_FILE` in double quotes **only when the path contains whitespace**; a path containing `"` or a newline raises `ValueError` (the stream is omitted and logged without the path). Space-free paths give the identical string as today | n/a (applies to all) | `tools/test_go2rtc_config.py`: golden strings for space-free paths; with `Application Support` paths the string is `exec:"/a b/python" "/a b/hikrelay.py" stream --settings "/a b/settings.json" --channel-id c1 --kind main --out {output}`; **IT**: the bundled go2rtc starts a fake script at a path with a space through this string | AC-004 |
| H-5 docs closed (everyone, Q-16) | none | `FastAPI(..., docs_url=None, redoc_url=None, openapi_url=None)`; `/docs`, `/redoc`, `/openapi.json` answer **404 to every role**, including an admin and the no-accounts admin; anonymous callers get the usual redirect/401 from the gate, never 200 | n/a | extend `tools/test_auth_http.py`: viewer, operator, admin, no-accounts, anonymous, bypass principals for the three paths (never 200, never a body containing `"paths"`) | AC-005 |
| H-6 WebRTC bind | `SENTINEL_WEBRTC_BIND` | IPv4 literal (validated with `ipaddress`; anything else exits at import); `webrtc.listen` is `"<ip>:<port>"` | `":<port>"` byte-identical | `tools/test_go2rtc_config.py`: golden for unset, `127.0.0.1`, and invalid value; **IT/socket audit** AC-110 | AC-006 |
| H-7 app secret | `SENTINEL_APP_SECRET` | section SEC-a | unchanged | `tools/test_app_secret.py` | AC-007..AC-011 |
| H-8 go2rtc credentials | derived when H-7 is set | section SEC-b | unchanged (no `username`/`password` keys in the config, no `Authorization` headers) | `tools/test_go2rtc_auth.py` + rig IT | AC-012..AC-015 |
| H-9 permissions (everyone) | none | `go2rtc.py` and `export.py` create `go2rtc.yaml` and `export_signing_key.pem` with `os.open(path, O_WRONLY|O_CREAT|O_TRUNC, 0o600)` (same pattern as `settings.py:215`) instead of `write_text` then `chmod`; the `chmod` stays as a repair for pre-existing files | n/a | `tools/test_perms.py` | AC-017 |
| H-10 argv (Mac opt-in) | gated by H-7 | section SEC-d: the `_main_h264` source becomes a chained go2rtc source | unchanged | `tools/test_go2rtc_config.py`, rig IT | AC-016 |

H-3 changes no manifest *format*. H-4, H-5 and H-9 change behaviour for `run.sh`/Docker users and therefore need the user's
approval before landing (H-5 is PARITY Q-16; H-4 and H-9 are bug fixes the Mac work depends on). They are separate PLAN
units so they can be approved or refused individually; if H-5 or H-9 is refused the Mac app falls back to its guardian
umask (AC-018) and to blocking those paths at the app-secret gate (AC-008 covers `/docs` for anonymous callers). If H-4 is refused, the quoting is applied **only when `SENTINEL_APP_SECRET` is set** (opt-in variant, same tests, `run.sh`/Docker unchanged): the Mac app cannot ship without it, because its data directory contains a space and every encrypted stream would fail.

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
| Failure signal | the app treats `{auth_enabled:false, via:"anon"}` from `me` as "this backend is not mine / rejected my secret" and shows the error state of AC-202, never a role |
| Port squatting | before the first request that carries the secret, the app verifies that the listener on the server port belongs to the guardian's process tree (`proc_listpidinfo`/`lsof -nP -iTCP:<port> -sTCP:LISTEN -Fp`, AC-020); if not, it sends **no** header and shows AC-109 |
| Logging | the value never appears in `supervisor.log`, `sentinel.log`, `go2rtc.log`, diagnostics (AC-115), crash logs, `/api/*` bodies or audit rows; tests grep the scratch data dir and captured output for it |
| Residual risk | same-uid processes can read the guardian's environment (`ps -E`). Hardening option (not required): pass it on an inherited file descriptor (`SENTINEL_APP_SECRET_FD`) instead; listed in section 10 as RA-18 |

### SEC-b. go2rtc authentication (H-8; M-005, M-009)

Today go2rtc's API (`127.0.0.1:API`) and RTSP (`127.0.0.1:RTSP`) listeners accept any local connection, so **any process of
any user can read the live streams** (and use go2rtc's API). With the app secret set:

1. **Credentials, derived not stored.** `user = "sentinel"`; `apiPassword = base64url(HMAC-SHA256(key = secretBytes, msg = "sentinel-eye/go2rtc-api/v1"))[0:43]`; `rtspPassword` the same with `.../go2rtc-rtsp/v1`. Python (`app/appsecret.py`, used by `app/go2rtc.py`) and Swift (`Go2rtcCredentials`) implement the same function and **share one test vector** (AC-012). No new variable, no new route, nothing extra to store; they change whenever the app secret does, which is every launch.
2. **go2rtc config** (`render_config`): `api:` gets `username`, `password`; `rtsp:` gets `username`, `password`. **All of the following are unverified.** A search of `tools/NOTES.md`, `docs/*.md`, `run.sh`, `README.md`, `compose.yaml`, `SECURITY.md` and the Dockerfile for `local_auth`, `username:` and `password:` found nothing, and the repo holds no go2rtc documentation or source, so nothing here is evidenced by the repo. To verify against the real v1.9.14 binary (PLAN U-14, written up in `docs/mac/spikes/SPIKE-5-go2rtc-auth.md`): (i) the exact key names for API and RTSP credentials; (ii) whether go2rtc enforces them for **loopback** clients, and if only an extra switch makes it do so, which key; (iii) whether go2rtc embeds credentials in the `{output}` URL it hands to `exec:` sources and in the URL its own `ffmpeg:` sources read. These three are the **first failing tests of the unit** (AC-015) and decide the design; do not code around them before they are answered. They are the main schedule risk of the Live group.
3. **Backend's own calls authenticate.** `go2rtc.Go2rtc._get` (used by `up()` and `status()`: if these fail, `/api/status` reports `go2rtc:false` and the supervisor restart-loops) adds `Authorization: Basic base64("sentinel:" + apiPassword)`; `server.ws_proxy` (`server.py:1075`) passes the same header to `websockets.connect(..., additional_headers=...)`. With the secret unset no header is added.
4. **Swift RTSP client** answers a `401` with `WWW-Authenticate: Digest` or `Basic` using `rtspPassword` (Digest preferred if both are offered; the password is never put in the URL, so it cannot appear in `argv` or logs).
5. **Relay push.** Encrypted streams run `hikrelay.py ... --out {output}` and push into go2rtc's RTSP port. The IT in AC-015 must prove an `exec:` stand-in (ffmpeg `testsrc` encoded with `h264_videotoolbox`, `-f rtsp {output}`) still produces a playable stream **with auth on**.
6. **If go2rtc cannot enforce auth on loopback** (answer to 2-ii is "no" and no switch exists): stop and report to the orchestrator. Fallbacks, in order: (a) put go2rtc's API/RTSP behind a loopback-only listener that requires a per-launch token in the URL path (not available in go2rtc; would need a proxy); (b) serve live video to the app through the existing authenticated `/ws?src=` MSE proxy (W-005) with a native fMP4 parser (DECISIONS D-02 keeps this as the fallback). Either changes the Live unit scope.
7. `run.sh`/Docker: unchanged (no keys, no headers). `tools/test_go2rtc_config.py` asserts the golden config for the unset case.

### SEC-c. Port isolation and second-instance safety (M-004, M-025)

The danger: two backends against one recorder, each with its own `recorder_auth_failed.json`, retry a wrong password
independently and can lock the DVR account. Rules, **all evaluated before any process is spawned** (the backend's lifespan starts
`PlaybackService` and recorder polling immediately):

1. **Own ports** (section 1.5). Never 8007/1984/8554/8555.
2. **Data-dir lock.** `flock(LOCK_EX | LOCK_NB)` on `<data>/.app.lock` (0600, holds pid and server port). If held: the first instance is brought forward and the new one exits (M-025). The lock is held for the app's lifetime and released by the kernel on crash.
3. **Foreign backend probe.** `GET http://127.0.0.1:8007/api/status` (timeout 1 s; any JSON object with the key `go2rtc` counts), plus `GET http://127.0.0.1:1984/api/streams` (go2rtc). If either answers, the app shows a blocking sheet "Another Sentinel Eye is already running (port 8007). Running two copies against one recorder can lock the recorder's account." with **Check again**, **Quit**, and **Start anyway** (needs a second confirmation; recorded in `supervisor.log`). **Nothing is spawned** until one of those. The probe re-runs on every launch and before every import (AC-116).
4. **Import** of an existing `./data` (Q-11): copy, never move; requires rule 3's probe to be clean for the source install (8007 and its go2rtc API port from the source's `go2rtc.yaml`); never overwrites an existing `settings.json` without a typed confirmation; copies `recorder_auth_failed.json` too if present (a lockout must not be forgotten by a copy). Signing key import is an unchecked-by-default option that shows the fingerprint before and after (F-103).

### SEC-d. Recorder password in `argv` (M-009 risk, D-13)

Facts (code): with Stream Encryption off, `go2rtc.source_for` returns `ffmpeg:rtsp://<user>:<password>@host:port/path#video=h264...` for `_main_h264`
(`go2rtc.py:29-31`); go2rtc starts `ffmpeg` with that URL on its command line, so the password is in `argv`. With encryption on, the argv carries only
the settings *file path* (`go2rtc.py:25-26`). The plain `rtsp://user:pass@` sources are read in-process by go2rtc (no child). **To verify on the rig**
(never the real recorder): `ps -ww -axo pid,args` from the same user shows it; whether another user's unprivileged `ps` shows it is checked with
`sudo -u _nobody ps -ww -axo pid,args` (MR, needs sudo). **Severity:** same-uid processes can already read `settings.json`, so the exposure that matters is other users.

**Mitigation chosen (Mac opt-in, H-10):** go2rtc can read one stream from another by name. When H-7 is set, `source_for(..., transcode=True)` for an
unencrypted recorder returns `ffmpeg:<channelId>_main#video=h264<hardware>` (referring to the already-configured `<channelId>_main` source), so the DVR URL with
credentials exists only in go2rtc's in-process producer and the config file (0600). go2rtc's ffmpeg then reads `rtsp://127.0.0.1:<rtspPort>/<channelId>_main`;
with SEC-b that URL needs go2rtc's RTSP credentials, which are the **derived** password (worthless without the app secret), not the DVR password. Side effect to
check: `_main` and `_main_h264` now share one recorder session. Unset: unchanged. **Acceptance** (AC-016): on the rig with the recorder password set to the sentinel
string `rigpass-7f3a`, while `_main_h264` is being watched, no process in the guardian's tree has that string in `ps -ww -axo args`; and a golden-config test shows
the chained source. An everyone-version (Docker too) is an optional PLAN unit pending approval. Moving the password into the Keychain (Q-5) is not needed for this
and is deferred (RA-05).

### SEC-e. File permissions (M-009; H-9)

1. The app creates the data dir with mode `0700` **before** spawning (`mkdir` then `chmod`, then re-`stat`); if it exists with a wider mode and is owned by the user it is `chmod 700`; if it is a symlink, not owned by the user, or cannot be fixed, the app refuses to start the backend (AC-113).
2. The guardian runs `os.umask(0o077)` before `exec`, so **everything the backend creates** (`playback.db`, `exports/`, `thumbnails/`, `enhance/`, avatars, logs, `models/`) is owner-only without any `app/` change (AC-018).
3. H-9 fixes the write-then-`chmod` window at source for everyone (AC-017).
4. The app's own files (`supervisor.log`, `.app.lock`, backup archives, diagnostics) are created with `open(..., 0o600)`.
5. Acceptance (AC-018): after first start, a connection save, an export, a thumbnail, an enhance job and a backup: every file under the data dir has mode `0600` (or `0400`), every directory `0700`; `go2rtc.yaml`, `settings.json`, `auth.db`, `export_signing_key.pem`, `recorder_auth_failed.json`, `recorder_login.lock` are `600` (`stat -f %Lp`).

### SEC-f. LAN opt-in (M-005, M-006, M-010, D-14)

1. Setting "Let phones and TVs on my network open Sentinel Eye" (`lanAccessEnabled`, default off). The switch is **disabled with the reason** "Create an admin account first" unless `GET /api/auth/me` shows `auth_enabled:true` and the signed-in user is an admin (a button "Create the first admin" runs the F-140 flow, R-054).
2. On: write the preference, restart the backend with `--host 0.0.0.0` and without `SENTINEL_WEBRTC_BIND`, show `http://<LAN IPv4>:18007/` (primary interface), the `<hostname>.local` form, and a native QR code (Core Image). No `bypass_cidrs` is added. A caution line states that **Playback does not work on plain-HTTP phones and TVs** (WebCodecs, F-087, RA-08).
3. Off: restart with `--host 127.0.0.1` and `SENTINEL_WEBRTC_BIND=127.0.0.1`; the LAN listeners are gone (AC-110).
4. At launch with the preference on, the app starts in LAN mode and then checks `me`; if accounts no longer exist (restore, erase) it turns the preference off and restarts on loopback with a notice. This is safe even during that window: with the secret set a LAN request can never be the no-accounts admin (SEC-a).
5. Preconditions that must be live before LAN is on: H-5 (docs closed) and SEC-a.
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
| S1 | **Launch and backend status** (full-window card before the shell) | F-008, M-001, M-003, M-004, M-007, M-025 | Retry, Quit, Show log, Start anyway (second-backend), Open System Settings | "Starting the video engine…" (up to 60 s), "Another Sentinel Eye is already running" (SEC-c), "Port 18007 is in use by <process>" (AC-109), "Can't start the video engine" with last 20 non-secret log lines, "Local network access is off for Sentinel Eye" (M-007), "Restarting video engine" overlay | none (before sign-in) | Cmd-R retry |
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
| S18 | **Help, About, Licences** | F-011, B-003, M-015, M-016, D-10 | Keyboard Shortcuts window generated from the real binding table, Open Logs, Copy diagnostics, About (version, build, python/go2rtc/ffmpeg versions), Licences, Check for Updates (RA-D10) | - | all | Help menu, Cmd-? |
| S19 | **LAN access** (S13 "This Mac") | M-006, M-010, SEC-f | switch, URL, `.local` URL, QR, "Copy address" | disabled until an admin exists; "Local network access is off" | admin | - |
| S20 | **Data**: Import, Back up, Restore, Erase (S13 "This Mac" and File menu) | M-002, M-038, M-039, Q-11, Q-14 | Import existing data…, Back Up Sentinel Eye Data…, Restore from Backup…, Erase all Sentinel Eye data… (typed `ERASE`) | confirmations as M-038 (replaces settings, accounts, keys; backend stopped during the swap), fingerprint before/after | admin | - |

### 4.2 Menu bar (K-019, K-020; key equivalents proposed, Q-10, RA-10)

| Menu | Items (key) |
|---|---|
| Sentinel Eye | About, Check for Updates… (opens releases page), Settings… (Cmd-,), Hide/Quit (system, Cmd-Q stops the backend first) |
| File | New Window (Cmd-N), Save Snapshot (Cmd-S in Focus), Export Clip… (Cmd-E in Playback), Export Events as CSV…, Back Up… , Restore from Backup…, Import Existing Data…, Close (Cmd-W) |
| View | Layout > 1x1..2+8 (Cmd-Opt-1..9), Overview / All Cameras, Arrange Cameras (Cmd-Shift-E; plain `E`), Fit / Fill, Theme > Auto/Dark/Light, Zoom In (Cmd-+), Zoom Out (Cmd--), Actual Size (Cmd-0), Full Screen Ctrl-Cmd-F, Full Screen on > <display names>, Show Exports |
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
| Port in use | uvicorn exits at bind, or pre-flight bind fails | S1 "Port 18007 is in use by <process (pid)>" via `lsof -nP -iTCP:<port> -sTCP:LISTEN` | Retry / Quit | AC-109 |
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
| AC-003 | E-P3, Q-15, M-021, F-104 | **H-3.** `SENTINEL_VERSION=1.2.3`: manifest `app_version` is `1.2.3`; unset in a repo checkout: the `git describe` value; unset with no `ROOT/.git`: `"unknown"`, and a `git` placed first on `PATH` that creates a marker file is **never executed** (marker absent). Value `x y` or 65 characters is ignored with a warning that does not print it. `tools/test_export.py` passes unchanged and a produced package still verifies (signature over the same manifest structure) | UT (`tools/test_export.py` extended) |
| AC-004 | M-002, E-001 | **H-4.** Golden: for space-free paths `source_for(encrypted)` is byte-identical to today's string. For `sys.executable=/a b/python`, `RELAY=/a b/hikrelay.py`, `SETTINGS_FILE=/a b/settings.json` it is `exec:"/a b/python" "/a b/hikrelay.py" stream --settings "/a b/settings.json" --channel-id c1 --kind main --out {output}` (transcode appends ` --transcode`). A path containing `"` or a newline raises `ValueError` and `desired_streams` omits that stream. **IT:** the bundled `go2rtc` v1.9.14 runs a script located under a directory named `sp ace` via that exact string and the stream produces data | UT + IT |
| AC-005 | B-016, Q-16, M-006 | **H-5.** For each of `/docs`, `/redoc`, `/openapi.json` and for each of: viewer, operator, admin, no-accounts (via `none`), trusted-network bypass, anonymous: the response is never 200 and never contains `"paths"` or `"openapi"`; admin and no-accounts get 404; anonymous gets the gate's 302/401. `tools/test_auth_http.py` and `tools/test_security_headers.py` pass unchanged | UT |
| AC-006 | E-P2, E-004, M-005, Q-4 | **H-6.** `render_config` golden: unset gives `webrtc:\n  listen: ":8555"` exactly as before; `SENTINEL_WEBRTC_BIND=127.0.0.1` gives `listen: "127.0.0.1:<port>"`; `0.0.0.0` is accepted; the empty string means unset; every other value that is not an IPv4 literal (`localhost`, `::1`, `1.2.3.4.5`, `a b`) exits at import | UT |
| AC-007 | E-P1, M-011, Q-3 | **SEC-a hygiene (M100).** After `import appsecret` with a 43-character secret: `os.environ` has no `SENTINEL_APP_SECRET`; a child started by `subprocess.run(["env"])` does not list it; a secret of 31 characters exits at import with a message that does not contain it; the full stdout/stderr of the server, `sentinel.log`, `go2rtc.log` and every file under the scratch data dir (grep -r) never contain the secret after a session that exercised login, export and a failed auth | UT `tools/test_app_secret.py` |
| AC-008 | P-001, P-002, M-011 | **HTTP gate (M100).** Secret set, no accounts. Matrix over `{matching header, wrong header, empty header, header with trailing space, no header, header twice}` x `{GET /api/settings, PUT /api/settings (valid body, same-origin), GET /api/timeline/events, POST /api/auth/admin/users, GET /api/status, GET /api/auth/me, GET /, GET /docs}`: only the matching single header yields the admin principal (200/normal answers); all others: `/api/*` 401 `auth_required` except `GET /api/status` (`{"go2rtc":...}` only) and `/api/auth/me` (`{"auth_enabled":false,"via":"anon","role":null,...}`); `GET /` 302 to `/login?next=%2F`. A request with matching header **and** any header from `auth.PROXY_HEADERS` is anonymous. Each row is a separate `check()` so a mutant that flips any one comparison, branch or default fails | UT |
| AC-009 | W-001, W-005, M-011, P-002 | **WebSocket gate (M100).** Secret set, no accounts: `/ws?src=<valid>` and `/api/playback/ws?channel=<id>&start=<now>&speed=1` with a matching header on the upgrade are admitted (the handler proceeds to its normal checks); with no or wrong header the socket is accepted and closed with **4401** (never reaching `desired_streams` or the recorder). Verified with the Starlette test client against the real `_ws_admit`. `tools/test_ws_routes.py` passes with `KNOWN_WS_ROUTES` unchanged | UT |
| AC-010 | P-007, F-145, S-038, M-006, M-011 | **With accounts (M100).** Secret set, accounts exist: (a) a matching header with no cookie is anonymous (401 on `/api/*`, 4401 on sockets); (b) a valid session cookie works with or without the header; (c) `bypass_cidrs=["127.0.0.0/8"]` with `bypass_role=viewer`: a loopback request without a session is **anonymous** (bypass ignored for loopback peers), while a non-loopback peer in a listed CIDR keeps the bypass role; (d) a limited session still gets 403 `2fa_required`; (e) the header never changes the role of a session principal | UT |
| AC-011 | E-P1, P-001, P-007, X-009 | **Unset is unchanged (M100).** With the variable absent, `principal_for` returns for every cell of the matrix `{accounts on/off} x {cookie valid/invalid/none} x {peer loopback/LAN/in-bypass-CIDR} x {proxy header yes/no}` the same `(via, role)` as the unmodified function (the old implementation is kept as a reference inside the test); `tools/test_auth_core.py`, `tools/test_auth_http.py`, `tools/test_ws_routes.py` pass with no edits | UT |
| AC-012 | M-009, M-005, E-P1 | **go2rtc credential derivation (M100).** `HMAC-SHA256(key=secretBytes, msg="sentinel-eye/go2rtc-api/v1")`, base64url, first 43 characters, equals the committed vector in `tools/vectors/go2rtc_creds.json` in Python **and** in a Swift Testing test reading the same file; the rtsp label gives a different value; changing one byte of the secret changes both; the user name is `sentinel` | UT (Python) + UT (Swift) |
| AC-013 | M-009, M-005 | **Config rendering.** Secret unset: `render_config` output is byte-identical to the golden file captured from `main`. Secret set: `api:` and `rtsp:` blocks contain `username: "sentinel"` and the derived `password` (JSON-quoted) and, if the answer to SEC-b 2-ii requires it, the loopback-auth switch; the file mode is 0600 from creation (AC-017) | UT `tools/test_go2rtc_auth.py` |
| AC-014 | W-005, X-010, M-003 | **Backend's own go2rtc calls (M100).** With the secret set and a recording fake go2rtc HTTP/WS server that rejects requests lacking the right `Authorization: Basic`: `Go2rtc.up()` and `status()` succeed (and return the stream counts), `/api/status` reports `go2rtc:true`, and `ws_proxy` forwards an MSE session (`/ws?src=<valid>`) with the header attached; with a wrong password `up()` is false. Unset: no `Authorization` header is sent anywhere | UT |
| AC-015 | M-009, M-005, W-006 | **Rig probe (first failing test of the go2rtc-auth unit, M100).** Against the real bundled go2rtc v1.9.14 on the rig with the secret set: (a) `GET /api/streams` on the API port with no credentials from loopback is `401`; with the derived Basic credentials `200`; (b) RTSP `DESCRIBE rtsp://127.0.0.1:<rtsp>/t1_sub` without credentials is `401` and with them `200` and 5 s of RTP arrive; (c) an `exec:` stand-in source (ffmpeg `testsrc` -> `h264_videotoolbox` -> `-f rtsp {output}`) delivers a playable stream to an authenticated client; (d) the chained `ffmpeg:<id>_main#video=h264` source (AC-016) delivers video. If (a) or (b) cannot be made to fail unauthenticated, the unit stops and reports (SEC-b item 6) | IT (rig) |
| AC-016 | M-009, S-005, S-007, Q-5 | **argv (H-10).** Rig recorder password `rigpass-7f3a`, unencrypted, secret set, `_main_h264` being watched: `ps -ww -axo pid,args` of every pid in the guardian's tree never contains `rigpass-7f3a`; the generated `go2rtc.yaml` `_main_h264` value is `ffmpeg:<id>_main#video=h264...`; `_main` still carries `rtsp://u:p@...` only inside the 0600 config. Secret unset: the source string is byte-identical to today's. **MR:** `sudo -u _nobody ps -ww -axo pid,args` shows no password on a second account | IT (rig) + MR |
| AC-017 | M-009, F-103 | **H-9.** With `umask 0` and `Path.chmod` patched to raise, `Go2rtc._spawn` leaves `go2rtc.yaml` mode `0600` and key generation leaves `export_signing_key.pem` `0600` (never created wider); pre-existing wider files are repaired to `0600`; the signing key bytes and fingerprint are unchanged for an existing key | UT `tools/test_perms.py` |
| AC-018 | M-009, M-002 | **umask and tree modes.** With the guardian running the backend on the rig and a scratch data dir: after first start, a connection save, a thumbnail, an export, an enhance job (degraded path is fine) and a backup, `find <data> -type f` has modes in `{600,400}` and `find <data> -type d` has `700`; `stat -f %Lp` of `settings.json`, `auth.db`, `go2rtc.yaml`, `export_signing_key.pem`, `recorder_auth_failed.json` (induced by a rig 401), `recorder_login.lock` is `600`; a second local user (`sudo -u _nobody ls/cat`) gets permission denied | IT + MR (second user) |
| AC-019 | E-001, E-013, M-002 | The backend honours `SENTINEL_DATA=/tmp/.../Application Support/SentinelEye` (path with a space): settings saved, `auth.db` created, an encrypted-source relay launched by go2rtc reads `--settings` there (AC-004), export writes under it. Setting `SENTINEL_DATA_DIR` has no effect (a test sets only that and checks the default `ROOT/data` would be used, then removes it) | UT + IT |
| AC-020 | M-011, M-008 | **Port owner check (M100).** `PortOwnerCheck.isOwned(port, by: pid)` returns true only when the listening socket on `127.0.0.1:port` belongs to the guardian or a descendant, using `proc_listpidinfo` (fake process table in the unit test); the API client refuses to send `X-Sentinel-App` when it returns false and the UI shows AC-109; a squatter listening on the port before the backend starts never receives a request containing the header (a test listener records bytes) | UT (Swift) + IT |

### 6.2 Supervision, data, ports, LAN, bundle

| AC | Parity | Criterion | Verify |
|---|---|---|---|
| AC-101 | E-001, E-005..E-009, E-011..E-013, E-016..E-018, M-021 | **Clean environment.** `BackendEnvironment.make(...)` returns exactly the keys in section 1.6 for the given inputs; with a polluted parent environment (`SENTINEL_ADMIN_PASSWORD`, `SENTINEL_HWACCEL=cpu`, `SENTINEL_HWACCEL_RESOLVED`, `PYTHONPATH`, `PYTHONHOME`, `DVR_PASS`, `HIKRELAY_FFLOG`, `TZ`, `SENTINEL_DATA_DIR`, `PATH=/usr/bin:/opt/homebrew/bin`) none of them reaches the output; `PATH` is exactly `<bundle>/Contents/Resources/bin`; a `Process` launch of the bundled python with that environment cannot resolve `git` (`shutil.which("git")` is `None`). The bundle tree hash before and after a 5-minute run is identical (E-018: nothing written into the bundle) | UT + IT |
| AC-102 | E-002..E-004, E-012, M-004 | **Ports.** `PortPicker` returns a server port of 18007 and three distinct free loopback ports for go2rtc; none is in `{8007,1984,8554,8555,8081,1990,1994,8654,8656,8664,8665}`; with 18007 occupied it reports "busy" and does not pick another; uvicorn is invoked with `--host 127.0.0.1 --port 18007` (never via `SENTINEL_PORT`, which is absent from the environment) | UT |
| AC-103 | M-001, F-008, X-010 | **Start sequence.** Order asserted from `supervisor.log` with a fake backend: data dir created 0700, lock taken, probes clean, guardian spawned, `GET /api/status` polled every 500 ms until `go2rtc:true`, then the shell is shown. Not healthy within 60 s: the group is killed, S1 shows "Can't start the video engine" with a log tail that contains no secret, and Retry restarts | UT (fake server) + UI |
| AC-104 | M-003 | **Liveness.** Two consecutive failed probes (1 s apart) or `go2rtc:false` for 30 s trigger a restart; back-off sequence 1, 2, 4, 8, 16, 30, 30 s (virtual clock), reset after 30 s healthy; "Restarting video engine" is shown while down and cleared when healthy; go2rtc's own watchdog is not interfered with (a single `go2rtc:false` probe does nothing) | UT (virtual clock) |
| AC-105 | M-001, M-017 | **Guardian scenarios** (the four of SPIKE-4, run twice): Cmd-Q, SIGTERM to the app, SIGKILL to the app, SIGKILL to uvicorn with a fresh restart; each asserts all descendant pids dead within 15 s, ports free, and the intended mechanism line in `supervisor.log` (`signal`, `applicationShouldTerminate`, `pipe-eof` or `app-exit`, `backend-exit`) | IT (`test_lifecycle.sh` productised) |
| AC-106 | M-017 | **Orphan sweep.** Seeded with a stale `go2rtc` and `python3.14` whose executable path is inside this bundle, plus an unrelated `go2rtc` from another path: at launch the first two are killed (TERM then KILL), the unrelated one is untouched; a stale pid file is removed; nothing is killed if the process path is outside `Contents/Resources` | UT (fake process table) + IT |
| AC-107 | M-025 | **Single instance.** A second launch with the same data dir fails `flock` on `.app.lock`, activates the first instance's windows and exits within 2 s without spawning anything; `LSMultipleInstancesProhibited` is in `Info.plist`; after `kill -9` of the first app the lock is free for the next launch | UT + IT |
| AC-108 | M-004, M-025, F-008 | **Second-backend warning (before anything starts).** A listener answering `{"go2rtc":true,...}` on 127.0.0.1:8007 (or go2rtc `/api/streams` on 1984) makes the app show the SEC-c sheet **and spawn nothing** (no guardian process, no write to the data dir beyond the lock); "Check again" re-probes; "Start anyway" needs a second confirmation and writes a line to `supervisor.log`; with the listener gone the normal start proceeds. The probe runs before a recorder connection could be polled (asserted by a recording fake recorder that sees zero connections) | UT + IT |
| AC-109 | M-004 | **Port in use.** Server port 18007 held by another process: S1 shows "Port 18007 is in use by `<name> (pid N)`" (parsed from `lsof -nP -iTCP:18007 -sTCP:LISTEN -Fpc`), Retry re-checks, Quit exits; nothing is spawned; the app never kills the holder | UT (parser) + UI |
| AC-110 | M-005, E-P2 | **Loopback audit.** LAN off, rig running under the guardian: `lsof -nP -iTCP -sTCP:LISTEN -iUDP` restricted to the guardian's process tree lists only `127.0.0.1`/`::1` addresses (the WebRTC listener included); LAN on: the server and WebRTC listeners are on `*` and the go2rtc API and RTSP listeners are still loopback; turning it off again returns to loopback only | IT |
| AC-111 | M-024 | **Sleep and wake.** With a fake `NSWorkspace` notification centre: `willSleep` pauses health probes (no restart during sleep); `didWake` runs one immediate probe within 1 s, restarts the backend if dead, and posts a "reconnect" event that makes every Live tile and Playback socket reopen; the display-awake assertion is re-evaluated (AC-803). Real sleep: MR | UT + MR |
| AC-112 | M-007, F-063, F-165 | **Local Network denied.** `LocalNetworkProbe` maps `NWConnection` `.waiting(.posix(EHOSTUNREACH))`/`policyDenied` to state `denied` and any other failure to `unreachable`; `denied` shows "Local network access is off for Sentinel Eye" with an "Open System Settings" button (URL `x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork`), `unreachable` shows the F-063 wording; the state re-evaluates when the app becomes active and every 5 s; `Info.plist` contains `NSLocalNetworkUsageDescription`. Prompt text and the real errno: MR | UT + MR |
| AC-113 | M-002, M-009 | **Data dir creation.** Absent: created `0700`; present `0755` and user-owned: tightened to `0700` before spawn; a symlink, a directory owned by another uid, or a path under `~/Documents`, `~/Desktop`, `~/Downloads` or iCloud Drive: the app refuses to spawn and shows why (SPIKE-4: Python hangs there) | UT (temp dirs) |
| AC-114 | M-018 | **Egress audit.** (a) Static: a test fails on any URL/host literal in `mac/` sources other than loopback, RFC 1918 formats, `SEReleasesURL` (opened by `NSWorkspace`, not fetched) and licence text; no `Sparkle`, analytics or crash-reporting import (grep of `project.yml`, `Package.swift`, imports). (b) Dynamic: a 10-minute rig session with a `pf`/`lsof -i` capture shows connections only to loopback and the configured recorder/rig address; no DNS query is issued by the app process | UT + IT |
| AC-115 | M-016 | **Logs and diagnostics.** Help > Open Logs reveals `<data>` logs; "Copy diagnostics" output (versions, ports, state, last 200 log lines) is run through a redactor and a seeded test proves it removes: the recorder host and username, the recorder password, the verification code, the app secret, the derived go2rtc passwords, cookie values, `Authorization` headers, and any `rtsp://user:pass@` URL; log rotation at 10 MB with one `.1` generation still passes `tools/test_log_rotation.py` | UT |
| AC-116 | M-002, Q-11 | **Import.** From a scratch source dir: copies `settings.json`, `auth.db`, `avatars/`, `playback.db`, `recorder_auth_failed.json` (if present) and, only if ticked, `export_signing_key.pem`; the source tree's checksums are unchanged (copy, never move); refused while the SEC-c probe finds a running source backend; refused to overwrite an existing destination `settings.json` without the typed confirmation; the fingerprint before and after is shown when the key is imported; resulting modes are `600`/`700` | UT |
| AC-117 | M-038, B-020 | **Backup and restore.** Round trip on a scratch dir: archive contains exactly `settings.json`, `auth.db`, `avatars/`, `playback.db`, `export_signing_key.pem`; excludes `exports/`, `thumbnails/`, `enhance/`, `models/`, logs; created `0600`; the optional passphrase variant is not readable with a wrong passphrase; restore stops the backend, replaces the files, restarts, and bookmarks and `calibration_history` rows survive (row counts equal); different signing-key fingerprints are shown before and after | UT |
| AC-118 | M-039 | The Help page and README section list the exact paths, Keychain service names and preference domain to remove (checked by a test that reads the strings from the code constants); "Erase all Sentinel Eye data…" (if RA-14 approved) stops the backend, requires typing `ERASE`, deletes the data dir, the Keychain items and preferences, and leaves nothing under the data dir path | UT + MR (clean VM) |
| AC-119 | M-002, Q-14 | After first start `exports/`, `thumbnails/`, `enhance/`, `models/`, `*.log` carry `NSURLIsExcludedFromBackupKey` (`URLResourceValues`), and `settings.json`, `auth.db`, `avatars/`, `playback.db`, `export_signing_key.pem` do not | UT |
| AC-120 | M-006, F-140, F-145, P-001 | **LAN opt-in logic.** Table test of `LanAccess.canEnable(me)`: no accounts -> disabled with "Create an admin account first"; accounts but viewer/operator or limited -> disabled with "Only an admin can change this"; admin person -> enabled. Enabling restarts the backend with `--host 0.0.0.0`, no `SENTINEL_WEBRTC_BIND`; disabling restarts with `127.0.0.1`/`SENTINEL_WEBRTC_BIND=127.0.0.1`; at launch with the preference on and no accounts the app turns it off (notice) and `bypass_cidrs` is never written by the app | UT |
| AC-121 | M-006, M-010, M-028, F-087 | **LAN URL and web UI.** The address list contains the primary IPv4 and `<hostname>.local`; the QR decodes (Core Image detector in the test) to `http://<ip>:18007/`; with LAN on, an unsigned `curl http://<lanip>:18007/` returns the login page byte-identical to `web/login.html` (via redirect), `GET /api/status` returns `{go2rtc}` only, `/docs` is 404; the URL updates on `NWPathMonitor` change. A phone and a TV sign in and watch live; plain-HTTP Playback is unavailable and the note says so (MR) | IT + MR |
| AC-122 | M-010, M-021, E-017 | **Bundle layout.** `Contents/Resources/{app,web,bin/go2rtc,bin/ffmpeg,bin/ffprobe,python,guardian.py}` exist and are siblings as `settings.ROOT` requires; `ffprobe` is next to `ffmpeg`; no `.env`, `data/`, `.git`, `git` binary or `*.pem`/`*.db` inside the bundle; `app/` and `web/` equal `git ls-files app web`; `otool -L` scan shows 0 references outside `/usr/lib`, `/System` and `@loader_path` (SPIKE-3 check) | UT (script) |
| AC-123 | M-022 | `codesign --verify --deep --strict` passes before and **after** the app has run 5 minutes; hardened runtime on; entitlements are exactly `com.apple.security.cs.disable-library-validation` (the only one SPIKE-3 found necessary; the app is not sandboxed, so no network entitlements) and, only if D-11 (a) lands with numba, `com.apple.security.cs.allow-jit`; `spctl` result is recorded (expected rejected: not notarised, D-09) | IT |
| AC-124 | M-019, E-007, E-008, F-053 | With VideoToolbox encode forced to fail (`SENTINEL_HWACCEL` is never set; the test uses a fake `ffmpeg` that fails the self-test) `/api/status` `hwaccel` is not `videotoolbox` and the app shows "This Mac can't encode video with VideoToolbox, so converted HD streams are unavailable"; the app never sets `SENTINEL_HWACCEL=cpu` and the bundle has no `libx264` (`strings`/`ffmpeg -encoders` check) | UT + IT |
| AC-125 | M-015 | About shows app version, build, and the versions read from the bundle (`python3.14 -V`, `go2rtc -version`, `ffmpeg -version` first line); Licences lists go2rtc (MIT), ffmpeg (LGPL 2.1+, version, source-offer link to the pinned tarball and `build-ffmpeg.sh`), CPython and each package in `requirements.txt` with its licence, `qrcode.js`, `video-rtc.js`; a test compares the package list with `requirements.txt` | UT + SS |
| AC-126 | (errors section) M-002 | **Disk full.** `DiskSpaceMonitor` (fake `statfs`): below 1 GiB shows the warning banner, below 100 MB blocks starting an export with the reason, back above 2 GiB clears; export `error` texts from the server are shown verbatim | UT |
| AC-127 | M-030, M-032 | **Display changes.** With fake screens: removing the display a window is on moves it to the main display and clamps the frame inside the visible area; a full-screen window on the removed display exits full screen first; the stored display id is replaced by main; adding it back does not move the window | UT + MR |

### 6.3 API client, sign-in, accounts, roles, shell

| AC | Parity | Criterion | Verify |
|---|---|---|---|
| AC-201 | F-160, X-010, M-011 | **API client.** An ephemeral `URLSession` (no shared cookie storage, no disk cache); every request carries `X-Sentinel-App`; the session cookie is added from the Keychain as a `Cookie` header, never via `HTTPCookieStorage`; no `Origin` or `Referer` header is sent; `APIError` carries `status`, `code` (`auth_required`, `2fa_required`, `forbidden`, `cross_site`, `rate_limited`) and `detail` (a string, or `field: msg; field: msg` joined from a validation array); 401 `auth_required` raises "signed out", 403 `2fa_required` raises "enrol", `Retry-After` is parsed for 429 | UT (URLProtocol fake) |
| AC-202 | B-002, F-008, F-009, F-024, P-001, P-002, R-035 | **Launch decision tree (`me`).** `{auth_enabled:false, via:"none", role:"admin"}` -> shell with the sign-in-off state; `{auth_enabled:true, via:"session"}` -> shell; `{auth_enabled:true, via:"anon"}` -> S2; `{auth_enabled:false, via:"anon"}` -> "This backend isn't accepting this app" error (no role assumed); network error, timeout, 5xx, malformed JSON -> F-008 "Can't reach the server" with the error and Retry, **never admin**; a stored Keychain cookie that is rejected is deleted and S2 shown | UT (table) + UI |
| AC-203 | F-020, F-026, R-036 | Empty username or password: "Enter your username and password." with no request; 401 "Wrong username or password" selects the password field; 429 shows "Too many attempts; try again in N s" with a live countdown from `Retry-After`, the button disabled until 0; 409 "Sign-in is off" returns to the shell; the request body is `{"username","password","remember":true}` | UT + UI |
| AC-204 | F-021, R-037 | 2FA step: field accepts 6 digits (and a `xxxx-xxxx` recovery code after "Use a recovery code"); a 401 whose detail contains "start again" returns to step 1 with the message; "That code isn't right" stays; 429 as AC-203 | UT + UI |
| AC-205 | L-016, F-045, R-038, M-008, M-011 | **Session storage (M100).** After login/bootstrap the `se_session` value is stored as a generic-password Keychain item (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, service `com.sentineleye.session`, account `session`) and **never** in UserDefaults, files, logs or `HTTPCookieStorage`; sign-out calls `POST /api/auth/logout`, deletes the item even if the call fails, and closes sockets; a `Set-Cookie` refresh replaces the stored value; a launch with no item and accounts present shows S2; two item reads return the same value (idempotent); a test greps UserDefaults, the data dir and logs for the token | UT (fake Keychain) + IT |
| AC-206 | F-010, P-008, B-013, R-043, R-044 | **Forced 2FA.** `limited:true` opens S3; Esc, Cmd-W, scrim click and interactive dismissal do nothing in both the enrol step and the recovery-codes step; "Sign out" works; after "I saved them" `me` is re-fetched and the shell opens (no relaunch); every other API call while limited is 403 `2fa_required` and shows S3 again | UT + UI |
| AC-207 | F-040, P-006, P-007 | Account page shows the right variant for each `me`: `none` (sign-in off, admin gets "Turn on sign-in"), `bypass` ("Trusted network … with <role> access", "Sign in"), device ("<label> — Paired screen · <Role>", nothing else), person (full page) | UT + UI + SS |
| AC-208 | F-041, F-175, R-040, R-041, R-042, X-003 | Profile editor: rename needs the current password ("Enter a username", "Enter your password to change your username" focus the field); rename then avatar order; photo: chosen image is square-cropped, downscaled to ~256 px JPEG and `<= 400 000` bytes before upload (a 4000x3000 PNG fixture); 422 "That photo couldn't be read" shown; avatar fetched with the session; toasts "Profile updated" / "Nothing to change" | UT + UI |
| AC-209 | F-042, F-176, R-039 | Change password: "Enter your current password", "The new password needs at least 10 characters" (9 chars rejected locally, 10 accepted), 400 "The current password isn't right" shown, success toast "Password updated — your other devices were signed out." and the stored cookie still works (this session is kept) | UT + UI |
| AC-210 | F-043, F-174, F-177, R-043..R-046 | Two-factor manager: enrol shows QR from the `otpauth://` URI (decodes back in the test) and the secret in groups of 4; confirm shows recovery codes once with Copy ("Copied") and Download (`sentinel-eye-recovery-codes.txt` via save panel); disable asks the confirm text and shows the server's 409 "Two-factor authentication is required for admins"; toast "Two-factor authentication is off." | UT + UI |
| AC-211 | F-044, F-143, R-047..R-049 | "Signed in on" lists sessions with "This device", "Active now"/"Last active …", IP; per-row Sign out (404 "No such session" handled); "Sign out everywhere else" shown only with more than one other session and toasts "Signed out N other session(s)." with correct singular/plural; admin also sees paired screens with Remove ("Screen removed.") | UT + UI |
| AC-212 | F-045, F-007 | Account menu variants (auth off, trusted network, person, device) have exactly the items and wording of F-007; Sign out returns to S2 and Keychain is empty (AC-205) | UI |
| AC-213 | F-001, F-002, F-003, F-006, F-111, P-003, P-004, P-005, P-013, K-020, B-008 | **Role matrix.** For viewer, operator, admin, device-viewer and bypass-viewer: destinations enabled/locked, locked tooltip and F-002 toast wording ("Playback needs an Operator or Admin account — ask an admin to change your role."), Exports button, Bell, bookmark buttons, "Open in Playback", layout picker persistence, Settings panes, model Download buttons, menu items (K-020) each match the table of P-003..P-005; a viewer opening a deep link to Playback/Events is bounced to Live with "Your account can watch live only; ask an admin for more access"; a viewer's layout/arrangement changes are kept locally (RA-10) and never produce an error toast | UT (matrix) + UI |
| AC-214 | F-004, C-012 | Typed `Route` values and `sentinel://` URLs round-trip: `live/<id>`, `playback/<id>/<epoch>`, `events`, `settings/<tab>`, `account`; unknown ids and unknown tabs fall back to the destination root; a bell/event row whose channel number matches no camera shows "Channel <n>" with the action disabled | UT |
| AC-215 | F-005 | Leaving Settings with edits (switching pane, closing the window, Cmd-Q) asks "Discard changes?"; Cancel stays on the pane; Discard continues; no prompt without edits | UI |
| AC-216 | F-011, B-003, K-009 | `?` and Help > Keyboard Shortcuts open the overlay window; its rows are generated from the same `KeyBindingTable` the app dispatches from (test: every binding in K-001..K-016 appears, none that is not bound appears, `?`, `/`, timeline, trim and enhancer keys included, the text "Works on any Live or Playback screen." is absent); Esc or `?` closes | UT + SS |
| AC-217 | W-007, R-038 | A WebSocket closed with 4401 or an HTTP 401 `auth_required` during a session closes all sockets, deletes the Keychain item, shows S2 within 2 s; re-signing in restores the previous route | UT + IT |
| AC-218 | F-012, F-172..F-186 | **Toast catalogue.** A table-driven test holds all 88 call sites as `(id, kind, ms, text, source)` rows (data checked into the test, with the `grep -rn 'toast(' web/js` count as a comment) and asserts the Mac `ToastCenter` produces the same text and kind and duration for each triggering event; newest first, at most 3 visible (older removed), click dismisses and runs its action, default 4200 ms; F-179's H.265 wording is the one intentionally absent row; the Mac wording variants of F-053/F-165 are listed in the same table | UT |
| AC-219 | F-013, K-010 | Confirm (danger variant) and bookmark editor (title, note, severity) are system sheets: Esc closes the innermost, Tab is trapped, Return submits the title field, focus returns to the invoking control | UI |
| AC-220 | F-014, S-025, M-035 | Theme Auto/Dark/Light sets `NSApp.appearance` (nil/darkAqua/aqua) for every window and persists via `PUT /api/display` (operator+) or locally (viewer) | UT + SS |
| AC-221 | F-063, F-069, F-088, F-161, P-010, R-009, R-005 | **Recorder notice.** State mapping table over `/api/status` payloads (anonymous, viewer, operator, admin; healthy, unreachable, rejected): the exact F-063 wordings incl. "Ask an admin to fix it." for non-admins, buttons "Try again" and "Settings" (admin) and "Status"; dismissal per launch; suppressed on Live when every tile is streaming; "Try again" calls R-005 and toasts "Trying the recorder again…", re-polls after 8 s; viewers never see an error string or address (P-010) | UT + UI |
| AC-222 | P-010, X-010, M-003 | `StatusModel` decodes the three payload shapes (anonymous `{go2rtc}`, non-admin, admin) without failing on missing keys, and exposes `recorder` health to non-admins only as yes/no | UT |
| AC-223 | P-011, R-003, B-009 | `Settings` decoding handles the redacted connection (`{channel_zero, configured}`) for non-admins; the app never writes the admin's connection block to disk, logs or UserDefaults outside `settings.json` (test greps); channel path overrides are shown only to admins | UT |
| AC-224 | R-001..R-067, X-001..X-012 | **Route manifest.** `tools/dump_routes.py` (new, read-only, imports `server`) writes `mac/SentinelCore/Tests/Fixtures/routes.json` with method, path, gate role (from `required_role`) for all 67 routes plus the 2 WebSockets; a Swift test asserts: every route the app calls (the `Endpoint` enum) is in the manifest with the same method and role; every manifest route is either an `Endpoint` case or on the list of routes the app does not call (`/login`, `/pair` page routes R-001, R-002, `/api/timeline/calibration` R-014, `pair/start` R-050, `pair/poll` R-051); the fixture is regenerated in CI and the diff must be empty | UT (Python + Swift) |
| AC-225 | C-001..C-012, S-010, S-011 | **Channel identifiers.** `ChannelMap` translates only through the current `settings.channels`: events/coverage/bookmark-GET/CSV by number; bookmark POST, export POST, playback WS, `chan0_*` by our id; the response numbers of POST bookmarks are mapped back; a test with channels `[{id:"x9",channel:3},{id:"c3",channel:7}]` proves nothing is derived from `"c"+n`; duplicate numbers (server allows them) map events to the first match (C-011); thumbnails use the first configured channel with that number | UT |
| AC-226 | F-141, R-053..R-058, P-012, M-014 | Accounts table and actions with the server's strings: role change "Role changed", add "Added <username>", validation "Enter a username and a password of at least 10 characters", reset 2FA confirm, disable/enable toasts, delete confirm "They are signed out everywhere. Their bookmarks keep their name.", set password dialog "New password for <user>" (min 10, "They're signed out everywhere and use this from now on."); the last admin's demote/disable/delete are pre-disabled and, if forced, the 409 "That's the last admin: add another admin first" is shown | UT + UI |
| AC-227 | F-030..F-033, F-142, F-147, R-052, R-060..R-062, M-012 | **Pairing approval.** Code field normalises `abcd efgh`, `abcd-efgh`, `ABCDEFGH` to `ABCD-EFGH` and rejects characters outside `ABCDEFGHJKMNPQRSTUVWXYZ23456789`; name max 64; access cards Watch live (viewer, default) / Watch and review (operator); empty -> "Enter the code and a name for the device."; 404 shows "That code is wrong or has expired; get a new one on the TV"; success shows "<name> is paired — …" with "Back to Sentinel Eye" and "Pair another"; sign-in off shows the F-032 state with "Open Settings"; non-admin shows "Ask an admin"; devices list Rename/Remove with the confirm text; a code is valid for 600 s, max 5 outstanding per IP (backend, tests exist) | UT + UI |
| AC-228 | F-143, R-059, R-063, R-064, M-013, X-002 | Session management lists every session (user or device label, client, IP, last active, "remembered", "this device"), Sign out one (404 handled), Sign out all of a user (R-059, new use), "Sign out everywhere else" (R-049); revoked sessions disappear after refresh | UT + UI |
| AC-229 | F-144, F-145, R-065, R-066, S-037..S-042, P-007 | Sign-in rules form: ranges validated locally (hours 1..720, days 1..365), `bypass_role` only viewer/operator, CIDR list parsed one per line, server 422 text shown, `warnings` (loopback overlap) rendered; saved with one "Saved" toast; when LAN is on and `bypass_cidrs` is non-empty the SEC-f 6 warning shows | UT + UI |
| AC-230 | F-146, R-067, B-007 | Activity log shows the last 100 rows with When/Who/What/From; the label map includes the three added labels "Edited a bookmark" (`bookmark.update`), "Exported events as CSV" (`events.export_csv`), "Cancelled an export" (`export.cancel`) and a test asserts every action string emitted by `app/` (`grep -rn 'audit(' app`) has a label | UT |
| AC-231 | F-140, R-054, M-006, P-001 | "Turn on sign-in" with sign-in off: username default `admin`, password >= 10, matching confirmation ("The password needs at least 10 characters", "The passwords don't match"), confirm text "Turn on sign-in? Every device will need to sign in (or be paired). You'll stay signed in here as <user>."; the response cookie (remember true) is stored in the Keychain; the app's next `me` is `via:"session"`, `role:"admin"` and the header alone no longer grants anything (AC-010) | UT + IT |
| AC-232 | F-161, M-023, X-011, L-006, R-034 | 503 handling: bodies equal to `TZ_UNKNOWN` or `recorder_guard.MESSAGE` put the affected view into `time-unknown` or `recorder-locked` (not a generic error), retry every 5 s, and clear on success; `GET /api/timeline/tz` `ready:false` blocks Playback/Events/CSV/export actions; the cached `recorderUtcOffsetMinutes` (L-006) is used for display only while `ready` was previously true, is refreshed from the server, and is never defaulted when absent (nil -> waiting state) | UT + UI |
| AC-233 | NA-015, B-010, Q-9 | **Reset sign-in (RA-09).** S2's "Forgot password? Reset sign-in…" first requires the macOS user to authenticate (`LAContext` policy `deviceOwnerAuthentication`; a test double proves the action never runs on failure or cancel), then stops the backend, runs `python3.14 -I -B Resources/app/auth.py list-users` against the data dir (with `SENTINEL_DATA`) to list accounts, and for the chosen user sends the new password (>= 10 characters, typed twice) **on stdin** to `auth.py reset-password <user>` (the password never appears in argv, env or logs; the CLI's non-tty branch reads stdin); optional "Turn off two-factor for this account" runs `disable-2fa`; the backend restarts and the app returns to S2. "Turn on sign-in" shows the Mac recovery sentence instead of `python app/auth.py ...` (B-010) | UT (fake runner, argv/stdin assertions) + IT (scratch data dir) |

### 6.4 Live

| AC | Parity | Criterion | Verify |
|---|---|---|---|
| AC-301 | W-006, D-02 | **RTSP client.** Against a scripted fake RTSP server: DESCRIBE/SETUP (TCP interleaved)/PLAY of `rtsp://127.0.0.1:<port>/<id>_sub`; answers a 401 Digest or Basic challenge with the derived credentials (AC-012; the password never appears in the URL or logs); parses SDP for H.264/H.265 (`sprop` sets optional: in-band parameter sets handled); tolerates RTCP and keep-alives; teardown on cancel closes the socket. W-005 (the `/ws` MSE proxy) is not used by the app and stays covered by AC-014/AC-009 | UT + IT (rig) |
| AC-302 | W-006, M-020 | **Depacketizer.** Vectors for H.264 (single NAL, STAP-A, FU-A) and H.265 (single, AP, FU): output access units are byte-identical to the fixture; a sequence gap drops the access unit and waits for the next keyframe; a stream with only in-band parameter sets builds a format description | UT |
| AC-303 | F-053, M-019, M-020, S-022 | **Decode.** H.264 uses a hardware `VTDecompressionSession`; H.265 uses software by default (hardware only through the per-recorder toggle, default off); a hardware session that reports `n` decode errors in 2 s, or no output for 2 s while input flows, is recreated in software and the tile shows `wait` meanwhile (fake decoder drives it); `display.main_codec` default stays `h264` (server-converted) and the app never persists an HEVC flag; rig: 16 tiles x 25 fps for 60 s, 0 dropped, 0 errors. Real DVR H.265 behaviour: MR | UT + IT + MR |
| AC-304 | F-164, F-166, F-069 | **Tile status machine.** `status(now, lastMove, born)`: `live` when frames advanced within 6 s; `off` only when `now-lastMove > 6000 ms` **and** `now-born > 8000 ms`; otherwise `wait`; vectors at 5.999/6.001 s and 7.999/8.001 s. Reconnect: when not live and no frame for more than 12 s and not reconnected in the last 12 s -> reconnect (repeat every 12 s); a pending HD/SD switch with no picture after 30 s is dropped (keeps the current stream, toast "<camera>: the HD stream could not be started. Keeping the current stream."); reconnect immediately on `didWake`/app activation; go2rtc killed with 16 tiles: first tile back within 2 s and all within 4 s, back-off 0.25/0.5/1 s then 2 s (rig) | UT (virtual clock) + IT |
| AC-305 | F-165 | **Veil messages.** `ErrorBucket(error)`: none -> "Connecting…"; containing `codecs not matched`/`h265`/`hevc`/`hvc1` -> "This Mac can't play this camera's video format"; `timeout`/`timed out`/`unreachable`/`refused`/`no route`/`network` -> "Can't reach the camera — retrying"; `auth`/`401`/`unauthorized` -> "The recorder rejected the login"; else "Connecting…"; `off` shows "No signal — retrying" (tooltip: the raw error, else "The camera is not responding — retrying"); hidden when `live`; the HD/SD badge and "Loading HD…/SD…" | UT + SS |
| AC-306 | F-050, S-020, R-006 | **Layouts.** `LayoutMath` returns the exact tile rectangles for each of `1x1 2x2 3x2 3x3 4x3 4x4 1+5 1+7 2+8` for a 1600x900 container (golden file ported from `web/js/layouts.js` output); changing the layout calls `PUT /api/display` (operator+) and a viewer's change is local only; the saved default applies at launch | UT |
| AC-307 | F-051, S-024, K-001 | Paging: Previous/Next, indicator "page x of y" only when more than one page, Left/Right keys, auto-rotate every `rotate_seconds` (0 off; 1..9 normalised to 10 by the server; 10..600) with pause/resume, rotation is a cut under Reduce Motion, paging keys `1`-`9` open the Nth tile of the current page | UT + UI |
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
| AC-319 | F-065, F-168, F-169, K-001 | Full screen is macOS full screen (own Space); chrome auto-hides after `max(500 ms, display.controls_autohide_sec)` (setting 1.0..10.0, default 2.6) in Focus, replay, expanded wall and expanded Playback; Playback keeps controls while paused or a sheet/ROI/trim is active; any pointer motion, key or VoiceOver focus shows them; exit controls named "Exit expanded view", "Exit full screen", "Close instant replay"; Esc leaves the expanded view when not in native full screen and no overlay is above; Reduce Motion: cut | UT (delay fn) + UI |
| AC-320 | F-067 | Empty states with the exact copy and buttons for: admin without a recorder ("No cameras yet — Add your recorder's address to start watching." + "Add recorder", "Open settings"), non-admin without a recorder ("No recorder yet — An admin needs to connect the recorder before the cameras show up here."), recorder without enabled channels ("No cameras yet — Add or enable channels to start watching." + "Manage channels" for admin) | UI + SS |
| AC-321 | F-068, B-014, Q-17, R-004, R-007, R-008 | **Onboarding.** Steps and copy as F-068. On a fresh data dir (8 seeded placeholders `c1..c8`, "Camera n", empty paths) and a recorder reporting channels `{1:"Front", 2:"Yard", 9:"Gate"}`: result channels are `c1:"Front"`, `c2:"Yard"` (ids kept), a new channel 9 "Gate", placeholders `c3..c8` removed, `display.order` cleaned; a renamed or path-overridden channel `c4` is untouched even if the recorder lacks channel 4; discovery returning nothing keeps all placeholders and says so; the settings saved via `PUT /api/settings` pass the server validators; no secret in logs | UT + UI + MR |
| AC-322 | F-167, B-017 | Toolbar summary "N cameras · page x of y" (singular "1 camera"; page part only when pages > 1) refreshed every 15 s; no wall-clock is shown; any absolute time shown next to camera data is recorder time (AC-811) | UT |

### 6.5 Playback

| AC | Parity | Criterion | Verify |
|---|---|---|---|
| AC-401 | W-001, W-008, F-088, D-03 | **Client against the real handler (U-03).** `tools/mac_playback_fixture.py` starts the **real** `server.playback_ws` with `hikrelay.RtspClient` faked (pattern of `tools/test_playback_feed.py`), a scratch `SENTINEL_DATA` with calibration rows and the secret enabled; the Swift `PlaybackSocket` observes: not signed in -> accept + close 4401; role too low or limited -> 4403; bad start/speed -> 1008 "Invalid start time"/"Invalid speed"; recorder blocked -> `error` JSON then close; unknown channel / uncalibrated -> handshake refused (HTTP 403, no code) -> retry every 2 s up to 30 times then "can't open"; normal end -> close 1000 treated as feed ended; max message size >= 64 MiB; header and cookie sent on the upgrade, no `Origin` | IT |
| AC-402 | W-002, W-003, W-004 | **Message codec (M100 for the frame parser).** Binary: byte 0 key flag, bytes 1-8 big-endian float64 epoch seconds, rest Annex-B; table of malformed frames (short, NaN time) rejected; JSON: `playing` (scale), `segment`, `feed` (`refused`), `queued`, `error`; unknown types ignored; outgoing `seek`, `speed`, `hold`, `resume` serialise exactly as `wcplayer.js`; `speed` is not sent for viewers | UT |
| AC-403 | F-075, W-001 | **Master clock (M100).** All 56 cases of `tools/test_masterclock.mjs` are exported by a script to `tools/vectors/masterclock.json` (new, derived from the Node test) and the Swift port produces the identical frame choice, pane status (`off/connecting/gap/starved/decoding/ok`), waiting/restart (>= 1 s buffered) and gap-jump results, same case names in the same order (`diff` of the two outputs is empty); `EPS` 2 ms, `GAP_S` 2 s; shown-only-if `t > newest + 1 µs` | UT |
| AC-404 | F-074, F-075, D-03 | **Feed plan.** Vectors from `feedPlan` with the deliberate change: bytes counted for hold are those **ahead of T** only; hold above 14 s ahead, resume below 9 s, boost below 4 s, steady 2x between 4 and 8 s, hold when ahead-bytes > 48 MB; `maxSpeedFor(panes)` = 16/panes snapped down to a nice speed (1 -> 16, 2 -> 8, 3 or 4 -> 4); a 4-pane 4x simulation with 4 Mbit/s feeds reaches effective speed within 2 % of 4.00x with 0 waiting ticks (the web rule gives 1.22x, kept as a negative test) | UT |
| AC-405 | F-073, F-083, F-071 | **Seek.** A new socket per seek that needs new footage; panes covering `T..T+1` are reused; a paused seek lands on the exact frame `<= T` once all panes are `ok` (10/10 on the fake); frames before `display_from` are pre-roll (derived `t < display_from`), decoded but not shown past T; `display_from < seekTarget - 1` moves the clock back; the 2 s `shownIndex` rule; frame step uses the focus pane's neighbour frame time (waits up to 3 s for a next frame) and re-opens just before when stepping back beyond the buffer; progress shown for seeks (up to 50 s of pre-roll) | UT + IT |
| AC-406 | F-083 | Time labels come from the server frame time and `time_source`; `anchor` (or `approx`) shows "≈" before the time and the tooltip/VoiceOver value "Approximate time — no clock calibration covers when this was recorded. The clock in the picture is the reference."; pre-roll frames are labelled with their true time; the app never computes a label from a nearest calibration (no calibration data is fetched, X-001) | UT |
| AC-407 | F-170, F-163, F-084, R-016 | Pane veils and status line: `starved`/`decoding` while the clock waits -> "Buffering — waiting for this camera's footage to reach the others"; `gap` -> "No recording at this moment"; `ok` nothing; connecting, queued, error drawn by pane state; bar status "paused", "playing" or "Buffering <names>" (names from settings, fallback "Camera <channel>", else "Buffering…"); `queued` shows "waiting for a recorder session" and the pool pill from `GET /api/playback/pool` ("The recorder's shared playback-session budget is full") | UT + UI + SS |
| AC-408 | F-070, F-071, C-006 | Up to 4 cameras chosen from chips in `display.order`, 5th refused with an explanation; default start 180 s before now; deep link `playback/<id>/<epoch>` starts there; no enabled cameras -> "No cameras — Enable a channel in Settings first." with "Open settings"; sockets use **our ids** of enabled channels only | UT + UI |
| AC-409 | F-072, R-010, C-002, M-042 | Day stepper and date/time picker work in **recorder-local** time using the recorder offset; coverage dots from `GET /api/timeline/coverage?channel=<number>&from_day&to_day`; 422 handled; DST-transition days and a Mac zone different from the recorder's (UTC+05:30 vs Mac UTC-08:00 fixtures) produce the right instants; time-unknown -> waiting state | UT |
| AC-410 | F-073, F-074, K-004, K-005, B-001 | Transport: play/pause, frame -/+, -/+10 s, previous/next event, Jump to now; speeds `0.125..16` greyed above the budget with toast "Playing at N× — the recorder can't go faster with N cameras."; `Shift+Digit1..6` are matched by **key code** (18,19,20,21,23,22) so they work on US, UK, German and French layouts (table test of key code -> action) with -5/-10/-30 s and +5/+10/+30 s | UT + UI |
| AC-411 | F-076, K-006, K-014, B-018 | **Timeline geometry.** Pure functions for time<->x mapping, zoom anchored at the cursor (factor 1.8), pan, coverage and event lane layout, visible-span steps `max(1, round(span/100))` s for arrows, x10 with Shift, half-span for PageUp/PageDown; the seek is sent after keys pause (debounce) not per repeat; `Home`/`End` unbound; legend; Reduce Motion: no animated zoom | UT + UI + SS |
| AC-412 | F-077, L-011 | **Skip empty.** Port of `eventspans.js`: all vectors of `tools/test_eventspans.mjs` exported to `tools/vectors/eventspans.json` pass; toasts "Skipped <len> with no events." (at most once per 6 s), the two "straight through" messages, on/off toasts; 8 s grace after a deliberate seek; persisted as `skipEmpty` | UT |
| AC-413 | F-078 | Previous/next event seeks a few seconds before the nearest event using `order=asc` for the forward look; toasts "No earlier events on the selected cameras.", "No later events on the selected cameras.", "No later recorded events yet.", failure "Couldn't look up events"; jump confirmation "<Kind> · <camera> · hh:mm:ss" | UT + UI |
| AC-414 | F-079, F-094, P-009, B-006, R-018..R-020 | Bookmarks list (L): edit title/note/severity (PATCH), delete with confirm; Edit/Delete offered only when allowed (admin, or session user whose id equals `author_user_id`; the app fetches `GET /api/bookmarks` data to know); a 403 text "Only whoever made this bookmark, or an admin, can change it" and a 404 "Unknown bookmark" are shown verbatim; toasts "Bookmark updated.", "Bookmark deleted.", failures per F-173 | UT + UI |
| AC-415 | F-080, F-081, B-015, K-007, K-015, R-021 | **Export clip UI.** Trim handles snap to whole seconds, arrows nudge 1 s, exact start/end fields; > 2 h disables Export with "Up to 2 hours per export"; packages Signed (default) / Plain; the **keyframe note** appears beside the Start handle and in the finished state with the first-frame time read from the signed manifest when the package is signed; multi-clip list with "Add to clips" ("Added to clips (N pending)."), Clear all, per-row remove, "Export all (N)"; cancel releases the job (`DELETE`); request body uses our ids; 422/429/503 messages verbatim; status text "Export continues in the background — it downloads when ready." | UT + UI + MR |
| AC-416 | F-085, R-015 | Retention: footage within 3 days of roll-off shows a dismissible warning (per launch); Export shows "The start of this range has already been overwritten by the recorder." / "The recorder will overwrite this footage …"; unknown retention (null) shows nothing | UT |
| AC-417 | W-004, M-020 | Playback decode: H.264 and H.265 Annex-B to AVCC/HVCC conversion (parameter sets from keyframes, start codes stripped, 4-byte lengths, AUDs dropped); a keyframe with new parameter sets rebuilds the session; hardware 4 x H.265 1080p at 4x within the spike's CPU envelope (< 100 % of a core) and software fallback; decoded frames capped at 48 per pane with an 8-frame step-back window (RSS < 600 MB in a 4x run) | UT + IT |
| AC-418 | F-082 | The Enhance button is enabled only when paused and a decoded frame exists ("No decoded frame available to enhance yet." otherwise) and sends the focus pane's frame (1..11 selected frames, base64 PNG) with the optional ROI | UT + UI |
| AC-419 | F-075, D-03 | Receive loop never blocks: a 4 x 4 Mbit/s fake feed with the main queue stalled for 3 s loses no frame; decode and store run off the main queue; presentation is driven by a display link (60 Hz tick, frame choice recomputed per tick) | IT |
| AC-420 | F-168, F-169 | Playback expanded view auto-hide policy as AC-319; controls stay while paused | UT + UI |
| AC-421 | F-086 | Picture adjustments apply to all panes; per-pane "Enlarge"; Fit toggle; Full screen | UI |

### 6.6 Events, bell, exports

| AC | Parity | Criterion | Verify |
|---|---|---|---|
| AC-501 | F-090, C-001 | Filters: cameras (>= 1 stays on, "Select all"), kinds as chips (`line` also queries `intrusion`; >= 1 on), presets Today (recorder-local midnight), 24h (default), 7d, Custom with "The end has to be after the start." and "Show events"; query uses recorder channel **numbers** and `start_utc`/`end_utc` | UT |
| AC-502 | F-091, R-011 | Paging: 200 per page newest first, `before=<start_utc>,<id>` keyset (rows with equal `start_utc` neither skipped nor duplicated: fixture with 450 rows sharing 3 timestamps), "Load more" and infinite scroll, footer "N shown · that's all" or "M of N loaded match"; the response is decoded as a bare array; look-ahead uses `order=asc` | UT |
| AC-503 | F-092, F-162, X-005, L-008, R-013 | Cards/list with thumbnails: at most 2 thumbnail requests in flight; a failed thumbnail marks the card `failed` without a toast; "Show thumbnails" persisted (`eventsShowThumbnails`); date labels "Today · 23:50:28", "Yesterday · …", "Oct 1 · …" in recorder-local time; roll-off tag "Footage overwritten"/"Overwritten <phrase>" | UT + UI + SS |
| AC-504 | F-093, K-008 | Search filters loaded rows (all words must match camera, kind, bookmark title/note/author, time); `/` and Cmd-F focus it; Esc clears; "No matches — Nothing loaded matches “<text>”." | UT + UI |
| AC-505 | F-094, F-097, F-098 | Row actions: "Open in Playback" starts 3 s before the event, disabled with "This camera is not enabled"; Delete only when allowed (AC-414) with the exact confirm text; empty-state copy; narrow window moves filters to a sheet with a count badge | UI + SS |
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
| AC-610 | R-005, F-063 | Lockout flow on the rig: induce a 401 from the rig recorder, the breaker trips (`recorder_auth_failed.json`), the banner appears for all roles with role-appropriate text, **the app issues zero recorder logins of its own**, "Try again" (admin) clears and re-logs once; saving a changed connection clears it. Mutation target 100 % for any app-side code that decides blocked/clear (`RecorderHealth`) | UT (M100) + IT |
| AC-611 | S-001..S-042 | **Settings contract.** `tools/dump_settings_schema.py` writes `mac/SentinelCore/Tests/Fixtures/settings_schema.json` (field names, types, ranges, defaults from the pydantic models and `auth.CONFIG_DEFAULTS`); Swift `Codable` models decode `settings.json` fixtures (full, redacted, 8-placeholder seed) and re-encode keys identically; a test fails when the schema fixture and the Swift models disagree on any of the 42 rows | UT |

### 6.8 AI enhancer

| AC | Parity | Criterion | Verify |
|---|---|---|---|
| AC-701 | F-082, F-151, K-011, K-016, L-012, R-027, R-030..R-033, X-007 | Popup: frames 1..11 (413 over 25 MB handled), ROI box (move, rotate `[` `]`, Enter reads text), mode, fidelity, upscaler/face; poll job; show original and enhanced side by side with a splitter (Left/Right 5 %); "Save result" writes `frame_ENHANCED_<job>.png`, "Save the original frame" writes the source PNG; OCR with plate-only choice persisted as `ocrPlateOnly`; 503 "Reading text isn't available on this server (missing: X)…" shown inline | UT + UI |
| AC-702 | F-152, F-171, R-028, R-029, E-010, S-032..S-034, D-11 | Degradation: with no enhancer dependencies the model list shows "Not installed" with the backend's reason and Enhance answers with the 503 message; Download is visible to admins only (operator gets 403 shown); with D-11 (a) approved the on-demand installer (section 9.3) is offered; `SSL_CERT_FILE` points at the bundled certifi file only when the enhancer is installed | UT + UI |
| AC-703 | F-150 | **Provenance (non-negotiable).** A UI test asserts that any visible enhanced image carries the label text "ENHANCED — reconstructed detail, not the original recording. An investigative lead, not evidence." in the same view, cannot be dismissed while the result is shown, that the original is shown beside it and that the original's save action is enabled whenever the result's is; a snapshot test of the saved PNG name contains `ENHANCED` | UI + SS |

### 6.9 Mac-only behaviour

| AC | Parity | Criterion | Verify |
|---|---|---|---|
| AC-801 | K-019, K-020, K-001..K-004, K-009, F-011 | Menu bar contains every item of section 4.2 with its key equivalent; a UI test enumerates the menu tree and compares with the committed `menus.json`; items follow roles and focus context (disabled when not applicable) | UI |
| AC-802 | K-001..K-016, K-008, K-010 | `KeyBindingTable` maps key + context to action for every binding K-001..K-016 (single keys ignored when a text field has focus, a sheet is open or Cmd/Ctrl/Opt is held); table test with one row per binding | UT |
| AC-803 | M-029, L-018 | Display-awake: an `IOPMAssertion` `PreventUserIdleDisplaySleep` named "Sentinel Eye is showing cameras" exists (`pmset -g assertions`) only while Live has >= 1 `live` tile or Playback is `playing` **and** the window is key, visible and frontmost; released on pause, on Events/Settings/Account, on minimise/hide, on deactivation and on quit; switch off (`keepDisplayAwake`) releases it (default on); lifecycle table test with a fake provider | UT + UI |
| AC-804 | M-030, M-032, L-017 | "Full Screen on" lists all displays by name plus "This display"; choosing one moves the window and enters full screen on that display; remembered per window; absent display at launch opens on main; disabled with one display | UT + MR |
| AC-805 | M-031 | New Window (Cmd-N) opens an independent window with its own route, layout, cameras and playhead; two Playback windows share the 4-session budget (the second shows queued with the pool pill); sign-in state, settings edits and the exports tray are shared | UI + MR |
| AC-806 | M-033, L-019 | Notifications: off by default; permission requested only on enabling; denied -> "Notifications are off for Sentinel Eye — open System Settings"; operator+ only; per-camera/per-kind filters (default: all cameras and kinds except Bookmark); throttle 1 per camera per minute, 1 per 15 s overall; title "<Kind> · <camera>", body recorder-local time; no thumbnail or footage; click opens Playback at the event start; posted from the 4 s polling with no network call; fake `UNUserNotificationCenter` | UT + UI + MR |
| AC-807 | M-034 | XCUITest walks every window and fails on any button, toggle, menu item or image with an empty accessibility label; tile and timeline values as in section 4.0; announcements posted for banners and toasts | UI + MR (VoiceOver walkthrough) |
| AC-808 | M-035, F-014 | Screenshot set of Live, Playback, Events, Settings for each of Reduce Transparency, Increase Contrast, Reduce Motion on/off in Dark and Light (24 images, synthetic footage); each toggle changes the app live; a unit test asserts no animation is started under Reduce Motion | SS + UT |
| AC-809 | M-036 | Launch at login uses `SMAppService.mainApp`; the switch reflects the real status when shown, reflects `requiresApproval`; off by default; fake service test; a login launch restores windows and starts the backend | UT + MR |
| AC-810 | M-037, L-020 | (merged into AC-515; kept for the preference key) `showDockBadge` default true | UT |
| AC-811 | M-042, L-006, F-167 | **Time presentation.** `TimeFormat` with recorder offset +05:30 and Mac zone -08:00: playhead, timeline header, event cards, bell, export range and Status clock show recorder time with the tag "Recorder time, UTC+05:30" and the VoiceOver/tooltip Mac-local equivalent; when the offsets are equal no tag; "Today"/"Yesterday"/presets use recorder-local midnight; unknown offset -> waiting state, never a default | UT (M100) + SS |
| AC-812 | L-004..L-006, L-008..L-012, L-014..L-020 | Preference keys exist with the documented defaults and per-account scoping (`bellSeen`, `eventNotificationsOn`, camera/kind filters), `recorderNotice` dismissal is in memory only, L-015 values are never persisted, nothing secret in UserDefaults (test dumps the domain) | UT |
| AC-813 | M-027 | Snapshot, recovery codes, CSV, export package and enhancer PNGs go through `NSSavePanel` (default Downloads); Copy uses `NSPasteboard` | UI |
| AC-814 | M-026 | Developer override: `SENTINEL_EYE_DEV_BACKEND_URL=http://127.0.0.1:8081` (environment only, loopback hosts only) makes the app skip the supervisor and talk to that backend with no secret; any non-loopback URL is ignored; with the override unset the supervisor path is used; every test target uses it with the rig | UT |
| AC-815 | M-028 | A phone signs in through the LAN web UI while the app is signed in as a different user; neither session affects the other (sessions list shows both) | MR |
| AC-816 | M-017 | "Keep running when the last window closes" (RA-12): default keeps the app and backend running in the Dock; the preference "Quit when the last window closes" quits and stops the backend (AC-105); notifications work only while running (stated in the preference text) | UT + UI |

### 6.10 Build, release and cross-cutting

| AC | Parity | Criterion | Verify |
|---|---|---|---|
| AC-901 | Q-1, D-15 | Toolchain: `xcodegen generate && xcodebuild -scheme SentinelEye -destination 'platform=macOS,arch=arm64' build test` and `swift test --package-path mac/SentinelCore` pass on the GitHub hosted runner image with Xcode 27.2 (and locally with 27.3); `SWIFT_VERSION=6.0`, `swift-tools-version: 6.0`, `MACOSX_DEPLOYMENT_TARGET=26.0`, `ARCHS=arm64`, strict concurrency complete, warnings as errors in CI; no use of APIs unavailable in the 27.2 SDK | IT (CI) |
| AC-902 | M-026 | `.github/workflows/ci.yml` triggers include `macapp` and `mac/**` for push and pull_request, the existing jobs are unchanged (diff shows only added lines), a macOS job exists | UT (workflow lint) |
| AC-903 | F-104, R-001..R-067 | Every existing suite named in `AGENTS.md` and in `ci.yml` passes unchanged on the branch at each unit's merge | IT (CI) |
| AC-904 | R-001..R-067, W-001, W-005 | No new `/api/` route and no new WebSocket route exists: `tools/dump_routes.py` output equals the baseline fixture and `KNOWN_WS_ROUTES` is unchanged | UT |
| AC-905 | M-022, D-09 | `build/build-bundle.sh` from a clean checkout produces `SentinelEye.app` and a DMG with a published SHA-256; signing uses the stable identity from CI secrets (never in the repo), `hdiutil verify` is VALID; the first-open Gatekeeper steps are in the README | IT (CI) + MR |
| AC-906 | M-001, M-002, M-007 | **Clean-install smoke test** on a fresh macOS user or VM: install, first launch (< 15 s to the setup assistant), create admin, add the rig recorder, see 4 live tiles, quit, relaunch, uninstall steps leave no process, port or file outside the documented list | IT (script) + MR |
| AC-907 | M-003, M-017 | **Soak:** 4 hours on the rig (16 tiles, 4 playback panes cycling, an export every 10 min, go2rtc killed hourly) ends with 0 orphan processes, RSS growth < 20 %, no fd growth, no log line containing a secret | IT (harness) |
| AC-908 | all MR rows | `docs/mac/MANUAL_TEST.md` lists every MR item of this spec with steps and the expected observation, including D-02 H.265 on the real DVR, D-08 Local Network prompt, sleep/wake, VoiceOver, phone/TV, second-user `ps` | doc review |
| AC-909 | Q-1, D-01, X-009, M-010 | `git diff main -- web/` is empty; no source under `mac/` imports `WebKit` or `WKWebView`; the app never requests `/` or any `web/` file | UT (script) |
| AC-910 | M-015, D-05 | Licences complete (AC-125); with D-05 (a) the bundle contains no `libx264`/`libx265` (`find` and `strings` checks) and `av.codec.Codec("libx264","w")` raises; `tools/test_export.py` passes | IT |
| AC-911 | AGENTS.md "Always" | `README.md` and `docs/SPEC.md` mention the new env hooks, the Mac app and the everyone-fixes in the same units that change them | doc review |

---

## 7. Coverage: every PARITY row to its acceptance criteria

Mechanical rule: every row of `docs/mac/PARITY.md` has exactly one line below starting `| COV |`. The count of those lines must
equal the number of PARITY rows (443): `grep -c '^| COV |' docs/mac/SPEC.md` and
`grep -cE '^\| (F|R|X|W|S|P|K|L|M|NA|B|E|C|Q)-[0-9P]+ ' docs/mac/PARITY.md`. A row is either covered by at least one AC or is
on the N/A list (section 7.1) with a reason; there are no other states, so **uncovered = 0**. Q rows are decisions: Q-1..Q-4
(decided) cite the ACs that implement them, Q-5..Q-17 cite their recommended answer (section 10, `RA-nn`) and the AC that
tests it.

### 7.1 N/A list (not rebuilt natively; every NA-nnn row is still pending the user's approval, Q-9; Q-2 is a decided branch choice)

| Code | Reason | Rows |
|---|---|---|
| N-01 | TV mode / shared-screen mode is not rebuilt (a Mac has pointer and keyboard; wall display is covered by full screen on a chosen display, Overview and display-awake). TVs keep using the web UI the backend serves | F-066, K-018, L-001, L-002, L-003, L-007, NA-012 |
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
| COV | F-165 | AC-305 |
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
| COV | F-103 | AC-512, AC-017 |
| COV | F-104 | AC-513, AC-003 |
| COV | F-110 | AC-510 |
| COV | F-111 | AC-510, AC-213 |
| COV | F-120 | AC-601 |
| COV | F-121 | AC-602 |
| COV | F-122 | AC-602 |
| COV | F-123 | AC-603 |
| COV | F-124 | AC-604 |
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
| COV | F-152 | AC-702 |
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
| COV | R-004 | AC-603, AC-321, AC-224 |
| COV | R-005 | AC-221, AC-610 |
| COV | R-006 | AC-306, AC-605 |
| COV | R-007 | AC-603 |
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
| COV | W-006 | AC-301, AC-302 |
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
| COV | P-010 | AC-221, AC-222 |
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
| COV | L-016 | AC-205 |
| COV | L-017 | AC-804, AC-805, AC-127 |
| COV | L-018 | AC-803 |
| COV | L-019 | AC-806 |
| COV | L-020 | AC-515, AC-810 |
| COV | M-001 | AC-103, AC-105 |
| COV | M-002 | AC-113, AC-018, AC-019, AC-116, AC-119 |
| COV | M-003 | AC-104 |
| COV | M-004 | AC-102, AC-108, AC-109 |
| COV | M-005 | AC-110, AC-006, AC-013 |
| COV | M-006 | AC-120, AC-231, AC-005 |
| COV | M-007 | AC-112 |
| COV | M-008 | AC-205, AC-603, AC-020 |
| COV | M-009 | AC-016, AC-017, AC-018, AC-012..AC-015 |
| COV | M-010 | AC-122, AC-121 |
| COV | M-011 | AC-007, AC-008, AC-009, AC-010, AC-201, AC-205 |
| COV | M-012 | AC-227 |
| COV | M-013 | AC-228 |
| COV | M-014 | AC-226, AC-229, AC-230 |
| COV | M-015 | AC-125, AC-910 |
| COV | M-016 | AC-115 |
| COV | M-017 | AC-105, AC-106, AC-816, AC-907 |
| COV | M-018 | AC-114 |
| COV | M-019 | AC-124 |
| COV | M-020 | AC-303, AC-417 |
| COV | M-021 | AC-001, AC-002, AC-003, AC-101, AC-122 |
| COV | M-022 | AC-123, AC-905 |
| COV | M-023 | AC-232 |
| COV | M-024 | AC-111 |
| COV | M-025 | AC-107, AC-108 |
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
| COV | M-038 | AC-117 |
| COV | M-039 | AC-118 |
| COV | M-040 | AC-514 |
| COV | M-041 | AC-514 |
| COV | M-042 | AC-811, AC-409 |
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
| COV | NA-012 | N/A N-01 |
| COV | NA-013 | N/A N-03 |
| COV | NA-014 | N/A N-03 |
| COV | NA-015 | AC-233 |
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
| COV | E-001 | AC-101, AC-019 |
| COV | E-002 | AC-102 |
| COV | E-003 | AC-102 |
| COV | E-004 | AC-102, AC-006 |
| COV | E-005 | AC-101 |
| COV | E-006 | AC-101 |
| COV | E-007 | AC-101, AC-124 |
| COV | E-008 | AC-101, AC-124 |
| COV | E-009 | AC-101, AC-001 |
| COV | E-010 | AC-702 |
| COV | E-011 | AC-001, AC-101 |
| COV | E-012 | AC-101, AC-102 |
| COV | E-013 | AC-019, AC-101 |
| COV | E-014 | N/A N-05 |
| COV | E-015 | N/A N-05 |
| COV | E-016 | AC-101 |
| COV | E-017 | AC-101, AC-122 |
| COV | E-018 | AC-101 |
| COV | E-P1 | AC-007, AC-008, AC-009, AC-010, AC-011 |
| COV | E-P2 | AC-006, AC-110 |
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
| Hosted CI | GitHub-hosted runners top out at **Xcode 27.2** (image label `xcode-27-arm64`; `macos-26-arm64` has Xcode 26.6). PLAN U-01 confirms the label and records the exact `xcodebuild -version` / `swift --version` output; if the label does not exist the job falls back to `macos-26-arm64` and the fallback is reported. The spec does **not** assert which Swift version Xcode 27.2 contains |
| Local | Xcode 27.3 (Swift 6.4.4 per the orchestrator). Anything that builds locally must also build on 27.2 |
| Language | Swift 6 language mode, `swift-tools-version: 6.0` for every package, `SWIFT_VERSION = 6.0`, `SWIFT_STRICT_CONCURRENCY = complete`, warnings as errors in CI. **Do not use** features newer than Swift 6.0 unless the U-01 run on the hosted image proves them (examples to avoid unless proven: `nonisolated(nonsending)`, `@concurrent`, `InlineArray`, `Span`, default-actor-isolation build setting, Swift Testing exit tests, `#expect(processExitsWith:)`) |
| Platform | `MACOSX_DEPLOYMENT_TARGET = 26.0`, `LSMinimumSystemVersion = 26.0`, `ARCHS = arm64` only; no `#available` ladders below 26; Liquid Glass APIs (`glassEffect`) used directly |
| Project | `xcodegen` generates `mac/SentinelEye.xcodeproj` from `mac/project.yml`; the generated project is git-ignored; CI runs `xcodegen generate` first (new dependency, ask-first) |
| Packages | `mac/SentinelCore` is a SwiftPM package with no third-party dependencies; the app has **no** third-party dependency (AGENTS.md: ask first for any) |
| Tests | Swift Testing (`import Testing`) for unit tests; XCTest only where XCUITest needs it; `swift test --package-path mac/SentinelCore` runs the logic tests without a UI host; `xcodebuild test` runs the app and UI tests |
| Mutation | mutmut (Python, pinned, dev-only) and muter (Swift) or hand-made mutants, both ask-first; M100 units must show 100 % killed, others 85 % |
| Concurrency design | `@MainActor` view models; decode, parsing and sockets on dedicated serial queues/actors; no `@preconcurrency` imports without a comment explaining why |

---

## 9. Pending user decisions (the spec assumes the recommendation)

### 9.1 D-05 PyAV carries GPL libx264/libx265 (assumes D-05 (a))

*Assumes D-05 recommendation (a): build PyAV from its sdist against our own LGPL, shared-library ffmpeg inside `build-bundle.sh`.*

- The build pins PyAV `18.1.0` (same as `requirements.txt`), builds with `pkg-config` pointing at the LGPL ffmpeg's shared build, and installs the resulting wheel instead of the PyPI wheel; the bundle then holds one ffmpeg family.
- Acceptance (AC-910): `find SentinelEye.app -name 'libx26*'` is empty; `python3.14 -c "import av; av.codec.Codec('libx264','w')"` raises; `tools/test_export.py` passes 12/12 under the bundle; a signed export verifies; `otool -L` of every PyAV `.so` resolves inside the bundle.
- **Alternative impact:** (b) replacing PyAV in `export.py` with `ffmpeg -c copy` touches the export path (ask first, manifest must stay identical; AC-513 becomes the regression guard, PLAN gains a backend unit and loses the PyAV build unit, saves ~43 MB). (c) shipping GPL adds a source-offer obligation for the whole bundle and a Licences entry; AC-910 changes to "the GPL texts and a source offer are present". Until a choice is made **no public release** (PLAN U-73 is blocked; U-72 builds a private DMG only, and U-71 is the PyAV build unit).

### 9.2 D-10 Updates (assumes D-10 (a))

*Assumes D-10 recommendation (a): no built-in updater.*

- Menu "Check for Updates…" calls `NSWorkspace.shared.open(URL)` with the URL from the `SEReleasesURL` Info.plist key (set at build time from the repository's releases page). The app itself fetches nothing; AC-114's static scan allows that one string.
- About shows the version and "Updates are installed by replacing the app; your data is kept in ~/Library/Application Support/SentinelEye".
- A new version must open an older data dir (the backend migrates its own files); a downgrade is not supported and shows a warning if `settings.json` carries a newer schema marker (not present today, so only documented).
- **Alternative impact (b, Sparkle):** adds a third-party dependency (ask first), an EdDSA key to guard, an off-LAN call (an exception to AGENTS.md and to AC-114, which must then allow exactly the feed host and be off by default), a CSP/About wording change, and a PLAN unit.

### 9.3 D-11 AI enhancer on Mac (assumes D-11 (a))

*Assumes D-11 recommendation (a): our CI builds the enhancer wheels and attaches them to the GitHub release; the app downloads them on demand with a pinned SHA-256; model weights come from their original pinned URLs exactly as `app/enhance_models.py` does today.*

- v1 ships **without** the enhancer; the Enhancement pane shows "Not installed" with the reason and an **Install** button (admin only). Install: checks free space (>= 2 GiB), downloads the wheel set listed in a pinned manifest (name, URL, SHA-256, size) into `<data>/enhancer-site/` (0700), verifies each hash before extraction, never executes anything from the archive before verification, installs with the bundled Python (`pip install --no-deps --no-index --target`, constraint file = `requirements.txt` so numpy stays pinned), and puts `enhancer-site` **after** the bundle's `site-packages` on `sys.path` (via a `.pth` written by the guardian environment, not by editing the bundle).
- The AGENTS.md exception ("only model downloads are off-LAN") widens to these wheels: an AGENTS.md and SECURITY.md update is part of the unit and needs the user's approval; AC-114 allows exactly the pinned release host for this feature and only after the user clicks Install.
- Provenance rules are unchanged (AC-703). GFPGAN/RestoreFormer weights are never mirrored (non-commercial terms).
- Entitlements: `disable-library-validation` already present; `allow-jit` is added only if numba is in the manifest (AC-123 asserts the entitlement set equals the manifest's needs).
- Acceptance: with the installer fed a local test manifest and a fake wheel server, a wrong hash aborts with nothing extracted; a good manifest installs and `GET /api/enhance/models` reports the engine ready (degraded-path check without torch is enough in CI); real model use is MR.
- **Alternative impact:** (b) no enhancer: AC-702 keeps only the "Not installed" half, the installer unit is dropped, F-082/F-127/F-150..F-152 stay covered by the degraded path (the Enhance button explains why it is unavailable) and the N/A list gains a note for the success path of AC-701. (c) Command Line Tools: the app shows instructions instead of an installer; builds happen on the user's machine; not recommended.

---

## 10. Recommended answers to the open questions

| ID | Question | Recommended answer | Why / where tested |
|---|---|---|---|
| RA-05 (Q-5) | Recorder password and key into the Keychain? | **No, not in v1.** Keep `settings.json` (0600 in a 0700 dir, umask 077). The argv exposure is removed by the chained source (SEC-d), so the Keychain move is not needed for it. Revisit as a backend unit later | AC-016, AC-018 |
| RA-06 (Q-6) | Events "Download clip": plain or signed? | **Keep plain**, but label it "Unsigned clip" and add "For evidence, export a signed package from Playback" with a button that opens Playback with the range | AC-506 |
| RA-07 (Q-7) | AI enhancer packaging | **On-demand download (D-11 (a))**, not in the v1 DMG | section 9.3, AC-702 |
| RA-08 (Q-8) | HTTPS for LAN | **Not in v1.** Plain HTTP; the LAN screen says Playback needs HTTPS on phones and TVs. Revisit with a local CA | AC-121 |
| RA-09 (Q-9) | NA list approval and "Reset sign-in" | **Approve** NA-001..NA-014 including NA-012; **approve** NA-015 as the guarded Reset sign-in action (macOS user authentication, password on stdin) | AC-233 |
| RA-10 (Q-10) | Cmd-key equivalents; viewer layout | **Approve** section 4.2 as written (single keys keep working; Cmd-H and Opt-Cmd-H stay with macOS). A viewer's layout and arrange choices are **local-only** (UserDefaults) with no error toast | AC-801, AC-213 |
| RA-11 (Q-11) | Import existing `./data` | **Yes, offer once** at first launch when `./data` of a known checkout is found or the user picks a folder; copy not move; signing key is an unchecked option showing both fingerprints; refused while the other instance runs | AC-116 |
| RA-12 (Q-12) | When the last window closes | **Keep the app (and backend) running in the Dock** so notifications, the Dock badge and recorder event polling continue; preference "Quit when the last window closes" (default off); no menu-bar-only mode in v1 | AC-816 |
| RA-13 (Q-13) | The 42 S rows | **Confirm** all 42 belong to parity (34 leaf fields, 2 derived, 6 sign-in keys) | AC-611 |
| RA-14 (Q-14) | Backup passphrase; Time Machine; erase | (a) **Optional passphrase** (AES-256-GCM, key from PBKDF2-HMAC-SHA256 600 000 iterations), default off with a warning that the archive holds the recorder password and signing key; (b) **yes** exclude `exports/`, `thumbnails/`, `enhance/`, `models/`, logs from Time Machine and iCloud; (c) **yes**, in-app "Erase all Sentinel Eye data…" with a typed `ERASE` | AC-117, AC-118, AC-119 |
| RA-15 (Q-15) | Manifest app version | **Yes**: `SENTINEL_VERSION` supplies the Mac app's version; value only, format unchanged | AC-003 |
| RA-16 (Q-16) | Close `/docs`, `/redoc`, `/openapi.json` | **Yes, for everyone** (`docs_url=None` etc.); nothing in `web/` uses them. Alternative: admin-only via a `ROUTE_ROLES` entry and re-enabled docs | AC-005 |
| RA-17 (Q-17) | Onboarding replacement rule | **Confirm** the rule as written in F-068 and AC-321 | AC-321 |
| RA-18 | Deliver the app secret by file descriptor instead of environment | **Later hardening**: `SENTINEL_APP_SECRET_FD` read once and closed; removes the secret from `ps -E`, same-uid only; not in v1 | SEC-a |
| RA-19 | Server port | **18007 fixed**, other ports random; if 18007 is busy the app refuses and says who holds it (LAN URL must stay stable) | AC-102, AC-109 |
| RA-20 | Session lifetime for the Mac | **`remember:true`** (30 days sliding) as decided in L-016; the Mac signs out only on request or revocation | AC-205 |
