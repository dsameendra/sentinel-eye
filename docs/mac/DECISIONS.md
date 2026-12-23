# Sentinel Eye for macOS: decision log

ADR-style records. Status is **Decided** or **PENDING USER**. A PENDING entry states a recommendation but changes
nothing until the user answers. **The user answered the Phase 2 checkpoint on 2026-12-17** (quoted in the entries
below as "user decision"); the only remaining PENDING item is the Phase 5 release go-ahead (D-09 item 3). Parity IDs refer to `docs/mac/PARITY.md`; evidence is in `docs/mac/spikes/`.
Where this file and the code disagree, the code wins and this file gets fixed. Evidence figures are copied from the
spike documents (measured on one Apple Silicon Mac against a synthetic rig; never the real recorder).

| ID | Title | Status |
|---|---|---|
| D-01 | Fully native UI | Decided |
| D-02 | Live transport and decode | Decided (real-DVR H.265 check is a manual user step). **Amended 2026-12-18: fMP4/MSE through the backend `/ws` proxy, no RTSP client (SPIKE-5/7/8)** |
| D-03 | Playback client | Decided (two follow-ups) |
| D-04 | Bundling | Decided |
| D-05 | PyAV bundles GPL libx264/libx265 | Decided 2026-12-17: (a) build PyAV from source against our LGPL ffmpeg |
| D-06 | LGPL ffmpeg: no libx264 | Decided |
| D-07 | Process lifecycle | Decided (start timeout to add) |
| D-08 | Local Network permission | Decided (prompt behaviour is a manual check) |
| D-09 | Signing and distribution | Decided 2026-12-17 (credentials record location and protected Environment decided); **only the Phase 5 release go-ahead (identity creation, secrets, tag, publish) is still PENDING USER** |
| D-10 | Updates | Decided 2026-12-17: built-in Sparkle updater (option b), Downer/Earmark pattern |
| D-11 | AI enhancer on Mac | Decided 2026-12-17: (a) on-demand CI-built wheels, embedded pinned manifest, RT13 hardening |
| D-12 | Backend hooks and two backend fixes | Decided (each is its own test-first unit). **Rev 3 (2026-12-18): item 6, go2rtc exposure (unix socket API, random RTSP port, unguessable names, `mse`-only proxy) and the everyone-fix `ice_servers: []`.** **Rev 2:** the Mac-needed fixes are gated on `SENTINEL_APP_SECRET`; the "applies to everyone" versions (U-80..U-90) were **approved 2026-12-17** as core units, still off the Mac critical path |
| D-13 | Data and credentials | Decided (rev 2: app secret is memory-only; argv exposure is an experiment with a fail-closed default) |
| D-14 | LAN access | Decided |
| D-15 | Target platform and toolchain | Decided |
| D-16 | Testing strategy | Decided (rev 2: LOCAL-ONLY tag for hardware-dependent checks) |
| D-17 | New developer, CI and app dependencies: pins and licences | Decided 2026-12-17: **pre-approved** by the user's brief (pinned, justified, licence-checked); the register below is filled in by the unit that adds each tool |
| D-18 | App-to-backend mutual authentication (port squatting) | Decided (rev 2, red-team RT1/RT2); **D-18 rev 2 (2026-12-18, red-team U-91): channel binding, same-connection credentials, no wildcard bind, listener ownership** |
| D-19 | AirPlay / cast to a TV (replaces a Mac TV mode) | Decided 2026-12-17 as a requirement; mechanism is a spike (PLAN U-94) with a fail-closed fallback |
| D-20 | Unit decisions recorded in Phase 3 (U-11 secret handling; CI toolchain fact) | Decided |

---

## D-01 Fully native SwiftUI/AppKit UI

- **Status:** Decided (PARITY Q-1).
- **Context:** The web UI could be wrapped in a `WKWebView`. The product goal is a real Mac app (menu bar, full
  screen, notifications, VoiceOver, Liquid Glass).
- **Decision:** Every app screen is native SwiftUI/AppKit. No `WKWebView` for any app UI. The existing `web/` UI is
  unchanged and is served by the bundled backend only to LAN phones, TVs and other browsers, and only when LAN
  access is on (D-14).
- **Evidence:** Spike 1 (native live grid) and Spike 2 (native 4-camera playback) both worked with no web view; see
  D-02 and D-03.
- **Consequences:** Every F-row needs a native implementation and test. Web-only items are N/A (NA list,
  approved 2026-12-17). The Mac app is a **standalone** app with no missing functionality (SPEC section 0.4). W-006 needs a native live player (D-02). `web/` is not modified by the Mac work.
- **Parity IDs:** all F-*; NA-001..NA-015; W-006; X-008, X-009; M-010.

## D-02 Live transport: fMP4/MSE through the backend, VideoToolbox, one display layer per tile

### D-02 amendment (2026-12-18, orchestrator): the RTSP client is retired

- **Status:** Decided. Supersedes the original decision below (kept as history). Evidence:
  [SPIKE-5](spikes/SPIKE-5-go2rtc-auth.md) (go2rtc 1.9.14 cannot enforce RTSP credentials for loopback clients and offers Basic only, so "app reads RTSP from go2rtc" cannot be authenticated), [SPIKE-7](spikes/SPIKE-7-live-proxy.md) (fMP4/MSE through the backend `/ws` meets the SPIKE-1 bar), [SPIKE-8](spikes/SPIKE-8-go2rtc-exposure.md) (go2rtc exposure).
- **Decision:** the app opens `ws://127.0.0.1:<serverPort>/ws?src=<channel>_sub|_main` on the backend (Option A), over a D-18-verified connection (`LoopbackWebSocket`, hello before the upgrade), speaks go2rtc's MSE protocol, demuxes the fMP4 itself (`ftyp+moov`, then `moof+mdat` per frame) into `CMSampleBuffer`s and decodes with `VTDecompressionSession` into one `AVSampleBufferDisplayLayer` per tile, exactly as before. **The app never connects to go2rtc.** H.264: hardware decode; H.265: **software decode by default** (VideoToolbox hardware H.265 stalls on this DVR, AGENTS.md); the stall watchdog and the per-recorder toggle are unchanged. Retired: the Swift RTSP client, the RTP depacketizers, `RtspPortIdentity`, AC-022 (Digest-only) and RT4's RTSP-listener identity check. U-31 is rewritten as the fMP4/MSE client.
- **Why A:** auth, role checks (`_ws_admit(ws, "viewer")`), the `src` allow-list and the Origin check are already done by the backend; nothing new is exposed; encrypted-recorder `exec:` sources stay invisible. Measured (SPIKE-7, one Apple Silicon Mac, synthetic rig): 25.0 fps on every tile, 0 dropped, 0 decode errors, 0 reconnects for 16 H.264 sub streams (uvicorn 5-7 % of a core), 16 H.265 main streams (uvicorn ~38 % of a core) and one tile; proxy adds p50 0.3 ms (H.264 sub) and 1.0 ms (H.265 main) when idle; app CPU for 16 H.264 tiles ~29 % against 10 % for RTSP (the `Data`/`CMBlockBuffer` copies in the unoptimised demuxer, not the proxy).
- **Costs and risks:** one frame interval more latency (go2rtc looks one frame ahead, inferred, not measured); a 16 x main-H.265 wall wants B; glass-to-glass not measured; the real DVR's H.265 behaviour and keyframes 14-50 s apart are the same manual checks as before; sleep/wake and go2rtc-kill reconnect were not exercised on this transport (AC-304 re-measures).
- **Fallback B (recorded, not built):** go2rtc's `/api/ws` over its unix socket dialled by the app (own WebSocket framing over `NWConnection`). Swaps only the transport; needs `Go2rtcCredentials` (Swift) and the API credential, so the AC-012 Swift half is deferred until it is built. Triggered if the backend proxy cost proves too high.
- **Consequence for go2rtc (SEC-b rev 2, SPEC section 3, D-12 item 6):** with the app never talking to go2rtc its API moves to a private unix socket with `local_auth` and an exact `allow_paths`, the loopback RTSP listener stays only for go2rtc's internal `{output}` and `ffmpeg:` needs (random port, unguessable names), and the proxy forwards only `mse`.
- **Parity IDs:** F-050..F-056, F-164..F-166, W-005, W-006, M-020, M-024.

### D-02 original decision (rev 1, superseded)

