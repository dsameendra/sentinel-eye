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
| 2 | Specs with testable acceptance criteria per parity ID, then test-first backend hook units, then the app | **Spec and plan written; revision 2 applied** (reviewer findings R1-R16 and red-team findings RT1-RT19). Waiting on the checkpoint questions below |
| 5 | Release (identity, secrets, tag, publish) | **Blocked on the user's explicit go-ahead**; PLAN U-72/U-73 are dry runs until then |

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
| 1 | `/docs`, `/redoc`, `/openapi.json` reachable by viewers (rig: 58-path OpenAPI incl. admin routes) | PARITY B-016, `server.py:92` | Secret-gated fix for the Mac app (PLAN U-10, no approval needed); everyone version is optional (U-88, approval) |
| 2 | `go2rtc.source_for` does not quote exec paths; `Application Support` has a space, so encrypted streams would break | SPIKE-3 | Secret-gated fix (PLAN U-08, no approval needed); everyone version optional (U-87) |
| 3 | PyAV wheel bundles GPL libx264/libx265 (used only by `app/export.py`) | SPIKE-3 | **Pending user: D-05** |
| 4 | Web stall: `web/js/wcplayer.js` passes total encoded bytes to `feedPlan`, so a high-bitrate pane can hold its own feed and stall the clock (1.22x effective at 4x) | SPIKE-2 finding 1 | Optional web unit U-80 (approval); native port avoids it (D-03) |
| 5 | Known web bugs B-001..B-020 (20 rows) with the intended Mac behaviour for each | PARITY section B | Mac implements the "Mac approach" column; web unchanged unless the optional B-row units are approved |
| 6 | Recorder password visible in go2rtc/ffmpeg argv through `ps` when Stream Encryption is off; **rev 2: the derived go2rtc passwords may also appear in the argv of relays and ffmpeg children** | PARITY M-009 | Experiment in PLAN U-14 (all descendants, all three secrets); fail-closed default is STOP and escalate (D-13) |
| 7 | `playback.db` is described as a safe-to-delete cache (`auth.py:5-6`, `inventory/backend.md`) but holds bookmarks and `calibration_history` | PARITY B-020 | Treat as user data (D-13); docstring fix is a backend unit (U-84) |
| 8 | Supervisor has no start timeout | SPIKE-4 | Add in implementation (D-07) |
| 9 | Python code hangs when run from a source tree under `~/Documents` (TCC/iCloud) | SPIKE-4 | Run only from the bundle and `~/Library` (D-04) |
| 10 | Other data-dir files (`playback.db`, `exports/`, `thumbnails/`, `enhance/`) rely on the 0700 directory, not their own mode | PARITY M-009 | Acceptance test in spec (D-13) |
| 11 | Seed channels `c1`..`c8` cause ghost cameras after onboarding | PARITY B-014 | Mac onboarding replaces placeholders (F-068, Q-17) |
| 12 | **New (rev 2).** SPIKE-3 launched `python3.14 -I -B -m uvicorn --app-dir`; under `-I` the script directory is not on `sys.path`, so `auth.py` (`from settings import DATA`, line 15) and any other flat-import script fail. The relay is started by go2rtc without flags and works only through the script-directory path | `app/auth.py:15`, `app/hikrelay.py:18-20`, `app/go2rtc.py` `source_for` | One canonical bootstrap `launch.py` (SPEC 1.1, PLAN U-19, AC-128) |
| 13 | **New.** Port squatting in a backend restart gap: a process that binds the server port receives the app secret and cookie and can spoof the no-accounts admin answer | `app/auth_api.py:58-71` | Mutual-authentication handshake on every connection (D-18, AC-020/AC-021); random loopback port while LAN is off (RT5) |
| 14 | **New.** Hosted-runner label and toolchain are unverified; hosted macOS runners are VMs | PLAN U-01 | Verify in U-01; LOCAL-ONLY tag for hardware-dependent checks (D-16) |
| 15 | **New (red-team report, not observed here).** `~/Desktop` is iCloud-synced on this Mac (Finder `FXICloudDriveDesktop=1`), so the earlier plan to keep a signing-credentials record there is withdrawn | D-09 | Pending user: credentials location |

## Pending user decisions

