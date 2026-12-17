# Sentinel Eye for macOS: work plan

Units are small (each at most about one day of agent work), each on its own branch `mac/<unit>` cut from `macapp`, each merged only
after its "Done when" commands have been run **in that session** with their output shown. Acceptance criteria are in
`docs/mac/SPEC.md` (AC-nnn); parity rows in `docs/mac/PARITY.md`. The spec and this plan are written without a shell; no command
below has been run by their author.

## 0. Rules for every unit

1. **Test first for backend units**: commit the failing test, show it failing, then the fix. Swift logic units do the same for the pure functions.
2. **Common forbidden files** (not repeated per row): `data/`, `.env`, `*.db`, `*.pem`/keys, footage (`*.mp4`, `*.mkv`, snapshots), `bin/`, `.venv/`, `gfpgan/`, `backups/`, `compose.gpu.yaml`; the real-recorder scripts `tools/test_m0.py`, `tools/e2e_live.py`, `tools/e2e_real_settings.py`, `tools/e2e_stress.py`, `tools/e2e_server_load.py`, `tools/measure_playback_time.py`, `tools/e2e_playback_sync.py`; **`web/`** (except units marked W); **`app/`** (except units marked B); `.github/workflows/ci.yml` (except U-01 and U-73); any file in the "In scope" of a unit that is **not in your dependency chain**. Several backend units edit the same file (`app/go2rtc.py`: U-04, U-05, U-07, U-08, U-09, U-15, U-16, U-17; `app/export.py`: U-04, U-06, U-09; `app/server.py`: U-10, U-13, U-16). Each touches a different function or block, and shared test files (`tools/test_binpath.py`, `tools/test_go2rtc_config.py`, `tools/test_go2rtc_auth.py`, `tools/test_app_secret.py`, `tools/test_export.py`, `tools/test_auth_http.py`) are **append-only** (add checks, never edit or delete existing ones); the later merge rebases onto the earlier and re-runs both units' tests.
3. **Test naming.** A Python test that needs only Python and scratch data is `tools/test_*.py` (CI runs it automatically on ubuntu). A test that needs go2rtc, the rig, ffmpeg with encoders or macOS APIs is `tools/mac_it_*.py` and runs only in the macOS CI job and locally; CI's ubuntu job never sees it.
4. **Mutation.** Default target 85 %. **100 %** for: auth/session handling, the app secret, go2rtc auth, recorder lockout logic, export signing, timebase, master-clock frame choice (marked `M100`, spelled **MUTATION-100** on the app-secret units; the 100 % applies to the files and functions named in that unit). Python: `mutmut` (pinned, dev-only); Swift: `muter` or the hand-made mutant script `mac/build/run-mutants.sh <unit>`. Both tools are "ask first" (AGENTS.md); until approved, hand-made mutants (a patch list per unit) are the fallback and must also be killed.
5. **Ask-first items** (AGENTS.md): `xcodegen` (U-21), `mutmut`/`muter` (rule 4), `dmgbuild` (U-72), PyAV source build tools (U-71), any change touching `run.sh`/Docker behaviour (U-08, U-09, U-10, U-86 are **everyone-fixes pending approval**), export/manifest changes (none planned), `./run.sh update` (never used). Every unit that adds one lists it.
6. **Every unit's report** (under 25 lines): command, output, files changed, AC IDs met, mutation score where applicable.
7. Existing suites always pass unchanged: `find app tools -name '*.py' -exec python3 -m py_compile {} +`, `find web -name '*.js' -print0 | xargs -0 -n1 node --check`, `.venv/bin/python3 tools/test_ws_routes.py`, plus the suite for any module touched (AGENTS.md table).

Convention for "Done when": `PY` = `.venv/bin/python3` locally and `python` in CI (the macOS job sets up Python 3.14 and installs `requirements-dev.txt`, U-01); `SC` = `swift test --package-path mac/SentinelCore`; `XT` = `xcodebuild -project mac/SentinelEye.xcodeproj -scheme SentinelEye -destination 'platform=macOS,arch=arm64' test`.

## 1. Units

Group letters mark what can run in parallel once dependencies are met: **P0** serial start, **B** backend (Python), **F** Swift foundations, **L** Live, **K** Playback, **E** Events/exports, **S** Settings, **A** Account/security, **H** enhancer, **M** Mac-only, **R** release, **W** optional web.

### 1.1 Early units (in this order)