- **Status:** Superseded above. The H.265 behaviour on the real DVR is unverified here and is a manual user check.
- **Context:** Live view needs 1 to 16 tiles at low latency without WebRTC/MSE or a browser.
- **Decision:** go2rtc RTSP re-stream over TCP on loopback (`rtsp://127.0.0.1:<rtsp>/<channel>_sub` and `_main`) ->
  own RTSP client and RTP depacketizer in Swift (Network.framework) -> access units -> `VTDecompressionSession` ->
  `AVSampleBufferDisplayLayer` (one per tile, via the renderer API, samples marked `DisplayImmediately`). No third-party
  dependency. About 600 lines in the spike (RTSP 190, depacketizers 70, tile pipeline 230).
  - **H.264:** hardware decode.
  - **H.265:** software decode by default, because AGENTS.md records that VideoToolbox hardware H.265 decode stalls on
    this DVR. A per-recorder "hardware decode" toggle (default off) allows trying hardware. A stall watchdog (decode
    errors above a threshold, or no output frame for 2 s while input flows) recreates the session in software. Mode is a
    per-tile parameter.
  - Rejected: fMP4/MSE over `/api/ws` (needs an fMP4 parser plus go2rtc buffering, gains nothing), HLS/AVPlayer
    (seconds of latency, heavy), native WebRTC library (large dependency, no LAN benefit). **fMP4 is kept as a fallback
    option** if RTSP proves awkward, for example behind a future authenticated proxy.
- **Evidence:** [SPIKE-1-live.md](spikes/SPIKE-1-live.md), 60 s window after 5 s warm-up. All runs: every tile delivered
  every frame, 0 dropped, 0 decode errors, 0 lost RTP packets.

  | Run | Decoder | Source fps | Pipeline p50/p95/max ms | App CPU % | VT XPC CPU % |
  |---|---|---|---|---|---|
  | 16 x H.264 (960x480) | hardware | 25 | 1.44 / 1.85 / 3.4 | 10.4 | 5.1 |
  | 16 x H.264 | software | 25 | 1.14 / 3.87 / 8.2 | 16.5 | 45.2 |
  | 16 x H.265 (1080p) | hardware | 25 | 3.16 / 5.34 / 7.1 | 10.7 | 7.7 |
  | 16 x H.265 | software | 25 | 7.37 / 15.22 / 43.0 | 12.8 | **166.9** |
  | 1 x H.265 | hardware / software | 25 | 1.09 / 1.29 / 4.7 and 1.64 / 2.21 / 4.6 | 1.0 / 1.1 | 3.5 / 10.4 |

  Software decode runs in `VTDecoderXPCService`, so read the XPC column with the app column. Software H.265 at 16 x
  1080p costs about 1.7 cores, so the grid should not default to it for many large tiles (use the H.264 sub streams for
  the grid, software H.265 only for the few large tiles). **Reconnect:** `kill -9` of go2rtc with 16 tiles playing: first
  tile back 1.9 s after the kill, all 16 by 3.9 s (about 4 s), backoff 0.25/0.5/1 s, plus a 2 s no-data watchdog. Glass-to-glass
  latency was not measured; network + depacketize + decode + enqueue is 1 to 7 ms median, 15 ms p95 worst case.
- **Consequences:** Needs validation by the user on the real DVR (H.265 stall, keyframes 14 to 50 s apart so show the sub
  stream first). B-frames, H.265 DONL streams and RTSP auth (if the bundled go2rtc ever gets credentials) are
  unvalidated. Sleep/wake and network change untested. On-screen presentation was not visually verified. F-053
  (default to server-converted H.264 `display.main_codec = h264`) stays the default.
- **Parity IDs:** F-050..F-056, F-164..F-166, W-005, W-006, M-020, M-024.

## D-03 Playback: existing WebSocket unchanged, Swift port of the master clock

- **Status:** Decided. Two follow-ups required (below).
- **Context:** Frame-locked 4-camera playback must match the web semantics exactly.
- **Decision:** Keep `/api/playback/ws` unchanged (no backend change). Swift port of `masterclock.js` and the
  store/pump of `wcplayer.js`: one `VTDecompressionSession` per channel, one `URLSessionWebSocketTask` per pane, one
  display layer per pane. The port makes the **identical frame choice** as the web (56/56 cases of
  `tools/test_masterclock.mjs`, same names and order, diffed against the Node output).
  - **Deliberate deviation:** the feed hold/resume decision counts only the encoded bytes **ahead of T**, not the pane's
    total.
  - **Web bug found (separate line, separate unit):** `web/js/wcplayer.js` passes the pane's *total* encoded bytes
    (ahead and behind T) to `feedPlan`, which holds the feed above `FEED.maxBytes` (48 MB). At 4 Mbit/s, 96 s of a
    channel is 48 MB, so the buffer behind T alone trips it while the pane is starved for T; the feed is held, T cannot
    advance and eviction frees nothing. Reproduced with the web rule: effective speed 1.22x with the clock waiting on 2490
    of 3587 ticks, against 4.00x and 0 waiting without it. With the recorder's real small frames it is minutes of
    footage, so it is latent. **Fixing `web/js/wcplayer.js` `feedPlan` input is a separate unit** (web is out of scope for
    the Mac work).
- **Evidence:** [SPIKE-2-playback.md](spikes/SPIKE-2-playback.md), [PLAYBACK-WS-PROTOCOL.md](spikes/PLAYBACK-WS-PROTOCOL.md).
  0 oracle mismatches in about 66 000 pane-ticks over five runs (also checked against a barcode burnt into the decoded
  pixels); 10/10 paused-seek landings on the exact frame; effective speed 1.00x at 1x and 4.00x at 4x (jitter +-10 ms and
  jitter-free). Skew within one frame interval holds nominally only on jitter-free footage (worst lag 0.976 of 1/fps);
  with +-10 ms label jitter it holds against each frame's actual successor spacing (0.98) while the nominal ratio is
  1.10 to 1.24. HW decode 4 x H.265 1080p at 4x: 71% of one core; software: 169% (still 4.00x).
- **Consequences:** Seeks cost up to 50 s of keyframe pre-roll (5 to 12 s on the fake, longer on the real DVR): UI needs a
  progress state. A seek storm will hit the recorder's session pool (server waits up to 25 s and sends `queued`).
  Product build must move store/decode off the main queue and drive presentation from a display link (spike used a main
  queue timer). Decoded-frame memory peaked at 422 MB RSS at 4x: keep the web's caps (48 decoded frames per pane, 8-frame
  step-back window).
- **Follow-up required (1):** run the native client against the **real `playback_ws` handler** with a faked `RtspClient`,
  the way `tools/test_playback_feed.py` does. The spike's fake server is the spike author's reading of the protocol.
- **Follow-up required (2):** the real-recorder behaviours not exercised (453 mid-session, the 400 "too close to now"
  back-off, in-session `seek`, 4401/4403 handling, `wss` with cookie) are manual checks in `MANUAL_TEST.md`.
- **Parity IDs:** F-071..F-075, F-083, F-084, F-088, F-170, W-001..W-004, W-007, W-008, B (web stall is new; see STATUS).

## D-04 Bundling: relocatable .app with pinned inputs

- **Status:** Decided.
- **Context:** The app must run without Homebrew, system Python, system ffmpeg or Docker.
- **Decision:** One `.app` containing:
  - CPython **3.14.11** from python-build-standalone (tag 20261215, `install_only_stripped`, SHA-256 pinned);
  - the pinned `requirements.txt` installed with `pip --only-binary=:all:` (every package has a cp314 arm64 wheel);
  - **LGPL-only ffmpeg 9.0.3** and ffprobe built from the pinned source tarball by `build-ffmpeg.sh` with
    `--disable-gpl --disable-nonfree --disable-version3 --disable-autodetect --enable-videotoolbox --enable-zlib`, static;
  - **go2rtc v1.9.14** (SHA-256 pinned, same pin as `run.sh`);
  - the backend copied from `git ls-files app web` only, so `data/`, `.env` and `.git` cannot leak.
  - **Hash-based (`unchecked-hash`) `.pyc`** so copies and DMG mounts do not rewrite pycs into the signed bundle.
  - **One canonical launch form (rev 2)** for everything the app or the guardian starts (uvicorn, the `auth.py` recovery CLI):
    `python3.14 -I -B Resources/launch.py module uvicorn --app-dir Resources/app server:app ...` and
    `python3.14 -I -B Resources/launch.py script app/auth.py <args>` (a `script` target is a path **relative to `Resources/`**,
    for example `app/auth.py` or `guardian.py`; anything that resolves outside `Resources/` is refused; the directory
    `Resources/app` is what is put on `sys.path`). `-I` ignores `PYTHON*` and drops the script directory from
    `sys.path`, so the app's flat imports (`from settings import DATA`, `import hwaccel`) fail unless a tiny bootstrap,
    `launch.py`, first inserts `Resources/app` into `sys.path` and then runs the target with `runpy`. `-B` stops bytecode
    writes. (SPIKE-3 ran `-m uvicorn --app-dir`, which inserts the directory itself; scripts were not exercised under `-I`.)
    The relay `hikrelay.py` is **not** started by us: go2rtc runs it from `go2rtc.source_for` as `exec:<sys.executable>
    <RELAY> ...` with no flags, and its flat imports work only because the script directory is on `sys.path`; it relies on
    the clean environment the guardian builds (SPEC section 1.1). Signing is inside-out. The only entitlement is `com.apple.security.cs.disable-library-validation`
    (narrow it to `python3.14` in the real build and re-test).
  - Build outside iCloud-synced folders (`BUILD_DIR`): iCloud puts `com.apple.FinderInfo` on the bundle root and codesign
    rejects it.
  - **Python, go2rtc and ffmpeg always run from inside the `.app`, never from `~/Documents`** (SPIKE-4: a backend started
    from a source tree under `~/Documents` hung in `fopen`).