| Item | Question | Recommendation |
|---|---|---|
| D-05 | PyAV GPL libraries | (a) build PyAV from source against our LGPL ffmpeg |
| D-10 | Updates | (a) no updater; "Check for updates" opens the GitHub releases page |
| D-11 | AI enhancer on Mac | (a) our CI builds the wheels, app downloads on demand with pinned SHA-256 (with the RT13 hardening in D-11) |
| NA list | Approve NA-001..NA-015, including NA-012 (no TV or shared-screen mode) and NA-015 (Reset sign-in action) | see PARITY Q-9 |
| PARITY open questions | Q-5 (recorder password into Keychain), Q-6 (Events clip download signed or plain), Q-7 (same as D-11), Q-8 (HTTPS on LAN), Q-9, Q-10 (Cmd-key equivalents; viewer layout), Q-11 (import existing `./data`), Q-12 (last window closed), Q-13 (42 S rows), Q-14 (backups, Time Machine, erase data), Q-15 (manifest app version), Q-16 (`/docs`), Q-17 (onboarding rule) | Q-7 and Q-16 are also covered by D-11 and D-12. Recommended answers: SPEC section 10 |

Q-1 to Q-4 are decided (D-01, D-12, D-14).

## Checkpoint questions for the user

Each has our recommendation. Nothing below is done until you answer; the Mac units never block on the optional ones.

| # | Question | Our recommendation |
|---|---|---|
| 1 | **D-05**: PyAV ships GPL libx264/libx265. Build PyAV against our LGPL ffmpeg (a), replace PyAV in `export.py` (b, touches export, ask-first), or ship GPL (c)? | (a). Blocks the public release only |
| 2 | **D-10**: Updates. No updater and a menu item that opens the releases page (a), or Sparkle (b)? | (a). The app then makes no off-LAN call |
| 3 | **D-11**: AI enhancer. On-demand download of CI-built wheels with embedded pinned manifest (a), unavailable in v1 (b), or user installs Command Line Tools (c)? | (a), with the wheel-manifest hardening (RT13). It widens the off-LAN exception in AGENTS.md, so it needs your approval and an AGENTS.md/SECURITY.md edit |
| 4 | **N/A list**: approve NA-001..NA-015 and groups N-01..N-05 (SPEC 7.1), including NA-012 (no TV mode) and NA-015 (guarded Reset sign-in)? | Approve all; NA-015 only as the guarded action (macOS user authentication, password on stdin) |
| 5 | **PARITY open questions** Q-5..Q-17 | Accept SPEC section 10 "Recommended answers" (RA-05..RA-20) as a table; say which you want changed |
| 6 | **Optional everyone-fixes** (they change `run.sh` and Docker behaviour; the Mac app does not need them): (i) web `wcplayer.js` stall fix U-80; (ii) close `/docs` for everyone U-88; (iii) quote exec paths for everyone U-87; (iv) `0600` creation for everyone U-89; (v) signing-key atomic create U-90 (export-signing change, M100, no format change); (vi) B-row web fixes U-81..U-84; (vii) chained `_main_h264` for everyone U-85; (viii) always-on go2rtc credentials U-86 | Approve (i)-(vii) as separate small units, each test-first; defer (viii) until the Mac app has shipped. All stay off the Mac critical path |
| 7 | **Credentials record location** for the signing identity's password and `.p12`. `~/Desktop` is iCloud-synced on this Mac (reported by the red-team review) | `~/SentinelEye-release-credentials.md`, mode 0600, outside any iCloud-synced folder, or a password manager / Keychain item instead of a file |
| 8 | **Protected GitHub Environment** (e.g. `release`, required reviewer = you) so signing secrets reach only the tag-triggered job. Creating it is a repository-settings change only you can do | Yes, create it before U-73 leaves dry-run mode |
| 9 | **Release go-ahead** (Phase 5): create the self-signed identity, add repository secrets, tag and publish | Not yet. Tell us when; until then U-72/U-73 are dry runs |
| 10 | **Clean-Mac test environment** for the install smoke test (AC-906): a fresh local macOS user account on this Mac (no new tool; Keychain, Local Network and login items are per user), or a `tart` VM (a new dev tool, ask-first; a VM cannot give real VideoToolbox or a faithful Local Network prompt) | Fresh local user account. Add a VM only if you want a second, fully clean image |
| 11 | **Screen Recording permission** for the terminal, for the parity screenshots (`docs/mac/screens/`, synthetic footage only), or use computer-use screenshots instead | Computer-use screenshots (no change to the terminal's privacy permissions); grant Screen Recording to the terminal only if that proves insufficient |

## Next step

1. Get answers to the checkpoint questions (1-5 and 7-11 are needed before the release phase; 6 is optional).
2. Land units in PLAN order: U-01, U-02, U-03 first (serial), then the backend hook chain (go2rtc chain U-04, U-05, U-08, U-09, U-15,
   U-16, U-17, U-18; auth chain U-11, U-12, U-13, U-91) in parallel with the Swift foundations.
3. Phase 5 only after the explicit go-ahead (question 9), and after the manual checks listed in D-02, D-08 and D-09.