| ID | Title | Deps | Parity / AC | In scope | Extra forbidden | Done when | Mut | Grp |
|---|---|---|---|---|---|---|---|---|
| U-01 | CI: add `macapp` and `mac/**` branches to push and pull_request triggers; add a macOS build-and-test job. Existing jobs byte-unchanged | none | AC-901, AC-902, M-026 | `.github/workflows/ci.yml` | all other files | **Diff check (AC-902):** `git diff main -- .github/workflows/ci.yml` shows exactly two removed lines, both `    branches: [main]` (one under `push`, one under `pull_request`), replaced by `branches: [main, macapp, 'mac/**']`, and otherwise only added lines; a script parses the file before (from `git show main:.github/workflows/ci.yml`) and after with `yaml.safe_load` and asserts `jobs['syntax-check']` and `jobs['tests']` are **equal dicts**. New job `macos` (`runs-on` the hosted Xcode 27.x image label `xcode-27-arm64`, fallback `macos-26-arm64`, reported; `permissions: contents: read` already global) with steps: `actions/checkout@v4`; `xcodebuild -version`; `swift --version`; `actions/setup-python@v5` (3.14) and `pip install -q -r requirements-dev.txt`; `brew install ffmpeg xcodegen`; `tools/fetch_go2rtc.sh` (U-02: pinned SHA-256, writes `bin/go2rtc`; guarded by `hashFiles('tools/fetch_go2rtc.sh') != ''`); `xcodegen generate --spec mac/project.yml` (guarded by `hashFiles('mac/project.yml') != ''`); `swift test --package-path mac/SentinelCore` (guarded by `hashFiles('mac/SentinelCore/Package.swift') != ''`); a loop over `tools/mac_it_*.py` (guarded, `python` interpreter). The first run on the branch is green and its log shows the `xcodebuild -version` and `swift --version` lines (the toolchain evidence of AC-901). YAML lint: `python3 -c "import yaml;yaml.safe_load(open('.github/workflows/ci.yml'))"` | 85 | P0 |
| U-02 | Shared test harness: rig lock helper; rig on non-default ports and a configurable directory; reusable fake playback WebSocket fixture | U-01 | M-026, AC-814 (harness), D-16 | `tools/rig_lock.sh` (new; `acquire|release|status`, atomic `mkdir` lock at `${SENTINEL_RIG_LOCK:-${TMPDIR:-/tmp}/sentinel-rig.lock}`, pid file, stale-lock takeover when the pid is dead, exits 75 when busy), `tools/test_rig.sh` (parametrise by `RIG_DIR`, `RIG_APP_PORT`, `RIG_CAM_API_PORT`, `RIG_CAM_RTSP_PORT`, `RIG_CAM_WEBRTC_PORT`, `RIG_GO2RTC_*`; **defaults identical to today**), `tools/rig_env.sh` (prints the port map for a given base), `tools/fetch_go2rtc.sh` (downloads go2rtc v1.9.14 `go2rtc_mac_arm64.zip` and verifies SHA-256 `919b78adc759d6b3883d1e1b2ac915ac0985bb903ff1897b4d228527bd64690c`, the same pin as `run.sh`, into `bin/go2rtc`; refuses on mismatch; used by CI and by the tests that need a real go2rtc; `test_rig.sh`'s `stop` patterns become port-aware), `tools/fake_playback_ws.py` (scripted server speaking `docs/mac/spikes/PLAYBACK-WS-PROTOCOL.md`: `playing/segment/feed/queued/error`, binary frames, close codes, configurable pre-roll, jitter, budget; generalised from `mac/spikes/playback/fake_ws.py` on branch `mac/spike-playback`), `tools/test_rig_harness.py` | `app/`, `web/`, `mac/` | `bash -n tools/test_rig.sh tools/rig_lock.sh tools/fetch_go2rtc.sh`; `tools/fetch_go2rtc.sh` run with a corrupted expected hash exits non-zero and leaves no binary; `PY tools/test_rig_harness.py` (two concurrent `rig_lock.sh acquire` calls: one wins, one exits 75; a dead pid is taken over; defaults of `test_rig.sh` print the original ports with `RIG_DRY_RUN=1`); `tools/test_rig.sh start` with `RIG_DIR=<scratch> RIG_APP_PORT=18081 ...` comes up on those ports and `stop` leaves no process; `PY tools/fake_playback_ws.py --self-test` | 85 | P0 |
| U-03 | Native playback client against the **real** `/api/playback/ws` handler with a faked `RtspClient` (before any playback UI) | U-02 | AC-401, AC-402, W-001..W-004, W-008, F-088, D-03 follow-up 1 | `tools/mac_playback_fixture.py` (starts the real `server.app` with `hikrelay.RtspClient` replaced by a scripted fake, pattern of `tools/test_playback_feed.py`, scratch `SENTINEL_DATA`, calibration rows, modes: no-accounts / accounts with a viewer and an operator cookie / recorder blocked / uncalibrated; prints `READY <port>`), `mac/SentinelCore/Package.swift` (tools 6.0, Swift 6 mode, macOS 26, arm64; **creates** the package), `mac/SentinelCore/Sources/SentinelCore/Playback/{PlaybackSocket,PlaybackFrameParser,PlaybackMessage,CloseCodePolicy}.swift`, `mac/SentinelCore/Tests/SentinelCoreTests/Playback*Tests.swift` | `app/`, `web/`, `mac/SentinelEye/` | `SC` (all pass; includes launching the fixture as a child process and asserting 4401, 4403, 1008 x2, recorder-blocked `error`, refused handshake retry x30 with a shortened interval, normal close 1000, a 250 KB keyframe delivered intact, `maximumMessageSize` >= 64 MiB, header and cookie on the upgrade); `PY tools/mac_playback_fixture.py --self-test`; the secret-header cases are marked pending until U-13 and re-run in U-40 | 85 (frame parser: 100 % of byte-offset logic) | P0 |

### 1.2 Backend hooks and fixes (group B; `app/` is touched only by these; each test first)

| ID | Title | Deps | Parity / AC | In scope | Extra forbidden | Done when | Mut | Grp |
|---|---|---|---|---|---|---|---|---|
| U-04 | H-1 `SENTINEL_FFMPEG`/`SENTINEL_FFPROBE` (`binpath.py`) | U-01 | AC-001, E-011, M-021 | `app/binpath.py`, `app/hwaccel.py`, `app/hikrelay.py`, `app/thumbnails.py`, `app/timebase.py`, `app/export.py`, `app/go2rtc.py` (ffmpeg bin block), `tools/test_binpath.py`, README/`docs/SPEC.md` note | `app/server.py`, `app/auth*.py` | `PY tools/test_binpath.py`; `PY tools/test_hwaccel.py`; `PY tools/test_export.py`; `PY tools/test_playback_time.py`; `PY tools/test_ws_routes.py`; golden `render_config` equal to `main` when unset (`PY tools/test_go2rtc_config.py` if present, else the new golden in this unit); mutants of the argv construction in `timebase.py` and `export.py` killed | **100** on the lines this unit changes in `timebase.py` and `export.py` (timebase and export are 100 % areas); 85 elsewhere | B1 |
| U-05 | H-2 `SENTINEL_GO2RTC` | U-04 | AC-002 | `app/go2rtc.py` (`BIN`), `app/binpath.py` (validation reuse), `tools/test_binpath.py` | rest of `app/` | `PY tools/test_binpath.py`; `PY tools/test_ws_routes.py` | 85 | B1 |
| U-06 | H-3 `SENTINEL_VERSION`; no `git` without `ROOT/.git` | U-01 | AC-003, E-P3, Q-15 | `app/export.py` (`app_version` only), `tools/test_export.py` (added checks) | the manifest format, signing code | `PY tools/test_export.py` (12/12 plus the new checks); proof the manifest keys are unchanged (golden key list in the test) | 100 on `app_version` (export signing neighbourhood) | B1 |
| U-07 | H-6 `SENTINEL_WEBRTC_BIND` | U-01 | AC-006, E-P2, Q-4 | `app/go2rtc.py` (`BASE_CONFIG` only), `tools/test_go2rtc_config.py` (new: golden for unset, `127.0.0.1`, invalid) | rest of `app/` | `PY tools/test_go2rtc_config.py`; `PY tools/test_ws_routes.py` | 85 | B1 |
| U-08 | **Everyone-fix, pending approval:** H-4 quote exec paths containing spaces in `go2rtc.source_for` | U-07 | AC-004, M-002 | `app/go2rtc.py` (`source_for`), `tools/test_go2rtc_config.py`, `tools/mac_it_go2rtc_exec_space.py` (real go2rtc, script under a `sp ace` dir) | rest of `app/` | `PY tools/test_go2rtc_config.py` (space-free strings byte-identical to `main`); `PY tools/mac_it_go2rtc_exec_space.py` | 85 | B1 |
| U-09 | **Everyone-fix, pending approval:** H-9 create `go2rtc.yaml` and `export_signing_key.pem` with `os.open(..., 0o600)` | U-01 | AC-017, M-009 | `app/go2rtc.py` (`_spawn`), `app/export.py` (key creation only), `tools/test_perms.py` | signing/manifest code, key format | `PY tools/test_perms.py`; `PY tools/test_export.py`; key bytes and fingerprint unchanged for an existing key (test) | 100 on the key-creation function | B1 |
| U-10 | **Everyone-fix, pending approval (Q-16):** H-5 disable `/docs`, `/redoc`, `/openapi.json` | U-01 | AC-005, B-016 | `app/server.py` (the `FastAPI(...)` line only), `tools/test_auth_http.py` (added checks) | `ROUTE_ROLES`, any route | `PY tools/test_auth_http.py`; `PY tools/test_ws_routes.py`; `PY tools/test_security_headers.py` (needs `pip install -r requirements-dev.txt`) | 85 | B1 |
| U-11 | H-7a `appsecret.py`: read once, pop from `os.environ`, length check, constant-time compare, never logged; **plus the go2rtc credential derivation function and its shared vector** | U-01 | AC-007, AC-012 (Python side), E-P1, Q-3 | `app/appsecret.py` (new), `tools/vectors/go2rtc_creds.json` (new), `tools/test_app_secret.py` (hygiene part and derivation vector) | `app/auth*.py`, `app/server.py` | `PY tools/test_app_secret.py`; `mutmut run --paths-to-mutate app/appsecret.py` then `mutmut results` shows 0 survivors | **MUTATION-100** | B2 |
| U-12 | H-7b `principal_for` gate: no-accounts admin only with the header; accounts unaffected; bypass ignored for loopback; proxy headers refuse; unset = unchanged | U-11 | AC-008, AC-010, AC-011, P-001, P-002, P-007 | `app/auth_api.py` (`principal_for` and a tiny import), `tools/test_app_secret.py` (HTTP matrix, unset-equivalence matrix) | `ROUTE_ROLES`, `PUBLIC`, other handlers | `PY tools/test_app_secret.py`; `PY tools/test_auth_core.py`; `PY tools/test_auth_http.py`; `PY tools/test_ws_routes.py`; `mutmut` on `principal_for` and `appsecret.py` 0 survivors | **MUTATION-100** | B2 |
| U-13 | H-7c WebSocket gate through `_ws_admit` (both sockets) | U-12 | AC-009, W-001, W-005 | `app/server.py` (`_ws_admit` only if a change is needed; otherwise tests only), `tools/test_app_secret.py` (WS cases with the Starlette client), `tools/test_ws_routes.py` unchanged allowlist | route bodies | `PY tools/test_app_secret.py`; `PY tools/test_ws_routes.py`; mutants of the 4401 branch killed | **MUTATION-100** | B2 |
| U-14 | go2rtc auth **discovery** (rig probe; first failing tests; answers the three to-verify questions of SEC-b) | U-02 | AC-015 (a)(b)(c), SEC-b 2 | `docs/mac/spikes/SPIKE-5-go2rtc-auth.md` (new, findings with command output), `tools/mac_it_go2rtc_auth_probe.py` (real go2rtc v1.9.14 from `bin/go2rtc` on a scratch config on non-default ports: keys `api/rtsp username/password`, loopback enforcement, `{output}` URL contents for `exec:`, `ffmpeg:<stream>` source URL) | `app/`, `mac/` | the probe prints, for each of the three questions, `YES/NO` with evidence; if loopback enforcement is `NO` and no switch exists the unit ends with "STOP: escalate SEC-b 6" and the plan's L units (U-31+) are re-scoped by the orchestrator | n/a | B3 |
| U-15 | H-8a go2rtc config rendering with the derived credentials (derivation itself is U-11) | U-11, U-14 | AC-013 | `app/go2rtc.py` (`render_config` keys only when `appsecret` is enabled; key names and loopback switch as found by U-14), `tools/test_go2rtc_auth.py` | rest of `app/` | `PY tools/test_go2rtc_auth.py` (vector, golden-unset equals `main`, set -> keys present, mode 0600); mutants on the HMAC label/slice/encoding killed | **100** | B3 |
| U-16 | H-8b backend's own go2rtc calls authenticate (`_get`, `up`, `status`, `/ws` proxy) | U-15, U-13 | AC-014, W-005, X-010 | `app/go2rtc.py` (`_get`), `app/server.py` (`ws_proxy` connect line only), `tools/test_go2rtc_auth.py` (fake go2rtc requiring Basic) | rest of `app/server.py` | `PY tools/test_go2rtc_auth.py`; `PY tools/test_ws_routes.py`; `PY tools/test_auth_http.py` | **100** | B3 |
| U-17 | H-10 chained `_main_h264` source when the secret is set (password out of `argv`) | U-15 | AC-016, SEC-d, M-009 | `app/go2rtc.py` (`source_for` transcode branch), `tools/test_go2rtc_config.py` (golden unset = `main`, set = chained), `tools/mac_it_argv.py` (rig recorder password `rigpass-7f3a`, `ps -ww -axo pid,args` scan of the tree) | rest of `app/` | `PY tools/test_go2rtc_config.py`; `PY tools/mac_it_argv.py` (needs rig) | 85 | B3 |
| U-18 | go2rtc auth integration on the rig (AC-015 in full) | U-16, U-17 | AC-015, M-005, W-006 | `tools/mac_it_go2rtc_auth.py` (401 without credentials, 200 with, RTSP DESCRIBE 401/200 + 5 s RTP, `exec:` stand-in via `h264_videotoolbox`, chained source) | `app/` (fix findings in U-15..U-17 branches, not here) | `PY tools/mac_it_go2rtc_auth.py` | **100** (the config/derivation/call sites it exercises) | B3 |
| U-19 | `guardian.py` productised (new bundle resource): process group, kqueue triggers, `umask 077`, env pass-through without logging | U-01 | AC-018 (umask), AC-105 (Python side), D-07 | `mac/SentinelEye/Resources/guardian.py` (from `mac/spikes/lifecycle/guardian.py` on its spike branch), `tools/test_guardian.py` | `app/`, Swift | `PY tools/test_guardian.py` (spawns the guardian with a fake child that creates files and grandchildren: pipe EOF, app-pid exit, SIGTERM, child exit each end the whole group within 15 s; created files are `0600`/`0700`; the secret in the environment is not written to any output) | 85 | B3 |
| U-20 | Contract fixtures: route manifest, settings schema, vectors exported from the Node tests | U-01 | AC-224, AC-611, AC-403, AC-412, AC-904 | `tools/dump_routes.py`, `tools/dump_settings_schema.py`, `tools/export_vectors.mjs` (runs the cases of `tools/test_masterclock.mjs`, `tools/test_eventspans.mjs`, `tools/test_exportjobs.mjs` and layout goldens to JSON), `tools/vectors/*.json`, `mac/SentinelCore/Tests/Fixtures/{routes,settings_schema}.json`, `tools/test_contract_fixtures.py` | `web/js/*` (read only), `app/` (read only) | `PY tools/dump_routes.py --check`; `PY tools/dump_settings_schema.py --check`; `node tools/export_vectors.mjs --check`; `PY tools/test_contract_fixtures.py` (67 routes + 2 WebSockets; 56 masterclock cases; fixtures equal fresh output); existing `node tools/test_masterclock.mjs` still 56/56 | 85 | B4 |

### 1.3 Swift foundations (group F)

| ID | Title | Deps | Parity / AC | In scope | Extra forbidden | Done when | Mut | Grp |
|---|---|---|---|---|---|---|---|---|
| U-21 | Project skeleton: xcodegen `project.yml`, app target, unit and UI test targets, adopt `SentinelCore`, empty window, Info.plist keys, entitlements | U-01, U-03 | AC-901, AC-909 (no WebKit import, `web/` diff empty: script `mac/build/check_no_web.sh`), AC-107 (plist), M-022 (plist) | `mac/project.yml`, `mac/SentinelEye/App/**`, `mac/SentinelEye/Resources/{Info.plist template,SentinelEye.entitlements,Assets.xcassets}`, `mac/SentinelEyeTests/**`, `mac/SentinelEyeUITests/**`, `.gitignore` (generated project) | `app/`, feature code | `xcodegen generate --spec mac/project.yml`; `XT`; `SC`; the unit's report quotes `xcodebuild -version` and `swift --version`; the CI `macos` job is green on the pushed branch (ask first: xcodegen) | 85 | F |
| U-22 | Security core: `AppSecret`, `Go2rtcCredentials`, `PortOwnerCheck` | U-21, U-11 | AC-012 (Swift), AC-020, AC-007 (client side) | `mac/SentinelCore/Sources/SentinelCore/Security/**`, tests | `app/` | `SC --filter Security` (reads `tools/vectors/go2rtc_creds.json`; the secret type has no `description`/`Codable`; two generated secrets differ; 43 characters; a log-capture test finds no secret); hand-made or muter mutants of all three killed | **100** | F |
| U-23 | `BackendEnvironment`, `PortPicker`, `DataDirectory` | U-21 | AC-101, AC-102, AC-113, AC-019 | `mac/SentinelEye/Backend/{BackendEnvironment,PortPicker,DataDirectory}.swift`, `mac/SentinelCore/.../Backend/**` (pure parts), tests | `Supervisor` | `SC --filter Backend`; `XT -only-testing:SentinelEyeTests/BackendEnvironmentTests` | 85 | F |
| U-24 | `Supervisor` + guardian launch (posix_spawn, stdin pipe, process group), health loop, back-off, **start timeout**, sleep/wake, `applicationShouldTerminate` | U-19, U-22, U-23, U-12, U-07 | AC-103, AC-104, AC-105, AC-111, AC-814 (developer base-URL override), M-001, M-003, M-024 | `mac/SentinelEye/Backend/{Supervisor,GuardianLauncher}.swift`, `mac/SentinelEye/App/AppDelegate.swift`, `mac/build/test_lifecycle.sh` (productised from SPIKE-4), tests | `app/` | `SC --filter Supervisor` (virtual clock: back-off 1,2,4,8,16,30,30; two failed probes restart; one `go2rtc:false` does nothing; 60 s start timeout); `mac/build/test_lifecycle.sh` 4/4 twice with the mechanism assertions; rig under the guardian passes `PY tools/mac_it_loopback_audit.py` (AC-110, loopback only) | 85 | F |
| U-25 | Instance safety: data-dir lock, foreign-backend probe sheet, port-in-use UI, orphan sweep | U-24 | AC-106..AC-109, M-004, M-017, M-025 | `mac/SentinelEye/Backend/InstanceGuard.swift`, `mac/SentinelEye/Features/Launch/**`, tests | Supervisor internals except hooks | `SC --filter Instance`; `XT -only-testing:SentinelEyeTests/InstanceGuardTests`; scripted check with a listener on 8007 answering `{"go2rtc":true}`: **no guardian process and no data-dir write** (the test asserts the process table and `ls -la`); UI test for the sheet | 85 | F |
| U-26 | API client, endpoint table, error model, channel map, Codable models for settings/status/me | U-21, U-20, U-12 | AC-201, AC-222, AC-223, AC-224, AC-225, AC-232, AC-611, F-160, F-161 | `mac/SentinelCore/Sources/SentinelCore/API/**`, `mac/SentinelEye/API/{APIClient,WebSocketClient}.swift`, tests, `mac/SentinelCore/Tests/Fixtures/**` (consumed) | `app/` | `SC --filter API` (URLProtocol fake; header on every request; no Origin; error mapping; route manifest equality; channel map test with `x9`/`c3`); `PY tools/dump_routes.py --check` | 85 (error mapping and channel map 100 not required) | F |
| U-27 | Keychain `SessionStore`, launch decision tree, sign-in and 2FA screens, 401/4401 handling, rate-limit countdown | U-26, U-24 | AC-202..AC-205, AC-217, F-020, F-021, F-026, L-016, M-008, M-011 | `mac/SentinelEye/API/SessionStore.swift`, `mac/SentinelEye/Persistence/Keychain.swift`, `mac/SentinelEye/Features/SignIn/**`, tests | Account screens | `SC --filter Session`; `XT -only-testing:SentinelEyeUITests/SignInTests` against the rig started by `tools/test_rig.sh` (no secret) and by the real guardian path (secret); token grep of UserDefaults/data dir/logs finds nothing; mutants of the decision table and Keychain delete-on-failure killed | **100** | F |
| U-28 | DesignSystem: tokens, glass surfaces, accessibility environment (reduce transparency/motion, increase contrast), VoiceOver helpers | U-21 | M-034, M-035, F-014, AC-220, AC-808 (base), AC-807 (helpers) | `mac/SentinelEye/DesignSystem/**`, `docs/mac/screens/` (SS), tests | feature screens | `XT -only-testing:SentinelEyeTests/DesignSystemTests` (no animation under Reduce Motion; opaque fills under Reduce Transparency; contrast ratios of text tokens >= 4.5:1, 7:1 under Increase Contrast, computed from the token table); screenshot gallery of the 3 toggles x Dark/Light for a component sheet | 85 | F |
| U-29 | Shell, typed router and deep links, role matrix, locked destinations, account menu variants, unsaved-changes guard | U-27, U-28 | AC-212..AC-215, AC-213, F-001..F-007, P-003..P-005, P-013, B-008 | `mac/SentinelEye/App/{Router,WindowScenes}.swift`, `mac/SentinelEye/Features/Shell/**`, tests | feature panes | `SC --filter Router`; `XT -only-testing:SentinelEyeUITests/ShellRoleTests` (viewer, operator, admin, device, bypass fixtures through a stub `me`) | 85 | F |
| U-30 | Toast centre (88-row table), modals, menu bar, key-binding table, generated shortcuts window | U-29 | AC-216, AC-218, AC-219, AC-801, AC-802, F-011, F-012, F-013, F-172..F-186, K-001..K-016, K-019, K-020, B-003 | `mac/SentinelEye/Features/Shell/{ToastCenter,Modals}.swift`, `mac/SentinelEye/App/Commands.swift`, `mac/SentinelCore/.../Input/KeyBindingTable.swift`, `mac/SentinelEye/Features/Help/**`, `mac/SentinelEyeTests/Fixtures/menus.json`, `toasts.json`, tests | other features | `SC --filter Toast`; `SC --filter KeyBinding`; `XT -only-testing:SentinelEyeUITests/MenuTests` (menu tree equals `menus.json`) | 85 | F |

### 1.4 Live (group L)

| ID | Title | Deps | Parity / AC | In scope | Extra forbidden | Done when | Mut | Grp |
|---|---|---|---|---|---|---|---|---|
| U-31 | RTSP client (Network.framework, TCP interleaved, Basic/Digest) and RTP depacketizers | U-21, U-22, U-18 | AC-301, AC-302, W-006 | `mac/SentinelCore/.../Live/{RTSPSession,RTPDepacketizer}.swift`, `mac/SentinelEye/Live/RTSPClient.swift`, tests, fixtures | decode, UI | `SC --filter RTSP`; `SC --filter Depacketizer`; `PY tools/mac_it_rtsp.py` (rig with go2rtc auth on: DESCRIBE 401 then 200 and 5 s of packets into the depacketizer; credentials never in a URL or log) | 85 | L |
| U-32 | Decoder (VideoToolbox HW for H.264, SW for H.265, watchdog fallback), tile pipeline, tile status machine, veil mapping | U-31 | AC-303, AC-304, AC-305, F-164..F-166, M-020 | `mac/SentinelEye/Live/{VideoDecoder,TileView}.swift`, `mac/SentinelCore/.../Live/{TileStatusMachine,ErrorBucket}.swift`, tests | grid | `SC --filter TileStatus` (boundary vectors 5.999/6.001 and 7.999/8.001 s, 12 s reconnect, 30 s upgrade drop); `XT -only-testing:SentinelEyeTests/DecoderTests` (fake decoder drives the fallback); rig run 1 tile 60 s with 0 dropped | 85 | L |
| U-33 | Live wall: 9 layouts, paging, auto-rotate, arrange, quality, fit, layout persistence | U-32, U-29 | AC-306..AC-310, F-050..F-054, K-001 | `mac/SentinelEye/Features/Live/{LiveWall,LayoutPicker}.swift`, `mac/SentinelCore/.../Live/LayoutMath.swift`, tests | focus | `SC --filter Layout` (golden rectangles); `XT -only-testing:SentinelEyeUITests/LiveWallTests` on the rig; 16-tile 60 s 0 dropped | 85 | L |
| U-34 | Focus view, zoom/pan, snapshot | U-33 | AC-311, AC-312, AC-313, F-055..F-057, K-002, K-012 | `mac/SentinelEye/Features/Live/Focus/**`, `mac/SentinelCore/.../Live/ZoomTransform.swift`, tests | bookmarks, filters | `SC --filter Zoom`; `XT -only-testing:SentinelEyeUITests/FocusTests` | 85 | L |
| U-35 | Bookmark dialog, event badges and toasts, Overview, summary line, health pills | U-33, U-26 | AC-314, AC-317, AC-318, AC-322, F-058, F-061, F-062, F-064, F-069, F-167 | `mac/SentinelEye/Features/Live/{Bookmarks,Badges,Overview}.swift`, tests | recorder notice (U-55) | `SC --filter LiveEvents` (virtual clock throttles 1/min/camera and 1/15 s); `XT -only-testing:SentinelEyeUITests/LiveEventTests` | 85 | L |
| U-36 | Picture adjustments (Core Image), presets table, persistence | U-34 | AC-316, F-060, F-086, L-009, L-010, B-011 | `mac/SentinelEye/Live/LiveFilterPipeline.swift`, `mac/SentinelCore/.../Live/FilterParameters.swift`, `mac/SentinelEye/Features/Live/AdjustPanel.swift`, golden images under `mac/SentinelEyeTests/Golden/` (synthetic), tests | other | `SC --filter FilterParameters` (the 8 presets numbers incl. `nightclarity`); `XT -only-testing:SentinelEyeTests/FilterGoldenTests` | 85 | L |
| U-37 | Full screen, auto-hide policy, expanded view, empty states | U-33 | AC-319, AC-320, F-065, F-067, F-168, F-169 | `mac/SentinelEye/Features/Live/{Immersive,EmptyStates}.swift`, `mac/SentinelCore/.../Live/AutoHide.swift`, tests | other | `SC --filter AutoHide`; `XT -only-testing:SentinelEyeUITests/ImmersiveTests` | 85 | L |

### 1.5 Playback (group K; U-03 already done)

| ID | Title | Deps | Parity / AC | In scope | Extra forbidden | Done when | Mut | Grp |
|---|---|---|---|---|---|---|---|---|
| U-38 | `MasterClock` + `FeedPlan` + pane status port | U-20, U-21 | AC-403, AC-404, F-075, F-074, D-03 | `mac/SentinelCore/Sources/SentinelCore/MasterClock/**`, tests | UI | `SC --filter MasterClock` (all 56 vectors from `tools/vectors/masterclock.json`: `diff <(node tools/test_masterclock.mjs \| grep -E '^(PASS\|FAIL)') <(swift-test case list)` empty); feed-plan negative test reproduces the web's 1.22x and the port's 4.00x; mutants of every comparison/constant (EPS, GAP_S, 1 s restart, 4/8/9/14 s, 48 MB) killed | **100** (frame choice, status, waiting); 85 (feed plan) | K |
| U-39 | Pane store, decoder per pane, display-link driver, never-blocking receive loop | U-38 | AC-417, AC-419, F-075 | `mac/SentinelEye/Playback/{PaneStore,PaneDecoder,DisplayLinkDriver}.swift`, tests | screens | `SC --filter PaneStore`; `XT -only-testing:SentinelEyeTests/PlaybackSoakTests` (4 x 4 Mbit/s synthetic feed, main queue stalled 3 s, 0 lost frames, RSS < 600 MB) | 85 | K |
| U-40 | Playback socket integration: header + cookie, seek (new socket per seek), pre-roll, time labels, budget, speed changes | U-39, U-03, U-26, U-13 | AC-401 (full, with secret), AC-405, AC-406, AC-402, F-073, F-083, W-001..W-008 | `mac/SentinelEye/Playback/PlaybackController.swift`, `mac/SentinelCore/.../Playback/{SeekPlanner,TimeLabel}.swift`, tests | screen layout | `SC --filter Seek`; `PY tools/mac_playback_fixture.py` driven by `XT -only-testing:SentinelEyeTests/PlaybackIntegrationTests` with the secret on (4401/4403 without a header or cookie, admitted with); paused-seek lands on the exact frame 10/10; AC-405 numbers | 85 | K |
| U-41 | Playback screen: chips, day stepper, picker with coverage, transport, speeds, veils, pool pill, recorder time | U-40, U-29 | AC-407..AC-410, AC-420, AC-421, AC-408, AC-409, F-070..F-074, F-084, F-170 | `mac/SentinelEye/Features/Playback/**`, `mac/SentinelCore/.../Playback/{KeyCodes,Speeds}.swift`, tests | timeline (U-42), export (U-45) | `SC --filter PlaybackKeys` (key codes 18,19,20,21,23,22 on four layouts' tables); `XT -only-testing:SentinelEyeUITests/PlaybackTests` against `tools/fake_playback_ws.py` and the rig | 85 | K |
| U-42 | Timeline view and geometry | U-41 | AC-411, F-076, K-006, K-014, B-018 | `mac/SentinelEye/Features/Playback/Timeline/**`, `mac/SentinelCore/.../Playback/TimelineGeometry.swift`, tests | other | `SC --filter Timeline`; `XT -only-testing:SentinelEyeUITests/TimelineTests`; screenshots (SS) | 85 | K |
| U-43 | Skip empty and previous/next event | U-41, U-20 | AC-412, AC-413, F-077, F-078 | `mac/SentinelCore/.../Playback/EventSpans.swift`, `mac/SentinelEye/Features/Playback/EventJump.swift`, tests | other | `SC --filter EventSpans` (vectors from `tools/vectors/eventspans.json` equal Node's); `XT` UI test | 85 | K |
| U-44 | Bookmarks list and ownership rules | U-41 | AC-414, F-079, P-009, B-006 | `mac/SentinelEye/Features/Playback/BookmarksList.swift`, tests | other | `SC --filter BookmarkOwnership`; `XT -only-testing:SentinelEyeUITests/BookmarkTests` | 85 | K |
| U-45 | Export clip UI (trim, packages, keyframe note, multi-clip, retention warnings) | U-41, U-26 | AC-415, AC-416, F-080, F-081, F-085, B-015, K-007, K-015 | `mac/SentinelEye/Features/Playback/Export/**`, `mac/SentinelCore/.../Playback/TrimModel.swift`, tests | export tray (U-50), backend export | `SC --filter Trim`; `XT -only-testing:SentinelEyeUITests/ExportClipTests`; `PY tools/test_export.py` unchanged | 85 | K |
| U-46 | Instant replay | U-34, U-40 | AC-315, F-059, K-003, F-180 | `mac/SentinelEye/Features/Live/InstantReplay.swift`, tests | other | `XT -only-testing:SentinelEyeUITests/ReplayTests` (viewer and operator, start 15 s ago, speed message never sent for viewers) | 85 | K |

### 1.6 Events, bell, exports (group E)

| ID | Title | Deps | Parity / AC | In scope | Extra forbidden | Done when | Mut | Grp |
|---|---|---|---|---|---|---|---|---|
| U-47 | Events screen: filters, results, paging, thumbnails, search, row actions, empty/narrow states | U-29, U-26 | AC-501..AC-505, F-090..F-094, F-097, F-098, K-008, L-008 | `mac/SentinelEye/Features/Events/**`, `mac/SentinelCore/.../Events/**`, tests | preview, CSV | `SC --filter Events` (450 rows sharing 3 timestamps, no skip/duplicate); `XT -only-testing:SentinelEyeUITests/EventsTests` on the rig | 85 | E |
| U-48 | Event preview and CSV export | U-47, U-40 | AC-506, AC-507, F-095, F-096, Q-6 | `mac/SentinelEye/Features/Events/{Preview,CSV}.swift`, tests | other | `XT -only-testing:SentinelEyeUITests/PreviewTests`; CSV byte comparison against the server stream | 85 | E |
| U-49 | Bell, Dock badge and Dock menu | U-47 | AC-510, AC-515, AC-810, F-110, F-111, M-037, L-004, L-020 | `mac/SentinelEye/Features/Bell/**`, `mac/SentinelEye/App/DockMenu.swift`, tests | notifications (U-64) | `SC --filter Bell`; `XT -only-testing:SentinelEyeUITests/BellTests` | 85 | E |
| U-50 | Exports tray, signing key, save/Finder/drag-out, integrity check | U-29, U-26 | AC-511..AC-514, AC-813, F-100..F-104, M-027, M-040, M-041 | `mac/SentinelEye/Features/Exports/**`, `mac/SentinelCore/.../Exports/ExportJobsText.swift`, tests | backend | `SC --filter ExportJobs` (vectors from `tools/test_exportjobs.mjs`); `PY tools/mac_it_export_integrity.py` (download via the app's client equals server file by SHA-256; `tools/test_export.py` 12/12 with the bundled interpreter when available); `XT` UI | **100** on the integrity comparison helper; 85 elsewhere | E |

### 1.7 Settings (group S)

| ID | Title | Deps | Parity / AC | In scope | Extra forbidden | Done when | Mut | Grp |
|---|---|---|---|---|---|---|---|---|
| U-51 | Settings window shell, save bar, validator (every F-122 message) | U-29, U-26 | AC-601, AC-602, F-120, F-121, F-122, B-012 | `mac/SentinelEye/Features/Settings/{Shell,SaveBar}.swift`, `mac/SentinelCore/.../Validation/SettingsValidator.swift`, tests | panes | `SC --filter SettingsValidator`; `XT -only-testing:SentinelEyeUITests/SettingsShellTests` | 85 | S |
| U-52 | Recorder connection and Cameras and channels panes | U-51 | AC-603, AC-604, F-123, F-124, S-001..S-019 | `mac/SentinelEye/Features/Settings/{Connection,Channels}/**`, tests | other panes | `SC --filter ConnectionPane`; `XT` UI against the rig (Test connection, Detect channels) | 85 | S |
| U-53 | First-run setup assistant (placeholder replacement) | U-52 | AC-321, F-068, B-014, Q-17 | `mac/SentinelEye/Features/Onboarding/**`, `mac/SentinelCore/.../Onboarding/PlaceholderMerge.swift`, tests | other | `SC --filter PlaceholderMerge` (the AC-321 example plus renamed and path-override cases); `XT` UI on a fresh scratch data dir | 85 | S |
| U-54 | Display, Channel-zero, Status, Enhancement (models card), This device, This Mac panes | U-51 | AC-605..AC-609, F-125..F-129, F-171, S-020..S-034 | `mac/SentinelEye/Features/Settings/{Display,ChannelZero,Status,Enhancement,ThisDevice,ThisMac}/**`, tests | other | `SC --filter DisplayPane`; `XT` UI | 85 | S |
| U-55 | Recorder notice, lockout flow, role-appropriate wording | U-29, U-26 | AC-221, AC-610, F-063, R-005, P-010 | `mac/SentinelEye/Features/Shell/RecorderNotice.swift`, `mac/SentinelCore/.../API/RecorderHealth.swift`, tests, `tools/mac_it_lockout.py` (rig 401, counts recorder logins) | other | `SC --filter RecorderHealth`; `PY tools/mac_it_lockout.py` (app issues zero logins of its own; breaker file present; retry clears); `PY tools/test_recorder_guard.py` unchanged | **100** on `RecorderHealth` | S |

### 1.8 Account and security administration (group A)

| ID | Title | Deps | Parity / AC | In scope | Extra forbidden | Done when | Mut | Grp |
|---|---|---|---|---|---|---|---|---|
| U-56 | Account page: profile and avatar, password, two-factor, sessions, sign-out | U-27, U-29 | AC-207..AC-212, F-040..F-045, F-174..F-177 | `mac/SentinelEye/Features/Account/**`, `mac/SentinelCore/.../Account/AvatarProcessing.swift`, tests | forced 2FA | `SC --filter Avatar` (4000x3000 fixture to <= 400 000 bytes JPEG); `XT -only-testing:SentinelEyeUITests/AccountTests` | 85 | A |
| U-57 | Forced two-factor modal | U-27 | AC-206, F-010, P-008, B-013 | `mac/SentinelEye/Features/Account/ForcedTwoFactor.swift`, tests | other | `XT -only-testing:SentinelEyeUITests/ForcedTwoFactorTests` (Esc, Cmd-W, scrim, sheet drag all ignored in both steps); mutants of the dismissal guard and of the "limited" decision killed | **100** (gate logic: it is an auth control) | A |
| U-58 | Security administration: Turn on sign-in, accounts, sign-in rules, network access, activity | U-29, U-26 | AC-226, AC-229..AC-231, F-140, F-141, F-144..F-147, M-014, P-012, B-007 | `mac/SentinelEye/Features/Settings/Security/**`, tests | pairing (U-59) | `SC --filter SecurityAdmin`; `XT -only-testing:SentinelEyeUITests/SecurityAdminTests` against a rig with accounts; after "Turn on sign-in" the header alone grants nothing (AC-010 check from the client) | 85 | A |
| U-59 | TV pairing approval, paired devices, session management | U-58 | AC-227, AC-228, F-030..F-033, F-142, F-143, M-012, M-013, X-002 | `mac/SentinelEye/Features/Settings/Security/{Pairing,Devices,Sessions}.swift`, `mac/SentinelCore/.../Account/PairCode.swift`, tests | other | `SC --filter PairCode`; `XT` UI | 85 | A |
| U-60 | Reset sign-in (user authentication, stdin password) | U-27, U-24 | AC-233, NA-015, B-010, Q-9 | `mac/SentinelEye/Features/SignIn/ResetSignIn.swift`, `mac/SentinelCore/.../Account/ResetRunner.swift`, tests | `app/auth.py` | `SC --filter ResetRunner` (fake runner proves argv has no password and stdin carries it); `PY tools/mac_it_reset_signin.py` against a scratch data dir; mutants of the authentication-required branch and of the stdin/argv split killed | **100** (`ResetRunner`, the authentication gate) | A |

### 1.9 Enhancer (group H)

| ID | Title | Deps | Parity / AC | In scope | Extra forbidden | Done when | Mut | Grp |
|---|---|---|---|---|---|---|---|---|
| U-61 | Enhancer popup, ROI, OCR, provenance, degraded states | U-41, U-26 | AC-418, AC-701, AC-702 (degraded), AC-703, F-082, F-150..F-152, K-011, K-016, L-012 | `mac/SentinelEye/Features/Enhancer/**`, tests | installer | `XT -only-testing:SentinelEyeUITests/EnhancerTests` (the ENHANCED label cannot be dismissed while a result shows; original save is enabled whenever result save is); `PY tools/test_enhance_ai.py` and `tools/test_enhance_models.py` unchanged | 85 (provenance logic 100) | H |
| U-62 | **Pending D-11:** on-demand enhancer installer (pinned manifest, SHA-256, `--target` after bundle site) | U-61, U-72 | AC-702, D-11 (a), E-010 | `mac/SentinelEye/Features/Enhancer/Installer/**`, `mac/build/enhancer-manifest.json`, `AGENTS.md`/`SECURITY.md` note (needs approval), tests | `app/enhance_models.py` | `SC --filter EnhancerInstaller` (wrong hash aborts, nothing extracted; path traversal in an archive rejected); `XT` UI with a local fake wheel server | 85 (hash check 100) | H |

### 1.10 Mac-only (group M)

| ID | Title | Deps | Parity / AC | In scope | Extra forbidden | Done when | Mut | Grp |
|---|---|---|---|---|---|---|---|---|
| U-63 | Display-awake assertion, full screen on a chosen display, multiple windows, window frames, display changes | U-33, U-41 | AC-803, AC-804, AC-805, AC-127, M-029..M-032, L-017, L-018 | `mac/SentinelEye/App/{PowerAssertion,DisplayRouting,WindowState}.swift`, tests | other | `SC --filter PowerAssertion` (lifecycle table); `XT` UI with a virtual second display where available; `pmset -g assertions` check recorded | 85 | M |
| U-64 | Local notifications for events | U-49 | AC-806, M-033, L-019, F-062 | `mac/SentinelEye/Features/Notifications/**`, tests | other | `SC --filter NotificationFilter` (throttles, kinds, cameras); `XT` UI with a fake `UNUserNotificationCenter` | 85 | M |
| U-65 | Launch at login, last-window-closed preference | U-24 | AC-809, AC-816, M-036 | `mac/SentinelEye/App/{LoginItem,TerminationPolicy}.swift`, tests | other | `SC --filter LoginItem` (fake `SMAppService`) | 85 | M |
| U-66 | LAN access: preconditions, restart, URL, QR, trusted-network warning | U-24, U-10, U-12, U-58 | AC-120, AC-121, AC-110, M-005, M-006, M-010 | `mac/SentinelEye/Features/Settings/ThisMac/Lan*.swift`, `mac/SentinelEye/Backend/LanAccess.swift`, `tools/mac_it_lan.py`, tests | `app/` | `SC --filter LanAccess` (truth table); `PY tools/mac_it_loopback_audit.py --lan on/off` (lsof); `PY tools/mac_it_lan.py` (unsigned curl gets login page, `/docs` 404, `/api/status` minimal) | 85 | M |
| U-67 | Time presentation and preference store | U-26 | AC-811, AC-812, AC-232, M-042, L-006, L-004..L-020 | `mac/SentinelCore/.../Validation/TimeFormat.swift`, `mac/SentinelEye/Persistence/Preferences.swift`, tests | other | `SC --filter TimeFormat` (recorder +05:30 vs Mac -08:00, DST day, unknown offset); `SC --filter Preferences` | **100** on `TimeFormat` | M |
| U-68 | Data: import, backup/restore, erase, Time Machine flags | U-24 | AC-116..AC-119, M-002, M-038, M-039, Q-11, Q-14 | `mac/SentinelEye/Backend/{DataImport,BackupArchive,DataErase}.swift`, tests | `app/` | `SC --filter Backup` (round trip; row counts of bookmarks and `calibration_history` equal; passphrase wrong key fails); `XT` UI | 85 | M |
| U-69 | Diagnostics, log redaction, egress audit, About and Licences, disk space, Local Network state | U-24, U-30 | AC-112, AC-114, AC-115, AC-125, AC-126, M-007, M-015, M-016, M-018 | `mac/SentinelEye/Backend/{Diagnostics,DiskSpaceMonitor,LocalNetworkProbe}.swift`, `mac/SentinelEye/Features/Help/{About,Licences}.swift`, `mac/build/egress_audit.sh`, tests | other | `SC --filter Redactor` (seeded secrets removed: host, user, password, code, secret, cookie, `Authorization`, `rtsp://u:p@`); `mac/build/egress_audit.sh` static check; `XT` UI | 85 (redactor 100) | M |

### 1.11 Build, release, validation (group R)

| ID | Title | Deps | Parity / AC | In scope | Extra forbidden | Done when | Mut | Grp |
|---|---|---|---|---|---|---|---|---|
| U-70 | Bundle build script: Python, requirements, LGPL ffmpeg, go2rtc, backend copy, hash-based pycs | U-04, U-05, U-06, U-08, U-19, U-21 | AC-122, AC-101 (hash tree), AC-124, M-021, E-018 | `mac/build/{build-bundle.sh,build-ffmpeg.sh,pins.env,verify-bundle.sh}` (from `mac/spikes/bundling/` on `mac/spike-bundling`) | `app/` | `mac/build/build-bundle.sh` from a clean checkout; `mac/build/verify-bundle.sh` (layout, no `.env`/`data`/`.git`/`git`, otool scan 0 forbidden refs, no libx264 (with D-05 (a) also no libx265), pins match SHA-256); `tools/test_export.py` 12/12 under the bundled Python | 85 | R |
| U-71 | **Pending D-05 (a):** build PyAV from sdist against the LGPL ffmpeg | U-70 | AC-910, D-05 | `mac/build/build-pyav.sh`, `mac/build/pins.env` | `app/export.py` | `find <app> -name 'libx26*'` empty; `av.codec.Codec('libx264','w')` raises; `tools/test_export.py` 12/12; a signed export verifies (ask first: build tools) | 85 | R |
| U-72 | Signing, entitlements, DMG, checksum (private build) | U-70, U-21 | AC-123, AC-905, M-022, D-09 | `mac/build/{sign.sh,make-dmg.sh}`, entitlements narrowed to `python3.14` where possible, README install section | secrets (never in repo) | `codesign --verify --deep --strict` before and after a 5 min run; `hdiutil verify` VALID; SHA-256 file; (ask first: `dmgbuild`) | 85 | R |
| U-73 | Release workflow (GitHub Actions: build, sign with secrets, upload DMG + checksum + licences + LGPL source offer). **Blocked until D-05 decided; readiness gate: the validation units must be done** | U-72, U-71, U-74, U-75, U-76, U-78 | AC-905, AC-910, D-09, D-05 | `.github/workflows/release.yml` (new) | other workflows | workflow lint; dry run on a tag in a fork or with `workflow_dispatch` on the branch; no secret echoed (log grep) | 85 | R |
| U-74 | Soak test harness | U-72, U-41, U-33 | AC-907, M-003, M-017 | `mac/build/soak.sh`, `tools/mac_it_soak_report.py` | other | a 10-minute smoke run of the harness passes and writes its report; the 4-hour run is the unit's final evidence | 85 | R |
| U-75 | Clean-install smoke test | U-72, U-27, U-33, U-53 | AC-906, M-001, M-002, M-007 | `mac/build/smoke.sh` | other | script run on a fresh user or VM: install, launch to setup assistant in under 15 s, rig recorder added, 4 tiles live, quit, no residual process or port | 85 | R |
| U-76 | `MANUAL_TEST.md` | U-41, U-33, U-66 | AC-908 | `docs/mac/MANUAL_TEST.md` | all code | every MR in SPEC section 6 appears with steps and expected observation (a script greps `MR` in SPEC and checks each AC id appears in the file) | n/a | R |
| U-77 | Docs: README Mac section, `docs/SPEC.md` hook notes, uninstall help, AGENTS.md pointers | U-04..U-19 | AC-911, M-039 | `README.md`, `docs/SPEC.md`, `docs/mac/**` | code | doc review; `git diff --stat` shows docs only | n/a | R |
| U-78 | Accessibility audit: VoiceOver label walk of every window, 24-image appearance set (3 toggles x Dark/Light x 4 screens), live reaction to System Settings toggles | U-33, U-41, U-47, U-51, U-28 | AC-807, AC-808, M-034, M-035 | `mac/SentinelEyeUITests/AccessibilityWalkTests.swift`, `docs/mac/screens/**` (synthetic footage only) | feature code except label fixes in their own views (each fix is a one-line change reported) | `XT -only-testing:SentinelEyeUITests/AccessibilityWalkTests` (fails on any control with an empty label); the 24 screenshots committed and listed in the report | 85 | R |

### 1.12 Optional web and backend fixes, **pending user approval** (they change behaviour for `run.sh` and Docker users)

| ID | Title | Deps | Parity | In scope | Done when | Grp |
|---|---|---|---|---|---|---|
| U-80 | W: `wcplayer.js` passes only bytes **ahead of T** to `feedPlan` (stall fix; 1.22x at 4x on the web) | U-38 | D-03 finding, F-075 | `web/js/wcplayer.js`, `tools/test_masterclock.mjs` (added case), `tools/test_wcplayer_feed.mjs` (new) | `node tools/test_masterclock.mjs`; new node test reproduces 4.00x; shell revision bumped in all three places together (`web/sw.js`, `web/css/app.css`, `tools/test_shell_update.mjs`) and `node tools/test_shell_update.mjs` | W |
| U-81 | W: B-001 Shift+1..6 by `e.code` | U-01 | B-001 | `web/js/playback.js`, `web/js/ui.js`, test | `node --check`; new node test; revision bump | W |
| U-82 | W: B-002 fail closed when `me` throws | U-01 | B-002 | `web/js/main.js`, test | node test; revision bump | W |
| U-83 | W: B-003 shortcut overlay generated from bindings; B-007 audit labels; B-011 dropdown 7 values; B-012 `maxlength 40`; B-006/B-008 permission-aware buttons | U-01 | B-003, B-006, B-007, B-008, B-011, B-012 | `web/js/{ui,security,settings,events,live}.js`, tests | node tests; revision bump | W |
| U-84 | B: B-009 redact channel path overrides for non-admins in `GET /api/settings`; B-020 docstring fix (`auth.py:5-6`) | U-01 | B-009, B-020 | `app/server.py` (`get_settings`), `app/auth.py` (comment), `tools/test_auth_http.py` | `PY tools/test_auth_http.py`; `PY tools/test_auth_core.py`; breaks nothing for admins | B |
| U-85 | B: everyone-version of the chained `_main_h264` source (removes the DVR password from `argv` for Docker users, one recorder session fewer) | U-17 | M-009, D-13 | `app/go2rtc.py`, tests | `PY tools/test_go2rtc_config.py`; rig `ps` scan | B |
| U-86 | B: always-on go2rtc credentials for `run.sh`/Docker | U-18 | SEC-b | `app/go2rtc.py`, `run.sh`, compose | all existing suites; Docker tests | B |

## 2. Dependency graph

```mermaid
flowchart TD
  U01[U-01 CI] --> U02[U-02 harness]
  U02 --> U03[U-03 playback client vs real handler]
  U01 --> U04[U-04 FFMPEG/FFPROBE] --> U05[U-05 GO2RTC]
  U01 --> U06[U-06 VERSION]
  U01 --> U07[U-07 WEBRTC bind] --> U08[U-08 exec quoting*]
  U01 --> U09[U-09 chmod 0600*]
  U01 --> U10[U-10 docs closed*]
  U01 --> U11[U-11 appsecret] --> U12[U-12 HTTP gate] --> U13[U-13 WS gate]
  U02 --> U14[U-14 go2rtc auth discovery]
  U11 --> U15[U-15 derivation + config]
  U14 --> U15
  U15 --> U16[U-16 backend go2rtc calls]
  U13 --> U16
  U15 --> U17[U-17 chained source]
  U16 --> U18[U-18 rig auth integration]
  U17 --> U18
  U01 --> U19[U-19 guardian.py]
  U01 --> U20[U-20 contract fixtures]
  U01 --> U21[U-21 project skeleton]
  U03 --> U21
  U21 --> U22[U-22 security core]
  U11 --> U22
  U21 --> U23[U-23 env, ports, data dir]
  U19 --> U24[U-24 supervisor]
  U22 --> U24
  U23 --> U24
  U12 --> U24
  U07 --> U24
  U24 --> U25[U-25 instance safety]
  U21 --> U26[U-26 API client + models]
  U20 --> U26
  U12 --> U26
  U26 --> U27[U-27 session + sign-in]
  U24 --> U27
  U21 --> U28[U-28 design system]
  U27 --> U29[U-29 shell + roles]
  U28 --> U29
  U29 --> U30[U-30 toasts, menus, keys]
  U22 --> U31[U-31 RTSP + depacketizer]
  U18 --> U31
  U31 --> U32[U-32 decoder + tile status]
  U32 --> U33[U-33 live wall]
  U29 --> U33
  U33 --> U34[U-34 focus + zoom]
  U33 --> U35[U-35 bookmarks, badges]
  U34 --> U36[U-36 filters]
  U33 --> U37[U-37 fullscreen, autohide]
  U20 --> U38[U-38 master clock]
  U21 --> U38
  U38 --> U39[U-39 panes + display link]
  U39 --> U40[U-40 playback integration]
  U03 --> U40
  U13 --> U40
  U26 --> U40
  U40 --> U41[U-41 playback screen]
  U29 --> U41
  U41 --> U42[U-42 timeline]
  U41 --> U43[U-43 skip empty]
  U41 --> U44[U-44 bookmarks list]
  U41 --> U45[U-45 export clip UI]
  U34 --> U46[U-46 instant replay]
  U40 --> U46
  U29 --> U47[U-47 events]
  U47 --> U48[U-48 preview + CSV]
  U47 --> U49[U-49 bell + dock]
  U29 --> U50[U-50 exports tray]
  U29 --> U51[U-51 settings shell] --> U52[U-52 connection + channels] --> U53[U-53 onboarding]
  U51 --> U54[U-54 other panes]
  U29 --> U55[U-55 recorder notice]
  U27 --> U56[U-56 account] 
  U27 --> U57[U-57 forced 2FA]
  U29 --> U58[U-58 security admin] --> U59[U-59 pairing + sessions]
  U27 --> U60[U-60 reset sign-in]
  U41 --> U61[U-61 enhancer popup] --> U62[U-62 installer, D-11]
  U33 --> U63[U-63 display awake, windows]
  U49 --> U64[U-64 notifications]
  U24 --> U65[U-65 login item]
  U58 --> U66[U-66 LAN]
  U10 --> U66
  U26 --> U67[U-67 time + prefs]
  U24 --> U68[U-68 data import, backup]
  U30 --> U69[U-69 diagnostics, egress, about]
  U04 --> U70[U-70 bundle build]
  U08 --> U70
  U19 --> U70
  U21 --> U70
  U70 --> U71[U-71 PyAV, D-05]
  U70 --> U72[U-72 sign + DMG]
  U72 --> U75[U-75 clean-install smoke]
  U27 --> U75
  U33 --> U75
  U53 --> U75
  U72 --> U74[U-74 soak]
  U41 --> U74
  U33 --> U74
  U71 --> U73[U-73 release workflow]
  U72 --> U73
  U74 --> U73
  U75 --> U73
  U76 --> U73
  U78 --> U73
  U41 --> U76[U-76 MANUAL_TEST.md]
  U33 --> U76
  U66 --> U76
  U19 --> U77[U-77 docs]
  U33 --> U78[U-78 accessibility audit]
  U41 --> U78
  U47 --> U78
  U51 --> U78
  U28 --> U78
```
`*` = everyone-fix pending approval.

## 3. Critical path

Computed strictly from the "Deps" column (depth of a unit = 1 + the deepest dependency; U-01 = 1). The longest chain to the release unit
has **13 nodes**:

**U-01 -> U-02 -> U-03 -> U-21 -> U-22 -> U-24 -> U-27 -> U-29 -> U-51 -> U-52 -> U-53 -> U-75 -> U-73**

(U-22 and U-23 tie at depth 5 before U-24; U-21 waits on U-03 by design, so the playback client precedes the project skeleton.) The release
unit U-73 additionally waits on U-72, U-71, U-74, U-76 and U-78, all shallower than U-75 (depths 6, 6, 10, 11, 10 against U-75's 12), so they
are off the critical path but gate the release. Feeders that must be ready when the chain reaches them: U-19, U-12, U-07 before **U-24**;
U-20, U-12 before **U-26**; U-04, U-05, U-06, U-08, U-19 before **U-70** (which gates **U-72**).

Risk path (shorter by two units, so it has two units of slack; it is the one most likely to change the plan):
**U-01 -> U-02 -> U-14 -> U-15 -> U-16 -> U-18 -> U-31 -> U-32 -> U-33 -> U-75 -> U-73** (11 nodes). **U-14 is the main schedule risk**: it answers
whether go2rtc v1.9.14 can enforce credentials on loopback, whether its `exec:` and `ffmpeg:` sources carry them, and the exact key names.
If it cannot enforce on loopback and has no switch, SEC-b item 6 applies, the Live group (U-31 onward) is re-scoped by the orchestrator
and the path above grows. Start U-14 the moment U-02 lands.

**Decision gates**: D-05 blocks U-73 only (U-72 produces a private DMG regardless); D-11 blocks U-62 only; D-10 needs no unit (one menu
item in U-69); the three everyone-fixes (U-08, U-09, U-10) must be approved before U-70 consumes them, otherwise U-70 builds with the
guardian umask (U-19) and a documented gap for AC-004 (encrypted streams under `Application Support` do not start: U-08 is therefore
**required**, not optional, for a working encrypted-recorder app); the optional units U-80..U-86 never block the Mac release.

**Parallelism after U-03**: B1 (U-04..U-10), B2 (U-11..U-13), B3 (U-14..U-19) and U-20 all run in parallel; Swift foundations (U-21..U-23, U-28) start as soon as
U-03 and U-01 are merged; L, K, E, S, A, H, M groups open as their shared dependencies (U-29 for screens, U-26 for API) land, and then run in parallel to each other.