- **Evidence:** [SPIKE-3-bundling.md](spikes/SPIKE-3-bundling.md). Ran from a path with spaces under `env -i`: `/api/status`
  200, `/` 200, `codesign --verify --deep --strict` valid after launch, 201 Mach-O scanned, 790 dependency edges, 0
  forbidden references, 0 files written into the bundle. `tools/test_export.py` 12/12 under the bundled Python and
  ffmpeg. **Size: 252 MB app; DMG 139.8 MB (UDZO) or 120.7 MB (ULMO).** First launch of a fresh copy took 3 to 8 s.
- **Consequences:** Needs licence texts (PBS, FFmpeg LGPL, go2rtc and Go dependency notices) and the LGPL source offer
  (pinned tarball plus `build-ffmpeg.sh`, no patches). The pinned tarball's SHA-256 is checked **and the upstream GPG
  signature of the tarball is verified on every build** (red-team RT12), with the signing key's fingerprint pinned in
  `pins.env`. Health-check timeout must be generous. Not tested: macOS below 26, x86_64, the `rtsp` push into
  go2rtc, go2rtc's `ffmpeg:` transcode source.
- **Parity IDs:** M-001..M-005, M-021, E-001, E-011, E-018.

## D-05 PyAV bundles GPL libx264 and libx265

- **Status:** **Decided 2026-12-17.** User decision: "(a) build PyAV from source against our LGPL ffmpeg." Options (b) and (c)
  are rejected. PLAN U-71 is no longer "pending" and gates U-73 as a normal dependency. The build tools (pkg-config, Cython)
  are pre-approved dependencies recorded in D-17 by U-71.
- **Context:** The pinned `av==18.1.0` wheel is the only GPL component in the bundle: `av/.dylibs` (36 MB) carries
  libx264 (GPL-2+) and libx265 (GPL-2), configured with `--enable-version3 --enable-libx264 --enable-libx265`;
  `av.codec.Codec("libx264","w")` succeeds, so a GPL encoder is live. PyAV is used in **one** place:
  `app/export.py` line 50 (`import av`), the MP4 mux of copied packets (no encoder). A grep of `app/` for `import av`
  and `av.` finds no other module.
- **Options:**
  - **(a) RECOMMENDED:** build PyAV from its sdist against our own LGPL ffmpeg (shared libraries) in the build script.
    No backend change, one ffmpeg build to audit. Needs pkg-config, Cython and an `--enable-shared` ffmpeg build (not
    attempted in the spike, so it needs its own spike-sized unit).
  - (b) Replace PyAV's use in `export.py` with an `ffmpeg -c copy` subprocess. Touches the export path (AGENTS.md: ask
    first for export changes; the manifest format must not change). Saves about 43 MB uncompressed.
  - (c) Ship GPL and comply (source offer for the whole combination). Not recommended.
- **Evidence:** SPIKE-3, "The PyAV problem" and "Sizes".
- **Consequences:** No public release can be cut before U-71 lands. Whichever option is chosen, `tools/test_export.py` must
  keep passing and signed export manifests must still verify.
- **Parity IDs:** F-080, F-081, F-104, R-021..R-026.

## D-06 LGPL ffmpeg has no libx264; the `cpu` engine is unavailable

- **Status:** Decided.
- **Context:** `hwaccel.py` can choose a `cpu` engine that uses libx264. The LGPL build (D-04) does not contain it
  (`Unknown encoder 'libx264'`). Decoding stays software as AGENTS.md requires; only encoding is hardware.
- **Decision:** On every Apple Silicon Mac the encoder is VideoToolbox (`h264_videotoolbox`; `/api/status` reported
  `"hwaccel":"videotoolbox"`). The `cpu` engine is unavailable in the Mac app. If a VideoToolbox test encode fails
  (some VMs), the app shows a **clear error** and **does not fall back to a transcode**. Exports are stream copy and do
  not depend on an encoder.
- **Evidence:** SPIKE-3 (h264_videotoolbox test encode exactly as `hwaccel.py` runs it: OK; hikrelay chain with
  `-c:v h264_videotoolbox -realtime 1` ran clean).
- **Consequences:** `SENTINEL_HWACCEL=cpu` must never be set (E-007). The error text must be specified and tested. libopenh264
  (BSD, Cisco binary) is a possible later option, not planned.
- **Parity IDs:** E-007, E-008, F-053, M-020.

## D-07 Process lifecycle: guardian process group, supervisor, sleep/wake

- **Status:** Decided. A start timeout must still be added.
- **Context:** The backend tree is uvicorn, go2rtc, hikrelay relays and ffmpeg. If uvicorn is SIGKILLed nothing kills
  go2rtc, which keeps ports 1984/8554/8555 and blocks the next start.
- **Decision:** The app supervises one process, a small **guardian** (`guardian.py`), spawned with `posix_spawn` as the
  leader of a new process group, with stdin the read end of a pipe whose only write end the app holds. The guardian
  runs uvicorn in the same group and waits on one kqueue for: pipe EOF, `NOTE_EXIT` of the app pid, SIGTERM/INT/HUP,
  `NOTE_EXIT` of uvicorn. Any of them means `killpg(TERM)`, an 8 s grace, then `killpg(KILL)`. The app's supervisor
  health-checks `GET /api/status` every second, kills the old group before respawning, and restarts with backoff
  1, 2, 4 .. 30 s (reset after 30 s healthy). Cmd-Q uses `applicationShouldTerminate` -> `.terminateLater`. No change to
  `app/`.
  - **Sleep/wake:** `willSleep` pauses supervision (children are suspended with the machine); `didWake` triggers an
    immediate health re-check, which runs the normal restart path if the backend died, and the UI reconnects its sockets.
  - **To add:** a start timeout ("spawned but never healthy within N s": kill the group, show an error).
- **Evidence:** [SPIKE-4-lifecycle.md](spikes/SPIKE-4-lifecycle.md). `test_lifecycle.sh`: **4/4 scenarios passed, run twice**
  (Cmd-Q, SIGTERM to the app, SIGKILL of the app, SIGKILL of uvicorn with a fresh restart), each asserting all
  descendants dead, ports free and the intended mechanism in `supervisor.log`. Two bugs found and fixed while building it
  (supervisor reachable only through `.onAppear`; `NSApp.terminate` deadlock inside a signal source).
- **Consequences:** The guardian is not protected if it is itself SIGKILLed (the app kills the group when it sees the guardian
  exit; an optional Python stdin-EOF watcher stays a possible defence in depth). Any new child type that calls
  `setsid`/`setpgid` escapes the group and needs a test. Real sleep/wake is a manual test (not performed).
- **Parity IDs:** M-001, M-003, M-004, M-024, F-008, X-010.

## D-08 Local Network permission

- **Status:** Decided; the prompt and denied-state behaviour are **manual checks for the user**.
- **Context:** The app and its children contact the DVR on the LAN. macOS gates that with the Local Network permission.
- **Decision:** `NSLocalNetworkUsageDescription` is in the app's Info.plist. If access is denied, the app surfaces an
  **actionable error** (what happened and "System Settings > Privacy & Security > Local Network") rather than a generic
  "can't reach the recorder".
