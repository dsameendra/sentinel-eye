# Sentinel Eye for macOS: status

Where the Mac work stands. Decisions are in [DECISIONS.md](DECISIONS.md), the parity list in [PARITY.md](PARITY.md),
spike evidence in `docs/mac/spikes/`. This file records what is known from those documents and from reports to the
spec-writer; it does not claim any command was re-run in the writing session.

## Phases

| Phase | What | State |
|---|---|---|
| 0 | Parity inventory (`PARITY.md`, backend and frontend inventories) | **Done** |
| 1 | Four feasibility spikes: live (SPIKE-1), playback (SPIKE-2), bundling (SPIKE-3), lifecycle (SPIKE-4), plus decisions and this status | **Done** (this branch) |
| 2 | Specs with testable acceptance criteria per parity ID, then test-first backend hook units, then the app | **Next** |

## Branches

| Branch | Holds |
|---|---|
| `macapp` | Base branch for the Mac work. Contains the backend and frontend inventories (commit `fcfb86b`) and the subagent roles (`83c81ac`) |
| `mac/parity` | `docs/mac/PARITY.md` (parity inventory, open questions Q-1..Q-17) |
| `mac/phase1` | This branch: spike write-ups under `docs/mac/spikes/`, `DECISIONS.md`, `STATUS.md` |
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
| 1 | `/docs`, `/redoc`, `/openapi.json` reachable by viewers (rig: 58-path OpenAPI incl. admin routes) | PARITY B-016, `server.py:92` | Backend unit, needs approval (Q-16, D-12) |
| 2 | `go2rtc.source_for` does not quote exec paths; `Application Support` has a space, so encrypted streams would break | SPIKE-3 | Backend unit, applies to everyone (D-12) |
| 3 | PyAV wheel bundles GPL libx264/libx265 (used only by `app/export.py`) | SPIKE-3 | **Pending user: D-05** |
| 4 | Web stall: `web/js/wcplayer.js` passes total encoded bytes to `feedPlan`, so a high-bitrate pane can hold its own feed and stall the clock (1.22x effective at 4x) | SPIKE-2 finding 1 | Separate web unit; native port avoids it (D-03) |
| 5 | Known web bugs B-001..B-020 (20 rows) with the intended Mac behaviour for each | PARITY section B | Mac implements the "Mac approach" column; web unchanged |
| 6 | Recorder password visible in go2rtc/ffmpeg argv through `ps` when Stream Encryption is off | PARITY M-009 | Verify on the rig, evaluate in the spec (D-13) |
| 7 | `playback.db` is described as a safe-to-delete cache (`auth.py:5-6`, `inventory/backend.md`) but holds bookmarks and `calibration_history` | PARITY B-020 | Treat as user data (D-13); docstring fix is a backend unit |
| 8 | Supervisor has no start timeout | SPIKE-4 | Add in implementation (D-07) |
| 9 | Python code hangs when run from a source tree under `~/Documents` (TCC/iCloud) | SPIKE-4 | Run only from the bundle and `~/Library` (D-04) |
| 10 | Other data-dir files (`playback.db`, `exports/`, `thumbnails/`, `enhance/`) rely on the 0700 directory, not their own mode | PARITY M-009 | Acceptance test in spec (D-13) |
| 11 | Seed channels `c1`..`c8` cause ghost cameras after onboarding | PARITY B-014 | Mac onboarding replaces placeholders (F-068, Q-17) |

## Pending user decisions

| Item | Question | Recommendation |
|---|---|---|
| D-05 | PyAV GPL libraries | (a) build PyAV from source against our LGPL ffmpeg |
| D-10 | Updates | (a) no updater; "Check for updates" opens the GitHub releases page |
| D-11 | AI enhancer on Mac | (a) our CI builds the wheels, app downloads on demand with pinned SHA-256 |
| NA list | Approve NA-001..NA-015, including NA-012 (no TV or shared-screen mode) and NA-015 (Reset sign-in action) | see PARITY Q-9 |
| PARITY open questions | Q-5 (recorder password into Keychain), Q-6 (Events clip download signed or plain), Q-7 (same as D-11), Q-8 (HTTPS on LAN), Q-9, Q-10 (Cmd-key equivalents; viewer layout), Q-11 (import existing `./data`), Q-12 (last window closed), Q-13 (42 S rows), Q-14 (backups, Time Machine, erase data), Q-15 (manifest app version), Q-16 (`/docs`), Q-17 (onboarding rule) | Q-7 and Q-16 are also covered by D-11 and D-12 |

Q-1 to Q-4 are decided (D-01, D-12, D-14).

## Next step

1. Get answers on D-05, D-10, D-11 and the NA list; the specs for the affected rows wait on them.
2. Write per-parity-ID specs with testable acceptance criteria (phase 2), starting with the rows the decided work depends on:
   M-001..M-009 (supervision, data dir, secrets), W-001..W-008 and F-070..F-088 (playback), F-050..F-069 (live).
3. Land the D-12 backend hooks and fixes test-first, one unit each, then follow-ups: the native playback client against the real
   `playback_ws` handler with a faked `RtspClient` (D-03), and the manual checks listed in D-02, D-08 and D-09.
