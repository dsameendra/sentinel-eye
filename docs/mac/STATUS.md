# Sentinel Eye for macOS: status

Where the Mac work stands. Decisions are in [DECISIONS.md](DECISIONS.md), the parity list in [PARITY.md](PARITY.md),
spike evidence in `docs/mac/spikes/`, specification in [SPEC.md](SPEC.md), work breakdown in [PLAN.md](PLAN.md). This file
records what is known from those documents and from reports to the spec-writer; it does not claim any command was re-run in
the writing session (the spec-writer has no shell).

## Phases

| Phase | What | State |
|---|---|---|
| 0 | Parity inventory (`PARITY.md`, backend and frontend inventories) | **Done** |
| 1 | Four feasibility spikes: live (SPIKE-1), playback (SPIKE-2), bundling (SPIKE-3), lifecycle (SPIKE-4), plus decisions and this status | **Done** (this branch) |
| 2 | Specs with testable acceptance criteria per parity ID | **Approved 2026-12-17.** Spec and plan at revision 3 (reviewer R1-R16, red-team RT1-RT19, then the user's checkpoint answers below) |
| 3 | Test-first backend hook units, then the app (units in PLAN order) | **In progress**, see "Phase 3 units" |
| 5 | Release (identity, secrets, `release` Environment, tag, publish) | **Blocked on the user's explicit "approved"**; PLAN U-72/U-73/U-93's release script are dry runs until then |

### Phase 2 checkpoint answers (user, 2026-12-17)

| # | Answer |
|---|---|
| 1 | D-05: (a) build PyAV from source against our LGPL ffmpeg. Decided (U-71) |
| 2 | D-10: include a built-in updater, Sparkle (option b), Downer/Earmark pattern; feed `https://github.com/dsameendra/sentinel-eye/releases/latest/download/appcast.xml`, EdDSA key account `sentineleye`, build-number guard, placeholder-key refusal, "Check for Updates…" item, Sparkle's first-run consent prompt. The user approved this off-LAN call (U-93, U-96) |
| 3 | D-11: (a) on-demand enhancer with CI-built wheels, embedded pinned manifest, RT13 hardening. Decided (U-62, U-96) |
| 4 | N/A list approved. The app is **standalone with no missing functionality**. No Mac TV mode; instead AirPlay to a TV (M-043, M-044, U-94 spike, U-95); Chromecast N/A (NA-016, no macOS Cast SDK) |
| 5 | RA-05..RA-20 accepted (Decided) |
| 6 | All optional everyone-fixes approved, including U-86: U-80..U-90 are core units, still test-first, off the Mac critical path, serialised per file chain |
| 7 | Credentials record at `~/Desktop/SentinelEye-release-credentials.md`, mode 0600 (iCloud sync accepted); the `.p12` file itself is never stored there |
| 8 | Protected GitHub Environment `release`, required reviewer `dsameendra`; U-73 creates it with `gh api` when the release is approved; signing secrets scoped to it |
| 9 | Release go-ahead: **not given**; still the Phase 5 "approved" |
| 10 | Clean-Mac smoke test: a fresh local macOS user account |
| 11 | Parity screenshots: computer-use screenshots |

Dependencies the Mac app needs (xcodegen, mutmut, muter, dmgbuild, PyAV build tools, Sparkle) are pre-approved by the user's brief if pinned, justified and licence-checked; each is recorded in DECISIONS D-17 by the unit that adds it.

### Phase 3 units (as reported by the orchestrator; not re-run by the spec-writer)

| Unit | PR | State |
|---|---|---|
| U-01 CI | #16 | **MERGED to `macapp` 2026-12-17** after all gates (evidence below). CI fact: runner `macos-26`, Xcode 26.6, Swift 6.3.3 |
| U-11 `appsecret.py` | #17 | **MERGED to `macapp` 2026-12-17** after all gates (evidence below). Decisions in DECISIONS D-20 |
| U-04 `SENTINEL_FFMPEG`/`SENTINEL_FFPROBE` | #18 | **MERGED to `macapp` 2026-12-17** after all gates (evidence below) |
| U-12 `principal_for` gate | #24 | **MERGED to `macapp`** (as reported by the orchestrator; no-accounts admin only for the macOS app when its secret is set) |
| U-10 docs closed | #22 | **MERGED to `macapp`** (as reported by the orchestrator) |
| U-06 `SENTINEL_VERSION` | #21 | **MERGED to `macapp`** (as reported by the orchestrator) |
| U-97 pin CI actions to SHAs | #26 | **MERGED to `macapp`** (2026-12-18, as reported by the orchestrator; logged frozen-test change to U-01's equality test) |
| U-13 WebSocket app-secret gate | #27 | **MERGED to `macapp`** (2026-12-18, as reported by the orchestrator; `tools/test_app_gate_ws.py` exists) |
| U-91 hello endpoint (v1) | #28 | **MERGED to `macapp`** (2026-12-18). Its frozen tests and vector are v1 and change under U-98 (logged then) |
| U-19 guardian + `launch.py` | #25 | **MERGED to `macapp`** (2026-12-18). Red-team items routed on: containment contract, guardian-death watch (AC-131), from-scratch environment (AC-132) to U-24/U-25; hardened runtime (AC-133) to U-72 |
| U-02 harness + stub backend | #23 | **MERGED to `macapp`** (2026-12-18, as reported by the orchestrator). Its stub hello and frozen test change under U-98 (logged then) |
| U-05 `SENTINEL_GO2RTC` + `SENTINEL_WEBRTC_BIND` + listener set | #32 | **MERGED to `macapp`** (2026-12-18, as reported by the orchestrator); tests `tools/test_go2rtc_bin.py`, `tools/test_webrtc_bind.py`, `tools/mac_it_go2rtc_listeners.py`, `tools/test_go2rtc_watchdog.py` |
| U-20 contract fixtures and `.mjs` CI wiring | n/a | **MERGED to `macapp`** (2026-12-18, as reported by the orchestrator) |
| U-99 CI venv step | #33 | **MERGED to `macapp`** (2026-12-18, as reported by the orchestrator) |
| U-03 native playback client vs real handler | n/a | **In progress** |
| U-08 secret-gated exec quoting | n/a | **In progress** |
| U-98 D-18 rev 2 channel binding | n/a | **In review** (specified 2026-12-18: PLAN U-98, SPEC SEC-a2, AC-025..AC-029; experiments E1..E4 done) |
| U-14 go2rtc auth discovery | n/a | **Done (SPIKE-5, SPIKE-8): STOP result, handled by SEC-b rev 2** (below, finding 17); no probe tests written |
| Docs PRs | #15, #19, #20, #29 | Merged (#29: revise D-18, channel-bound hello, explicit LAN sockets, programmatic uvicorn) |
| SEC-b rev 2 docs (this change) | n/a | **Spec, plan and decisions updated 2026-12-18** (SPEC SEC-b, AC-012..AC-016, AC-022 retired, AC-031..AC-036 new, AC-110, AC-301/302 rewritten; PLAN U-15..U-18, U-31 rewritten, U-86 re-scoped, U-100 new, U-101 future; DECISIONS D-02 amended, D-12 item 6) |

**Merged on `macapp` (as of 2026-12-18, per the orchestrator): U-01, U-02, U-04, U-05, U-06, U-10, U-11, U-12, U-13, U-19, U-20, U-91, U-97, U-99. In progress: U-03, U-08, U-98.**

Gate evidence per merged unit (as reported by the orchestrator; not re-run by the spec-writer):

| Unit | Review | Mutation | Red-team | Notes |
|---|---|---|---|---|
| U-01 | APPROVED twice | 35/35, then 65/65, then 22/22 on the strict script after test additions | 1 HIGH and 2 MEDIUM fixed; recheck LOW fixed | Had a logged frozen-test change (see `docs/mac/FROZEN.md`) |
| U-11 | APPROVED twice | 100% of non-equivalent mutants. Equivalents: codec-name case; `rstrip`/slice of a 44-char base64 | 2 MEDIUM and 2 LOW fixed | The in-process `copyreg` limit is documented; no behaviour test is possible (reason recorded) |
| U-04 | APPROVED three times | 15/15 on `binpath`; hand-made thumbnails mutants all killed after tests were added | HIGH (whitespace path breaks go2rtc) and MEDIUM (`TimeoutExpired` path leak) fixed | LOW not fixed, documented: binary vanishing after start surfaces as unknown dimensions or no HW encoder |

Tests of U-01, U-04 and U-11 are frozen (`docs/mac/FROZEN.md`).

### Environment notes

- `tools/test_enhance_models.py` fails locally with `OSError: [Errno 11] Resource deadlock avoided` at `import torch`. Cause: iCloud-synced `.venv` files. Pre-existing, not a regression; CI is unaffected.
- iCloud created conflict duplicates inside `.git` (`index 2`, `refs/heads/mac/u01-ci 2`); they were moved to the scratchpad. **Pending question to the user:** move the repo out of `~/Documents`.
- Transient CI issues seen: an apt 403 from packages.microsoft.com on ubuntu (a rerun fixed it), and GitHub merge API errors for about 10 minutes.
- **Pending user settings:** make the macOS CI check required, and turn on branch protection with code-owner review on `macapp` (`.github/CODEOWNERS` exists).

**Gate policy.** Per unit: test-author -> freeze -> runner -> implementer -> runner -> reviewer. Mutation and red-team run per unit for M100 units and per file-chain group otherwise, always in fresh instances. **Live monitoring** is in Rex (Monitor tab).

## Branches

| Branch | Holds |
|---|---|
| `macapp` | Base branch for the Mac work. Contains the backend and frontend inventories (commit `fcfb86b`) and the subagent roles (`83c81ac`) |
| `mac/parity` | `docs/mac/PARITY.md` (parity inventory, open questions Q-1..Q-17) |
| `mac/phase1` | This branch: spike write-ups under `docs/mac/spikes/`, `DECISIONS.md`, `STATUS.md`, `SPEC.md`, `PLAN.md` |
| `mac/spike-live` | Spike 1 code in `mac/spikes/live/` (SwiftPM; RTSP client, depacketizers, VideoToolbox tiles, matrix results) |
| `mac/spike-playback` | Spike 2 code in `mac/spikes/playback/` (Swift port of the master clock, fake playback WS, scenarios, 56-case tests) |
| `mac/spike-bundling` | Spike 3 code in `mac/spikes/bundling/` (build, prove, ffmpeg LGPL build, pins, entitlements); also a small `app/export.py` change for `SENTINEL_VERSION` that has not been adopted (D-12) |
| Spike 4 branch (name not stated in `SPIKE-4-lifecycle.md`) | Spike 4 code in `mac/spikes/lifecycle/` (SwiftUI app, `guardian.py`, `lan_probe.py`, `test_lifecycle.sh`); no change to `app/` |

## Gate results so far

| Gate | Result | Source |
|---|---|---|
| CI baseline (py_compile, `node --check`, `tools/test_ws_routes.py`) | Reported as passing by the orchestrator; not re-run by the spec-writer (no shell) | orchestrator |
| Live: 16 tiles, no drops or decode errors, HW and SW | Pass on the synthetic rig. Reconnect: first tile 1.9 s, all 16 by 3.9 s after killing go2rtc | SPIKE-1 |
| Playback: frame choice | Pass. 0 mismatches in about 66 000 pane-ticks; 10/10 paused-seek landings; 56/56 master-clock cases identical to Node | SPIKE-2 |
| Bundling: relocatable signed app | Pass. 252 MB app, 120.7 MB (ULMO) or 139.8 MB (UDZO) DMG, 0 forbidden dependency references, `codesign --verify --deep --strict` valid, `tools/test_export.py` 12/12 under the bundle | SPIKE-3 |
| Lifecycle: no orphans | Pass. 4/4 scenarios, run twice, each asserting the intended mechanism | SPIKE-4 |
| Real recorder | **Not run, by rule.** H.265 hardware decode, real playback behaviour, Local Network prompt and denial are manual checks for the user | all spikes |

## Open findings

| # | Finding | Where | Disposition |
|---|---|---|---|
| 1 | `/docs`, `/redoc`, `/openapi.json` reachable by viewers (rig: 58-path OpenAPI incl. admin routes) | PARITY B-016, `server.py:92` | Secret-gated fix for the Mac app (PLAN U-10, no approval needed); everyone version approved (U-88) |
| 2 | `go2rtc.source_for` does not quote exec paths; `Application Support` has a space, so encrypted streams would break | SPIKE-3 | Secret-gated fix (PLAN U-08, no approval needed); everyone version approved (U-87) |
| 3 | PyAV wheel bundles GPL libx264/libx265 (used only by `app/export.py`) | SPIKE-3 | Decided 2026-12-17: D-05 (a), PLAN U-71 |
| 4 | Web stall: `web/js/wcplayer.js` passes total encoded bytes to `feedPlan`, so a high-bitrate pane can hold its own feed and stall the clock (1.22x effective at 4x) | SPIKE-2 finding 1 | Approved web unit U-80 (2026-12-17); native port avoids it (D-03) |
| 5 | Known web bugs B-001..B-020 (20 rows) with the intended Mac behaviour for each | PARITY section B | Mac implements the "Mac approach" column; web fixed by the approved B-row units (U-81..U-84) |
| 6 | Recorder password visible in go2rtc/ffmpeg argv through `ps` when Stream Encryption is off; **rev 2: the derived go2rtc passwords may also appear in the argv of relays and ffmpeg children** | PARITY M-009 | Experiment in PLAN U-14 (all descendants, all three secrets); fail-closed default is STOP and escalate (D-13) |
| 7 | `playback.db` is described as a safe-to-delete cache (`auth.py:5-6`, `inventory/backend.md`) but holds bookmarks and `calibration_history` | PARITY B-020 | Treat as user data (D-13); docstring fix is a backend unit (U-84) |
| 8 | Supervisor has no start timeout | SPIKE-4 | Add in implementation (D-07) |
| 9 | Python code hangs when run from a source tree under `~/Documents` (TCC/iCloud) | SPIKE-4 | Run only from the bundle and `~/Library` (D-04) |
| 10 | Other data-dir files (`playback.db`, `exports/`, `thumbnails/`, `enhance/`) rely on the 0700 directory, not their own mode | PARITY M-009 | Acceptance test in spec (D-13) |
| 11 | Seed channels `c1`..`c8` cause ghost cameras after onboarding | PARITY B-014 | Mac onboarding replaces placeholders (F-068, Q-17) |
| 12 | **New (rev 2).** SPIKE-3 launched `python3.14 -I -B -m uvicorn --app-dir`; under `-I` the script directory is not on `sys.path`, so `auth.py` (`from settings import DATA`, line 15) and any other flat-import script fail. The relay is started by go2rtc without flags and works only through the script-directory path | `app/auth.py:15`, `app/hikrelay.py:18-20`, `app/go2rtc.py` `source_for` | One canonical bootstrap `launch.py` (SPEC 1.1, PLAN U-19, AC-128) |
| 13 | **New.** Port squatting in a backend restart gap: a process that binds the server port receives the app secret and cookie and can spoof the no-accounts admin answer | `app/auth_api.py:58-71` | Mutual-authentication handshake on every connection (D-18, AC-020/AC-021); random loopback port while LAN is off (RT5); **rev 1 insufficient against a relay, see finding 16 (D-18 rev 2)** |
| 14 | Hosted runner is `macos-26`, Xcode 26.6, Swift 6.3.3 (U-01 CI log); hosted macOS runners are VMs | PLAN U-01 | Swift must build with 6.3 and the macOS 26 SDK; LOCAL-ONLY tag for hardware-dependent checks (D-16) |
| 16 | **New (red-team U-91, 2026-12-18).** The D-18 hello (rev 1) does not stop a **relay** between the app and the real backend: it forwards the hello, returns the valid proof, then receives `X-Sentinel-App` and the cookie. Openings: LAN mode (`0.0.0.0:P` shadowed by a more specific `127.0.0.1:P` bind) and reconnects to a stale port | SPEC SEC-a2 (rev 2) | **D-18 rev 2**: channel-bound proof (v2), credentials only on the verified connection, `--no-proxy-headers`, no wildcard bind, libproc listener ownership; AC-025..AC-030; PLAN U-98 (red-team additions: best-effort libproc check, single transport allow-list lint, no `SO_REUSEPORT`, v1 refusal, nil local endpoint, `launch.py` same-process exec, respawn rate limit). Residual accepted: a relay can deny service. Unix-domain socket recorded as the fallback. Experiments E1..E4 are done (2026-12-18; raw evidence in `docs/mac/spikes/SPIKE-6-d18.md`); the cross-uid bind and the LAN data path remain MANUAL_TEST items |
| 17 | **New (2026-12-18, SPIKE-5, SPIKE-7, SPIKE-8).** go2rtc 1.9.14 (and 1.11.0) cannot require RTSP credentials for loopback clients and offers Basic only; `{output}` and `ffmpeg:` sources need the RTSP listener; a `webrtc/offer` inside the allowed `/api/ws` bypasses `allow_paths`; **go2rtc's default config contacts Google and Cloudflare STUN on the first WebRTC offer (measured), which breaks AGENTS.md's no-off-LAN rule for `run.sh` and Docker today** | SPIKE-5, SPIKE-8 E1, E5, E6 | **SEC-b rev 2 and D-02 amended**: live video as fMP4/MSE through the backend (no Swift RTSP client; AC-022 retired); go2rtc API on a unix socket with `local_auth` and `allow_paths ["/api/streams", "/api/ws"]`; random RTSP port and unguessable names, residual (a process that learns a name can publish into it) accepted; proxy forwards only `mse`; U-100 (`ice_servers: []` for everyone) and U-101 (RTSP off, future); LAN decision (2026-12-18): the proxy forwards only `mse` with LAN off and also `webrtc/*` for signed-in sessions with LAN on, candidates limited to the chosen LAN address, no STUN (AC-036; phone/TV part MR) |
| 15 | **New (red-team report, not observed here).** `~/Desktop` is iCloud-synced on this Mac (Finder `FXICloudDriveDesktop=1`), so the earlier plan to keep a signing-credentials record there is withdrawn | D-09 | Decided 2026-12-17: record at `~/Desktop/SentinelEye-release-credentials.md` (0600, iCloud sync accepted); no key material there |

### Follow-ups

- **U-101 (RTSP off via exec pipe mode) is P1: the first follow-up after v1** (SEC-b red-team F3, 2026-12-18). Other local users can read go2rtc's internal stream names from `ps` while a stream is active and publish into them over RTSP (second producer observed, legitimate feed still served, no injection shown, takeover unmeasured). It needs the user's real-recorder validation (Phase 5 or after; `tools/NOTES.md` timing pitfalls).
- **U-100 and U-102** (everyone-fixes from the red-team, under "do all fixes"): U-100 adds a Docker golden/smoke check for `ice_servers: []` (not yet verified under Docker); U-102 applies the `/ws` signalling filter to `run.sh`/Docker, with a manual phone check under Docker. SEC-b red-team F1/F2 are in SPEC AC-014, AC-037..AC-040; reproducers are in the orchestrator's scratchpad `rt-secb/`, not in the repo.

- **Surface omitted channels to the user** (U-08 review nit, 2026-12-18): when `desired_streams` omits a channel because its path contains an unsupported character (AC-004), status/Settings shows that camera as unavailable with the reason "its path contains an unsupported character". Assign to the Settings/status UI unit (U-54, with the Status pane); it needs a status field from the backend, which the U-08 unit does not add.

## Pending user decisions

| Item | What | State |
|---|---|---|
| Phase 5 go-ahead | Create the self-signed identity, the `release` Environment and secrets, tag and publish (D-09) | **Only item still pending.** Until "approved", U-72, U-73 and U-93's release script are dry runs |

Everything else from the Phase 2 checkpoint is decided (answers above): D-05, D-10, D-11, D-19, the N/A list, RA-05..RA-20 (PARITY Q-5..Q-17), U-80..U-90, credentials record, `release` Environment, clean-Mac test, screenshots.

## Next steps

1. Merged (as of 2026-12-18): U-01 #16, U-02 #23, U-04 #18, U-05 #32, U-06 #21, U-10 #22, U-11 #17, U-12 #24, U-13 #27, U-19 #25, U-20, U-91 #28, U-97 #26, U-99 #33, plus docs PRs #15, #19, #20, #29. In progress: U-03, U-08, U-98 (in review). **Next:** U-08, then U-09, U-100, U-15..U-18 (go2rtc exposure, SEC-b rev 2), then the Swift foundations U-21 onward and U-31 (fMP4 client). Deferred follow-ups and their owners are in PLAN section 1.14.
   - **Risks and notes (2026-12-18):** iCloud conflict duplicates inside `.git` keep recurring (move the repo out of `~/Documents` is still the pending question); the git-ops role was fixed; environment notes above still apply. U-19 red-team items: (a) process-group containment is the guardian's contract and a descendant that calls `setsid`/`setpgid` is out of reach, so the U-25 orphan sweep is the backstop and AC-907 counts after it (SPEC 1.1); (b) U-24 must watch the guardian's own exit and `killpg` itself (AC-131, scenario 5 of `test_lifecycle.sh`); (c) U-24 builds the guardian environment from scratch (AC-132) and U-72 signs the bundled python with the hardened runtime (AC-133); (d) `launch.py` module mode is allow-listed (done in U-19, AC-128 (g)).
   - Deferred notes: (a) the experiment results (E1 bind, E2 keep-alive/upgrade/scope, E3 proxy headers, E4 programmatic sockets) replaced the placeholders in SPEC SEC-a2, AC-025..AC-029, PLAN U-98 and DECISIONS D-18 rev 2; the raw evidence goes to `docs/mac/spikes/SPIKE-6-d18.md` (being produced); (b) **MANUAL_TEST items (MR) to add in U-76:** cross-uid bind attempt on `127.0.0.1:P` from the clean account (E1, untested) and a phone reaching `LAN-IP:P` (E4 data path, untested); (b2) **design change from E4:** the backend is always started by a new `Resources/serve.py` (U-98), so U-19, U-24 and U-66 follow it; (b3) E2 stays a regression guard: if a future uvicorn breaks the upgrade as second request, STOP and use the Unix-domain-socket fallback in D-18 rev 2; (c) PLAN section 3 "Rev 3 check" depths for U-93 and later were computed before U-98 and are one deeper on the main chain; (d) `README.md` and `docs/SPEC.md` mention of hello v2 is U-98's AC-911 note.
2. Land units in PLAN order: backend hook chains (go2rtc: U-04, U-05, U-08, U-09, U-100, U-15..U-18; auth: U-11, U-12, U-13, U-91, U-98) in parallel with the Swift foundations (U-21, U-23, U-28). U-14 is done (finding 17); the go2rtc exposure chain is now U-100, U-15..U-18.
3. Start U-94 (AirPlay spike) once U-21 exists; U-93 (Sparkle) after U-21, U-72, U-30, U-69; U-95 after U-94, U-93, U-63, U-34, U-41.
4. Phase 5 only after the explicit go-ahead, and after the manual checks listed in D-02, D-08 and D-09 (a real TV for AirPlay is MR).