- **Evidence:** SPIKE-4: the unified log showed `UserEventAgent: LocalNetwork: found bundle id
  com.sentineleye.spike.lifecycle by PID`, so macOS **attributes child traffic to the app bundle** (the app is the
  responsible process for children spawned with `posix_spawn`/`Process`), not to Python. The probe's `sendto` succeeded and
  replies arrived in every run. No prompt was visible headless and no denial could be produced, so the denied-state errno
  (`EHOSTUNREACH` or a silent multicast blackhole) is unverified.
- **Consequences:** User must check manually: (1) prompt text on first launch; (2) exact errno after "Don't Allow" and that the
  app detects it; (3) whether a later toggle works without relaunching; (4) that a plain TCP connect from the child triggers
  the prompt; (5) whether the grant survives rebuilds (see D-09).
- **Parity IDs:** M-007, F-063, F-165.

## D-09 Signing and distribution

- **Status:** Decided (rev 3, 2026-12-17). Of the four former sub-items, three are decided: (1) credentials record location,
  (2) the protected GitHub Environment, (4) the clean-Mac test environment. **Only (3) stays PENDING USER**: the explicit
  go-ahead to create the identity, add repository secrets, tag and publish (Phase 5 "approved", unchanged).
- **Context:** Ad-hoc signing changes the designated requirement on every build. That breaks Keychain item access and
  TCC/Local Network grants across updates. Ad-hoc also has no Team ID, which is why library validation must be disabled
  (D-04). No Apple Developer ID is assumed.
- **Decision:**
  - Sign every release with a **stable self-signed code-signing identity, "Sentinel Eye Code Signing"** (same pattern as
    the Earmark/Downer apps), not per-build ad-hoc.
  - **Not notarized.** The README and the DMG background describe the macOS 26 first-open path: open the app once, then
    **System Settings > Privacy & Security > Open Anyway**. **No `xattr` instruction appears anywhere** (red-team RT12;
    AC-905 greps for it). The certificate's **leaf SHA-256 and SHA-1 fingerprints** are published in the README and in
    every release's notes, with a `codesign -dvv` / `codesign -d -r-` check the user can run.
  - **arm64 only; `LSMinimumSystemVersion` 26.0.**
  - DMG built with a **pinned `dmgbuild`**; the SHA-256 is published on the release page **and** in the repository (a
    signed tag or signed commit), so a tampered release page alone cannot change the expected value.
  - **GitHub Actions builds the release**, but **signing happens only in a tag-triggered job bound to a protected GitHub
    Environment with a required reviewer**; pull-request jobs never see signing secrets, and a workflow lint test fails if
    any job that references the `.p12` secret has a `pull_request` trigger (AC-912). The `.p12` and its password are
    Environment secrets. Neither is ever committed or printed.
  - **Credentials record: decided 2026-12-17.** User decision: the record lives at
    **`~/Desktop/SentinelEye-release-credentials.md`**, mode 0600, and **the user accepts iCloud sync of it** (the red-team
    review reported that `~/Desktop` is iCloud-synced on this Mac; not observed by the spec-writer). It contains: the
    identity name, the certificate leaf SHA-256 and SHA-1 fingerprints, the `.p12` password, the Sparkle key account name
    (`sentineleye`), the GitHub secret and Environment names, and recovery steps. **The `.p12` file itself is NOT stored on the
    Desktop**: it lives only in the login Keychain and in the GitHub Environment secret. This supersedes the earlier
    withdrawal of the Desktop plan; `sign.sh` therefore refuses to write **key material** (`.p12`, `.pem`, private keys,
    the Sparkle private key) under `~/Desktop`, `~/Documents`, `~/Library/Mobile Documents` or any iCloud path, and writes the
    credentials record only to exactly that one path (SPEC AC-905). The record is never committed, never printed and never
    quoted in a report.
  - **Protected Environment: decided 2026-12-17.** User decision: create the GitHub Environment **`release`** with required
    reviewer `dsameendra` ("do what's needed"). PLAN U-73 creates it with `gh api` **when the release is approved** (Phase 5),
    and the signing secrets (`.p12`, its password, the Sparkle EdDSA private key) are scoped to that Environment only, never
    repository-level.
  - **Clean-Mac smoke test: decided.** A fresh local macOS user account on this Mac (no VM).
  - **Parity screenshots: decided.** Computer-use screenshots (no Screen Recording grant to the terminal).
  - **Release gate (rev 2, unchanged):** creating the self-signed identity, adding repository secrets or Environments, tagging and
    publishing each need the user's explicit Phase 5 "approved" (the approvals above say *what* to create, not *when*). Until then PLAN U-72 and U-73 are dry runs only (ad-hoc or throw-away
    identity, `workflow_dispatch` on the branch, nothing uploaded to a release).
- **Evidence:** SPIKE-3 (entitlement experiment, ad-hoc `flags=0x10002(adhoc,runtime)`, `TeamIdentifier=not set`, DMG verify
  VALID). Whether a self-signed stable identity keeps the Local Network and Keychain grants across updates is **not yet
  proven** and is a manual check (SPIKE-4 open item 5).
- **Consequences:** The self-signed identity does not remove the Gatekeeper warning. Keychain items use the legacy
  file-based keychain with an ACL bound to the app's designated requirement (D-18 and SPEC AC-234), because the
  data-protection keychain needs an application identifier that a Team-ID-less identity may not provide (to verify, U-27).
  The certificate's expiry and renewal need a calendar note. Rotating the identity resets Keychain and TCC grants for users, so rotate rarely.
- **Parity IDs:** M-008, M-038, M-039 (grants and data survive updates); distribution rows in PARITY section M.

## D-10 Updates

- **Status:** **Decided 2026-12-17: include a built-in updater, Sparkle (option b), Downer/Earmark pattern.** The user
  approved this off-LAN call.
- **Context:** AGENTS.md forbade off-LAN network calls except pinned model downloads. The AGENTS.md and SECURITY.md exception
  text is written (PLAN U-96, done with this change).
- **Decision (user decision, quoted):**
  - Sparkle, **pinned to an exact version** via SPM (Earmark used 2.10.1; **verify the latest stable at implementation time
    in U-93 and pin exactly**, with its licence recorded in D-17).
  - `SUFeedURL` = `https://github.com/dsameendra/sentinel-eye/releases/latest/download/appcast.xml`.
  - `SUPublicEDKey` from a **build variable** (never a literal in the repo); a dedicated EdDSA key in the Keychain under the
    account **`sentineleye`**, separate from the Downer and Earmark keys.
  - The appcast, the DMG and its `.sha256` are assets of the **same GitHub release**.
  - Build-number guard against the **live appcast** (the new `CFBundleVersion` must be strictly greater than the one the live
    appcast advertises) and **placeholder-key refusal** (the build fails if `SUPublicEDKey` is empty or a placeholder), as in
    Downer's `make-dmg.sh`.
  - A **"Check for Updates…"** menu item. Automatic checks use **Sparkle's standard first-run permission prompt** (the user
    chooses); no check happens before the user answers.
  - Sparkle's licence (MIT plus its bundled components) appears in the Licences window.
- **Evidence:** AGENTS.md "Security rules", `SECURITY.md`, the user's answer.
- **Consequences:** The app makes exactly one new kind of off-LAN request (the appcast fetch, and the DMG download if the user
  accepts an update), only to GitHub Releases of this repository. The egress audit (AC-114), the entitlement/signing
  checks (AC-123), the Licences (AC-125) and the release lint (AC-912) change accordingly; see SPEC section 9.2 and AC-920..AC-927.
  The EdDSA private key never leaves the Keychain and the `release` Environment. Updates replace the app; the data dir survives
  (D-13).
- **Parity IDs:** M-* (About, version), F-014 (Help menu).

## D-11 AI enhancer on Mac

- **Status:** **Decided 2026-12-17: (a) on-demand enhancer with CI-built wheels, embedded pinned manifest, RT13 hardening.**
  (PARITY Q-7.) The AGENTS.md and SECURITY.md exception is written (PLAN U-96). Options (b) and (c) are rejected.
- **Context:** The enhancer is native-backend only and is not shipped in the DMG. Measured with the bundled Python: the
  dependency set is about **228 MB to download and about 856 MB installed** (torch alone 524 MB). basicsr, facexlib,
  gfpgan and realesrgan are **source builds** with a local patch (`tools/install_enhance_deps.sh`), and a clean Mac has no
  compiler. The GFPGAN and RestoreFormer weights carry **non-commercial** terms (NVIDIA StyleGAN2, DFDNet CC BY-NC-SA,
  FFHQ): they must **never be mirrored** by us.
- **Options:**
  - **(a) RECOMMENDED:** build the enhancer wheels in our CI and attach them to the GitHub release. The app downloads
    them on demand with a **pinned SHA-256**, which extends the existing "pinned, checksum-verified downloads"
    exception to these wheels. Model weights are downloaded from their **original pinned URLs** exactly as today
    (`app/enhance_models.py`).
  - (b) Enhancer unavailable in Mac app v1 (marked N/A; the Settings card shows "Not installed").
  - (c) Require the user to install the Xcode Command Line Tools so wheels build from source.
- **Evidence:** SPIKE-3, "AI enhancer".
- **Consequences:** All options keep the ENHANCED label and the always-kept original frame (AGENTS.md). Under (a), install with
  `-c requirements.txt` so `--target` does not shadow the pinned numpy, and put the enhancer site dir after the bundle's on
  `sys.path`. Installed wheels are unsigned and load only because of `disable-library-validation` (D-04); numba would also
  need `com.apple.security.cs.allow-jit`. Option (a) widens the off-LAN exception (approved; AGENTS.md and SECURITY.md updated).
  **Rev 2 hardening (red-team RT13), required if (a) is chosen:** the wheel manifest (names, URLs, SHA-256) is **embedded in
  the signed app bundle**, not fetched; only wheels named in it install; an allow-list of top-level module names is
  enforced; any wheel containing `sitecustomize.py`, `usercustomize.py` or a `.pth` file is rejected (these run at
  interpreter start, so they would give code execution in every later backend start); the hash is verified **on the exact
  file pip installs** (download into a private 0700 directory, hash, then `pip install --no-index --find-links <that dir>
  --require-hashes`; no re-download and no time-of-check/time-of-use gap).
- **Parity IDs:** F-082, F-127, F-150..F-152, F-171, R-027..R-033, E-010, S-029..S-034.

## D-12 Backend hooks and two fixes

- **Status:** Decided as a plan. Each item lands **test-first as its own unit**. **Rev 2 gating rule:** every change that
  only the Mac app needs (exec quoting and launch form, docs closed, `0600` creation) is **gated on `SENTINEL_APP_SECRET`
  being set** (checked through `appsecret.enabled()`), so `run.sh` and Docker are byte-for-byte unchanged and **no approval is
  needed** for the Mac units. The "applies to everyone" version of each is a separate core unit (U-80..U-90), **approved by the user on 2026-12-17**
  (including U-86, always-on go2rtc credentials for `run.sh` and Docker); they stay test-first, off the Mac critical path and serialised per file chain. The mutual-authentication endpoint (D-18) is a seventh hook and exists only when
  the secret is set.
- **Context:** The Mac app needs a few backend seams. All are **opt-in environment variables that are unset under
  `run.sh` and Docker, so behaviour there is unchanged** (acceptance for each: `tools/test_auth_core.py`,
  `test_auth_http.py` and `test_ws_routes.py` pass unchanged, plus a new test for the hook).
- **Decision:**
  1. `SENTINEL_FFMPEG`, `SENTINEL_FFPROBE`: binary paths (small `binpath.py`; default `"ffmpeg"`/`"ffprobe"`), used in
     hwaccel, hikrelay, timebase, thumbnails and export; also feeds go2rtc's `ffmpeg: {bin: ...}`. Works today through
     PATH, so this is hardening.
  2. `SENTINEL_GO2RTC`: `go2rtc.BIN = Path(os.environ.get("SENTINEL_GO2RTC") or ROOT/"bin"/"go2rtc")`.
  3. `SENTINEL_VERSION`: overrides `export.app_version()`; git is **not run** when `ROOT/.git` does not exist (a clean Mac's
     `/usr/bin/git` is a stub that opens the Command Line Tools installer). A prototype of this change exists in the
     SPIKE-3 branch; `tools/test_export.py` 12/12. Changes the *value* of a manifest field, not the format (PARITY Q-15).
  4. **Loopback app secret** (name proposed `SENTINEL_APP_SECRET`; PARITY E-P1, Q-3 decided). A request carrying the
     secret in a header is "the Mac app". **When the secret is set, a request from loopback without it is NOT treated as
     admin-in-no-accounts mode** (so another local process cannot act as admin). The spec must define: header name,
     constant-time comparison, which role the secret grants and how it interacts with accounts and with LAN mode,
     the WebSocket handshake (`_ws_admit`), never logging the value, and that unset means behaviour is byte-for-byte unchanged.
  5. **go2rtc WebRTC bind:** `SENTINEL_WEBRTC_BIND` (or similar; PARITY E-P2, Q-4 decided) makes `webrtc.listen`
     `127.0.0.1:<port>` unless LAN is on. Today `:8555` binds all interfaces. Golden test of `render_config`.
  - **Two fixes** (rev 2: default variant secret-gated; the everyone variant is a core unit, approved 2026-12-17):
    - `go2rtc.source_for` must **quote exec paths that contain spaces** (bug found in SPIKE-3). It builds
      `exec:{sys.executable} {RELAY} ... --settings {SETTINGS_FILE}` unquoted. With the bundled go2rtc, unquoted
      `exec:/.../sp ace/x.sh` fails with `fork/exec /.../sp: no such file or directory`; `exec:"/.../sp ace/x.sh"` runs.
      `~/Library/Application Support/SentinelEye` contains a space, so encrypted streams (the DVR case) would break.
      Identical behaviour for space-free paths.
    - `/docs`, `/redoc` and `/openapi.json` must **not be reachable by non-admins** (PARITY B-016). Rig evidence: a signed-in
      viewer received a 58-path OpenAPI listing including admin routes. **Fix:** disable them
      (`docs_url=None`, `redoc_url=None`, `openapi_url=None` on `FastAPI(...)`, `server.py:92`). Nothing in `web/` calls them.
      The everyone variant (U-88; affects `run.sh` and Docker users) is **approved**; the Mac app uses the secret-gated variant.
  6. **go2rtc exposure (rev 3, 2026-12-18, SPEC SEC-b rev 2; replaces the former "go2rtc credentials" hook H-8).** With the
     secret set: API only on a unix socket (`api.unix_listen`, `api.listen: ""`) in a `0700` per-user `$TMPDIR` directory
     (path at most 103 bytes), `api.local_auth: true` with derived Basic credentials, `api.allow_paths` exactly
     `["/api/streams", "/api/ws"]` (the only go2rtc API paths `app/` calls: `Go2rtc._get` and `server.ws_proxy`);
     backend calls go over the socket; RTSP on loopback only (go2rtc needs it for `exec: ... {output}` and `ffmpeg:`
     sources, SPIKE-8 E1) with a fresh random port per go2rtc start and 128-bit stream names derived from the secret
     (unknown names cannot be created, no enumeration, SPIKE-8 E2); accepted residual: a local process that learns a name can
     publish into it. The `/ws` proxy forwards only `mse` (WebRTC offers inside `/api/ws` bypass `allow_paths`, SPIKE-8 E6a);
     WebRTC candidates are loopback when LAN is off. **For everyone (H-13, U-100): `webrtc.ice_servers: []`**, because go2rtc's
     default contacts STUN servers of Google and Cloudflare on the first offer (SPIKE-8 E6b, measured), against AGENTS.md's
     no-off-LAN rule. RTSP credentials are impossible in go2rtc up to 1.11 (loopback is exempt, SPIKE-5, SPIKE-8 E5), so
     U-86 (everyone) is re-scoped to the API `local_auth` plus `ice_servers`. Removing the RTSP listener (exec pipe mode,
     `-f mpegts -`) is a future unit (U-101) that needs a real-recorder check (`tools/NOTES.md` timing pitfalls); not in v1.
     LAN decision (2026-12-18): with LAN on the proxy also forwards `webrtc/*` from signed-in sessions, go2rtc binds and advertises only the chosen LAN address with no STUN (SPEC SEC-b item 5c, AC-036).
     **Red-team decisions (2026-12-18):** F1 the proxy never forwards raw client text (parse, exact `type`/`value` keys case-insensitively because Go's JSON decoder is case-insensitive, re-serialise, 1008 on violations); F2 offers lose their `a=candidate` lines and only peer-IP or `.local` `typ host` UDP candidates are forwarded (go2rtc would otherwise probe client-named addresses); F3 internal stream names are visible to other local users through `ps` while a stream is active, so RTSP publish-into-name is possible (second producer, legitimate feed still served, takeover unmeasured), and U-101 (RTSP off) is raised to P1, first follow-up after v1; `src` regex plus `desired_streams` is the only barrier against source specs and is never loosened; LAN means an RFC 1918 local-interface address, Tailscale/CGNAT unsupported in v1; U-100 gains a Docker golden/smoke check; U-102 applies the signalling filter to `run.sh`/Docker (peer IP or `.local` in Docker; phone check is manual).
- **Evidence:** SPIKE-3 (hooks, quoting test, git finding); PARITY B-016 and E-section; SPIKE-5, SPIKE-7, SPIKE-8 for item 6.
- **Consequences:** Each unit adds a test; WebSocket routes keep `_ws_admit` and the allowlist in `tools/test_ws_routes.py`.
  New `/api/` routes, if any, need `ROUTE_ROLES` entries. These hooks are the only intended `app/` changes. Docs
  (`README.md`, `docs/SPEC.md`) are updated with each unit.
- **Parity IDs:** E-P1, E-P2, E-P3, E-001..E-004, E-011, B-016, Q-3, Q-4, Q-15, Q-16, M-001, M-005, M-021.

## D-13 Data location and credential storage

- **Status:** Decided. The argv exposure is a known risk to evaluate in the spec.
- **Context:** The bundle is signed and read-only in practice; the backend needs a writable data dir. `run.sh` calls the
  variable `SENTINEL_DATA_DIR` (Docker only) but **the backend reads `SENTINEL_DATA`** (`settings.py:9`,
  `recorder_guard.py:62`; checked in this pass).
- **Decision:**
  - Data dir `~/Library/Application Support/SentinelEye`, mode 0700, set through **`SENTINEL_DATA`**.
  - **Backend-owned secrets** stay in owner-only files (0600) exactly as the backend does today: the DVR password,
    verification code (`settings.json`), the signing key, `go2rtc.yaml`. The app creates the data dir 0700 **before** the server starts (M-009), which closes the
    write-then-chmod window on `go2rtc.yaml` and the signing key (`go2rtc.py:100-101`, `export.py:110-112`).
    **Chmod gaps (PARITY M-009):** `playback.db`, `exports/`, `thumbnails/` and `enhance/` are created with the default
    umask and are protected only by the 0700 directory; the acceptance test proves a second local user cannot read them.
    Whether to also chmod them in the backend is a backend unit to decide in the spec.
  - **Mac-app-owned secrets.** The **session token** goes in the Keychain (legacy file-based keychain, ACL bound to the
    designated requirement; read failure or more than 2 s means signed out, never a hang; D-09, SPEC AC-234). The
    **loopback app secret is not in the Keychain**: it is generated per app launch, held in memory only and passed to the
    guardian by environment (SPEC SEC-a). (An earlier revision of this entry said Keychain for both; that was wrong.)
  - **Known risk:** with Stream Encryption off, the `_main_h264` source is `ffmpeg:rtsp://<user>:<password>@...`
    (`go2rtc.py:29-31`), so the go2rtc-spawned ffmpeg very likely carries the recorder password in **`argv`, visible via `ps`**
    (PARITY M-009). Rev 2 widens this: with go2rtc authentication on, go2rtc may also place the **derived go2rtc passwords**
    in the argv of the `exec:` relay (`{output}` URL) and of its `ffmpeg:` sources. SPEC AC-015/AC-016 and PLAN U-14 therefore
    scan `ps -ww -axo args` of **every descendant** for the DVR password and both derived passwords; if any appears and no
    config, environment or file-descriptor mechanism exists to remove it, the unit stops and escalates. No exposure is
    accepted. PARITY Q-5 (Keychain for the recorder password) stays open.
  - **Migration:** on first launch the app may offer to import an existing `./data` from a `run.sh` install. **It copies,
    never moves**, and warns that importing the signing key changes which installation signs exports (PARITY Q-11, still
    open in detail).
  - `playback.db` is treated as **user data**, not a cache: it holds bookmarks and `calibration_history` that cannot be rebuilt
    (PARITY B-020; the backend inventory also calls it a cache). It is in the backup and never removed by a "clear cache".
- **Evidence:** `app/settings.py:9`, `app/recorder_guard.py:62`, SPIKE-3 (`SENTINEL_DATA` note), PARITY S header, P-011, B-020.
- **Consequences:** Backups, uninstall and "Erase all data" behaviour is specified in M-002, M-038, M-039 (PARITY Q-14 open).
  Clean child environment (E-011, E-008).
- **Parity IDs:** M-002, M-008, M-009, M-038, M-039, S-005, S-007, E-001, Q-5, Q-11, Q-14, B-020.

## D-14 LAN access

- **Status:** Decided (PARITY Q-3, Q-4; M-006).
- **Context:** Phones and TVs use the web UI served by the same backend, but it must not be reachable by default.
- **Decision:** LAN access is **off by default** (uvicorn binds `127.0.0.1`). Enabling it **requires an admin account to
  exist and sign-in to be enforced** (the Mac app creates the first admin through `POST /api/auth/admin/users`, R-054).
  When enabled the backend binds `0.0.0.0` (or the chosen interface), go2rtc WebRTC follows (D-12 item 5), and the app
  shows the LAN URL and a QR code for phones and TVs. **Rev 2:** the app also refuses to enable LAN unless the
  docs-closed gate (H-5) is active, checked at run time by probing `/openapi.json` for 404 (red-team RT7); and the server
  port is a **random loopback port while LAN is off, fixed at 18007 only while LAN is on** (RT5), so the stable port that
  phones need is not a fixed squat target the rest of the time.
- **Evidence (corrected in rev 2; the earlier "SPIKE-3 (ports, bind addresses)" is not supported, SPIKE-3 holds no bind
  information):** `app/go2rtc.py:52-57` (`BASE_CONFIG`: `api` and `rtsp` listen on `127.0.0.1`, `webrtc` on `":{port}"` i.e.
  all interfaces), `run.sh:15` (`HOST=${SENTINEL_HOST:-0.0.0.0}`, passed to uvicorn at `run.sh:316,333`), PARITY M-005, M-006,
  M-010, R-054, F-140.
- **Consequences:** Plain-HTTP LAN phones and TVs lose Playback (WebCodecs needs HTTPS or localhost); HTTPS on LAN is an open
  question (PARITY Q-8). `/docs` must be closed before LAN is usable (D-12). Trusted-network settings (F-145) interact
  with loopback and are specified in the SPEC.
- **Parity IDs:** M-005, M-006, M-010, F-140, F-145, F-087, Q-8.

## D-15 Target platform and toolchain

- **Status:** Decided.
- **Decision:** macOS 26.0+ (`LSMinimumSystemVersion` 26.0), Apple Silicon only, project generated by **xcodegen**
  (Earmark pattern). Local toolchain: Xcode 27.3 with Swift 6.4 (as reported by the orchestrator, not verified by the
  spec-writer). **CI fact (U-01 CI log, 2026-12-17): the hosted runner is `macos-26` with Xcode 26.6 and Swift 6.3.3.**
  The Swift code must therefore build with **Swift 6.3 and the macOS 26 SDK**; no Xcode 27 SDK-only API may be used, and the CI
  build is the proof (Swift 6 language mode, tools version 6.0). Visual design is **Liquid Glass**, adapted from the tokens in
  `docs/DESIGN.md`, and **respects Reduce Transparency, Reduce Motion and Increase Contrast**.
- **Evidence:** All four spikes ran arm64, macOS 26 or later; SPIKE-1/2 use macOS 26 APIs only. The spikes used Swift 5
  language mode in places (SPIKE-2: "no strict-concurrency churn in a spike"), so Swift 6 strict concurrency is new work.
- **Consequences:** No x86_64 slice and nothing is tested below macOS 26. Appearance and accessibility rows M-035, M-040 apply.
- **Parity IDs:** F-014, F-168, M-029..M-042.

## D-16 Testing strategy

- **Status:** Decided.
- **Decision:**
  - App logic: Swift Testing / XCTest (master clock port keeps the 56 vectors; settings validation; error-to-message tables;
    key bindings; timeline geometry).
  - Screens: XCUITest against the fake camera rig (`tools/test_rig.sh`) and a fake playback WebSocket.
  - Existing Python and Node suites run unchanged in CI.
  - Mutation testing: **mutmut** for Python; **muter** or hand-made mutants for Swift.
  - Real-recorder checks only in `MANUAL_TEST.md`. Never run `tools/test_m0.py`, `e2e_live.py`, `e2e_real_settings.py`,
    `e2e_stress.py`, `e2e_server_load.py`, `measure_playback_time.py`, `e2e_playback_sync.py`.
- **Evidence:** SPIKE-2 (`swift test` 56/56, byte-identical case list vs `node tools/test_masterclock.mjs`), SPIKE-4
  (mechanism assertions caught bugs that outcome assertions hid).
- **Consequences:** Tests assert only what a client can observe (PARITY W preamble: pre-accept closes appear as an HTTP 403).
  The dependencies (mutmut, muter, dmgbuild, xcodegen) are pre-approved by the user's brief (D-17); they are pinned and used only in dev/CI.
  **Rev 2 (CI feasibility):** GitHub-hosted macOS runners are virtual machines. Checks that need real hardware (VideoToolbox
  encode, hardware decode, CPU envelopes, frame-timing thresholds, the 4-hour soak, the clean-Mac install, multi-display)
  carry the tag **LO (LOCAL-ONLY)** in SPEC section 0.1, with the exact local command, and a CI fallback where one exists
  (software encoder to scratch files only, fake decoder, shorter harness run). A Python test that needs macOS APIs, the
  macOS go2rtc binary, `stat -f`, BSD `ps` flags or `select.kqueue` is named `tools/mac_it_*.py` so the ubuntu CI job
  (which runs every `tools/test_*.py`) never sees it; a pure-Python fake may stay `test_*.py` and must not import them.
- **Parity IDs:** all Verification columns.

## D-17 New developer, CI and app dependencies: pins and licences (dependency register)

- **Status:** Decided (rev 3, 2026-12-17). The user's brief **authorises adding the dependencies the Mac app needs, provided
  each is pinned, justified and licence-checked**. The former AGENTS.md "ask first" for these items (xcodegen, mutmut, muter,
  dmgbuild, PyAV build tools, Sparkle) is therefore **pre-approved**. Anything not in the list below still needs the user.
- **Decision:** every tool is **pinned by exact version and SHA-256** (release archive, never `brew install <name>` on CI),
  and the **unit that adds it fills in its row** (exact version, SHA-256, licence read from the upstream licence file, and one
  line of justification). Until a unit fills a row, the value is `TO FILL` and nothing is invented here. Only Sparkle ships
  in the app; the rest are development, CI or release-build tools.

  | Tool | Used by | Why | Licence | Pin (filled by the unit) |
  |---|---|---|---|---|
  | XcodeGen | U-01 (CI), U-21 | generate the Xcode project from `mac/project.yml` | MIT | **2.49.1**, `https://github.com/yonaskolb/XcodeGen/releases/download/2.49.1/xcodegen.zip`, SHA-256 `85a9fc411a8d0c1679093b9cd56f6cc4d6b360758eb8a0819cc730e10730f63b` (from a local download, equal to the digest GitHub shows for the asset); in `mac/build/pins.env`, verified in CI with `shasum -a 256 -c` |
  | mutmut | M100 and group Python units | mutation testing (D-16) | confirm | TO FILL: exact version in `requirements-dev.txt` |
  | muter (or hand-made mutants) | M100 and group Swift units | mutation testing (D-16) | confirm | TO FILL: exact release and archive SHA-256, or the patch-list script `mac/build/run-mutants.sh` |
  | dmgbuild | U-72 | build the DMG | confirm | TO FILL: exact version (and its wheel SHA-256) |
  | pkg-config, Cython and other PyAV build tools | U-71 (D-05 (a)) | build PyAV against our LGPL ffmpeg | confirm | TO FILL: exact versions and SHA-256 |
  | (other tools added later) | the adding unit | one line of why | licence read from the upstream file | TO FILL by the adding unit; add a row here in the same commit |
  | **Sparkle** | U-93 (ships in the app, SPM) | updater (D-10) | MIT plus bundled components (confirm in the unit and list in the Licences window) | TO FILL: **latest stable at implementation time**, exact SPM version and revision (Earmark used 2.10.1; do not assume it) |
  | Sparkle tools (`generate_appcast` / `sign_update`) | U-93, U-73 | sign the appcast with the `sentineleye` EdDSA key | same as Sparkle | TO FILL: from the pinned Sparkle release archive, SHA-256 verified |

- **Consequences:** an unpinned or unverified download in a workflow fails the workflow lint test (AC-912). A unit that adds
  a dependency edits only its own row of this table in the same commit.

## D-20 Unit decisions recorded during Phase 3

- **Status:** Decided (accepted by the orchestrator).
- **U-11 (`app/appsecret.py`, test-author decisions):**
  - The HMAC key is the **ASCII bytes of the 43-character secret string** (not the base64-decoded bytes).
  - API: `appsecret.enabled()`, `appsecret.matches(value)` (constant time) and `appsecret.go2rtc_credentials()`.
  - An empty value or one shorter than **32 characters** raises `SystemExit` with a **secret-free** message; the environment
    variable is **popped from `os.environ` even then**.
  - The module is imported **only under its flat name** (`import appsecret`), never as `app.appsecret`, so there is one copy of the state.
- **Toolchain fact:** see D-15 (`macos-26`, Xcode 26.6, Swift 6.3.3).
- **Parity IDs:** E-P1, Q-3, M-008.

## D-19 AirPlay / cast to a TV

- **Status:** Decided 2026-12-17 as a requirement. **The mechanism is not yet known**: PLAN U-94 is the discovery spike and
  U-95 the implementation.
- **Context:** The user stresses that the Mac app must be a **standalone** app with **no missing functionality**. A native
  TV mode (the web's NA-012) is **not required** on the Mac. Instead the Mac app sends pictures to a TV **the native Mac way**.
- **Decision (user decision):** new parity rows **M-043** "Send Live wall / focus view / Playback to a TV via AirPlay" and
  **M-044** "AirPlay route picker in the toolbar". **Chromecast:** there is no macOS Cast SDK, so it is recorded **N/A with that
  reason (NA-016)**, reopened only if U-94 finds a native path.
- **Open technical question (U-94, spike):** can content rendered through `AVSampleBufferDisplayLayer` /
  `AVSampleBufferVideoRenderer` be routed through `AVRoutePickerView` plus `AVSampleBufferRenderSynchronizer` to AirPlay on
  macOS 26? **Fail-closed default (applies until U-94's output is shown):** full-screen presentation on an **AirPlay extended
  display** using the existing M-030 "full screen on chosen display", with a toolbar button that opens the display / Screen
  Mirroring picker. The spec's acceptance criteria (AC-940..AC-947) hold for either mechanism.
- **Security:** AirPlay discovery is Bonjour on the LAN, so it needs no AGENTS.md exception. U-94 records whether it triggers the
  Local Network prompt (D-08). Enhanced output stays labelled ENHANCED on the external screen (AGENTS.md AI provenance), and
  roles are unchanged (a viewer cannot cast Playback or Events because the view itself is locked).
- **Parity IDs:** M-043, M-044, NA-012, NA-016, M-029, M-030.

## D-18 App-to-backend mutual authentication

- **Status:** Decided (rev 2), from red-team findings RT1, RT2, RT4, RT5.
- **Context:** The app sends the loopback app secret and the session cookie to whatever listens on the backend port. A
  process that binds the port in a restart gap (or after a crash) would receive them and could answer `GET /api/auth/me` with
  `{auth_enabled:false, via:"none", role:"admin"}`. A "check the listener's owner once before the first request" is
  racy (the owner can change afterwards, and it must be repeated on every respawn).
- **Decision:** a challenge-response **on every connection**, using an endpoint that exists only when `SENTINEL_APP_SECRET`
  is set. The app sends a fresh 32-byte random nonce and **nothing else secret** (no cookie, no header, no password, no
  body). The backend answers `HMAC-SHA256(key = app secret, msg = "sentinel-eye/app-hello/v1" || 0x00 || nonce || 0x00 ||
  purpose)`. The app compares in constant time **on the same TCP connection** that then carries credentials. An unverified
  reply of any kind (timeout, 404, wrong proof, a spoofed `me`) is a hard failure with a clear error, never a degraded
  mode. The same applies to every WebSocket (a handshake immediately before each upgrade) and to every backend respawn.
  *(Rev 2 of SEC-b, 2026-12-18: the former sentence about Digest-only RTSP and an RTSP listener-owner check is withdrawn. The app no longer talks to go2rtc at all; live video travels over the verified `/ws` connection, D-02 amendment.)*
- **Alternatives rejected:** (1) owner check before the first request (racy, see context); (2) a Unix-domain socket for the
  app (uvicorn has `--uds`, but the same server must also listen on TCP for the LAN web UI and go2rtc's loopback RTSP port is TCP
  regardless, so it would add a second listener design for a partial gain; worth revisiting later, not in v1);
  (3) the guardian pre-binding the listener (survives uvicorn restarts but not guardian restarts, and still needs
  per-connection proof for the cookie).
- **Evidence:** SPEC section 3 SEC-a2, `app/auth_api.py:58-71` (the no-accounts principal is `Principal(None,"Operator",
  "admin","none")` for anyone), `app/auth_api.py:90` (the `PUBLIC` pattern is a static regular expression, so the new
  route needs a deliberate, conditional entry).
- **Consequences:** this adds **one `/api/` route that exists only when the secret is set** (so SPEC AC-904 and AC-224 change
  from "no new route" to "one conditional route"), and the handshake must be domain-separated so it cannot be used as an
  oracle for the go2rtc credentials, which are HMACs under the same secret (AC-021).
- **Parity IDs:** M-008, M-011, M-004, E-P1.

### D-18 rev 2 (2026-12-18): channel binding (red-team U-91)

- **Status:** Decided by the orchestrator within the approved architecture. Experiments E1..E4 (below) have
  **run (2026-12-18)**, and their results are recorded in place; the design was adjusted where they required it (the backend
  is now always started programmatically, item 4). Nothing of rev 1's hello has shipped, so the label is bumped.
- **Gap in rev 1:** a **relay** that sits between the app and the real backend forwards the hello, returns the valid proof, and
  then receives `X-Sentinel-App` (the raw secret) and the session cookie. The proof only showed that *some* connection reaches
  the real backend, not that *this* connection does. Openings: LAN mode (backend on `0.0.0.0:P`, another process binds the more
  specific `127.0.0.1:P`) and any reconnect to a stale port after the backend died.
- **Decision (seven parts):**
  1. **Channel binding.** `proof = HMAC-SHA256(secret, "sentinel-eye/app-hello/v2" 0x00 nonce 0x00 purpose 0x00 server_host
     0x00 server_port 0x00 client_host 0x00 client_port)`, where server and client are the connection endpoints **as the
     backend sees them** (`scope["server"]`, `scope["client"]`). The Swift client computes the expected proof from its own
     `NWConnection` **remote** (= server) and **local** (= client) endpoints. A relay changes at least the client endpoint, so any
     mismatch is a hard failure and no credential is sent. Normalisation is exact (SPEC SEC-a2: IP literals only, lowercase, no
     zone, IPv4 dotted without leading zeros, IPv6 RFC 5952 compressed, IPv4-mapped IPv6 converted to IPv4, ports decimal ASCII);
     shared vectors in `tools/vectors/hello.json` (AC-025). **E2 measured:** uvicorn's `scope` client/server tuples equal the
     client's `getsockname()`/`getpeername()` exactly (HTTP and WebSocket); the `NWConnection` side is covered by AC-025.
  2. **Same connection.** The hello and every credentialed request and WebSocket upgrade travel on the **same TCP connection**
     (keep-alive); a new connection needs a new hello. **E2 measured:** uvicorn 0.53.0 with `--http h11` and `--http httptools`
     accepts a WebSocket upgrade as the second request on a keep-alive connection after `GET /hello`, so this is feasible.
  3. **No proxy headers (required, E3).** Default uvicorn trusts `X-Forwarded-For` from `127.0.0.1`
     (`forwarded_allow_ips`), which turned `scope["client"]` into `["10.9.9.9", 0]`; with `proxy_headers=False` the client is
     the real peer. So `proxy_headers=False` is mandatory, and the hello also refuses any request carrying a proxy header (the
     U-12 list), so a relay cannot forge the endpoints the backend reports.
  4. **LAN mode never binds `0.0.0.0`, and the backend is always started programmatically (E1, E4).** **E1 measured:** uvicorn
     binds with `SO_REUSEADDR` only; with the backend on `0.0.0.0:P` a same-uid process with `SO_REUSEADDR` **can** bind
     `127.0.0.1:P` and receives the loopback connects (the hijack is real); with the backend on explicit `127.0.0.1:P` plus
     `LAN-IP:P`, a second process cannot bind `127.0.0.1:P` (refused in all option sets) and a `0.0.0.0:P` bind never receives
     traffic for those addresses. Cross-uid was not tested (BSD semantics predict no sharing without `SO_REUSEPORT` on both,
     unconfirmed for Apple): MANUAL_TEST item. **E4 measured:** two explicit sockets work **only** through the programmatic API
     `uvicorn.Server(uvicorn.Config(app, proxy_headers=False)).serve(sockets=[sock127, sockLAN])`; the CLI `--fd` takes one int
     (an AF_UNIX path) and cannot be used. Decision: the guardian always runs `launch.py script serve.py` (a new bundle
     resource created by U-98) with the socket list (loopback only while LAN is off). The LAN data path (a device reaching
     `LAN-IP:P`) was not exercised in the sandbox (`lsof` confirmed both listeners): MANUAL_TEST item. Also, before every
     (re)connect the app checks with libproc that **every** listening socket on `P` belongs to the backend pid it spawned
     (AC-028); this complements the hello and does not replace it.
  5. **Label v1 to v2.** U-91's frozen tests and `tools/vectors/hello.json`, and U-02's stub hello and its frozen test, change
     under PLAN unit **U-98**, each a **logged** frozen-test change in `docs/mac/FROZEN.md` (reviewed by a different test-author).
  6. **Client requirements.** Fresh 32-byte `SecRandomCopyBytes` nonce per connection and per upgrade, canonical unpadded
     base64url; hello with no `Cookie`, `X-Sentinel-App` or `Authorization`; require HTTP 200, a matching `purpose` echo and a
     constant-time proof compare; no redirects; any non-200 or timeout is a hard failure and credentials are **never** retried
     on that listener (AC-029, U-92).
  7. **Residual, accepted:** a relay can **deny service**. It can never obtain credentials. Same-uid malware stays out of scope.
- **Considered, not adopted: Unix-domain socket for app-to-backend traffic** (a `0700` directory, `getpeereid`).
  - Pros: removes port squatting for the app's own traffic entirely; the kernel supplies the peer identity; no proof or
    normalisation rules to get wrong.
  - Cons: uvicorn needs a UDS listener next to TCP (the LAN web UI is TCP, so `sockets=[...]` again); the Swift transport
    (`VerifiedConnection`, `LoopbackHTTP`, `LoopbackWebSocket`) must run HTTP and WebSocket over a UDS `NWConnection`; it does
    not tell same-uid processes apart; go2rtc's loopback RTSP stays on TCP regardless (its API is already a socket, SEC-b rev 2), so only part of the squatting surface goes
    away; and the test fixtures (stub backend, squatter, Playback fixture) all assume TCP.
  - **Kept as the fallback.** E2 showed channel binding is workable, so it is not needed now; it applies if a future uvicorn
    stops keeping the connection open for the credentialed request or the upgrade.
- **Experiments (done 2026-12-18; raw evidence in `docs/mac/spikes/SPIKE-6-d18.md`, being produced):** **E1** bind semantics; **E2** uvicorn keep-alive, upgrade as the second request, and `scope`
  versus socket addresses; **E3** proxy-header trust; **E4** two explicit sockets (programmatic only). (The spec-writer's earlier
  provisional "E3", `scope` versus `NWConnection` agreement, is merged into E2 for the server side and into AC-025 for the
  Swift side.) Open: cross-uid bind (E1) and the LAN data path (E4) are MANUAL_TEST items for the clean-account run.
- **Consequences:** new unit U-98 (PLAN), which also creates `Resources/serve.py`; new SPEC SEC-a2 rows and AC-025..AC-029,
  AC-020/AC-021/AC-110 amended; U-92 and U-22 must implement the client requirements and the v2 message; U-19's guardian runs
  `launch.py script serve.py` (not the uvicorn CLI); U-24 passes the bind list (loopback, plus the LAN address when LAN is on);
  U-66's LAN-on audit expects exactly the two sockets of AC-027.

## D-21 Build first, test in batches (user, 2026-12-23)

Replaces the per-unit test-first process (D-16, and the test-first order in PLAN.md) for the remaining units, so the
user gets a working app sooner. UI bugs will surface later and some rework is likely.

- **While building:** compile, existing tests and macOS CI before each merge; one review per milestone batch; one
  launch-and-look check per milestone on synthetic cameras.
- **Still tested and reviewed with the change:** passwords, user roles, settings saves, recorder login and lockout,
  and anything that deletes or overwrites files.
- **Deferred:** new XCUITests (run after milestone 4), separate test-author and frozen-test rounds for UI units, and
  mutation, red-team, soak, kill-timing and accessibility passes (before release).
- **Milestones:** (1) launchable app, (2) live view with recorder setup, (3) playback, events and exports,
  (4) everyday use, (5) remaining features, then the deferred testing and release.

