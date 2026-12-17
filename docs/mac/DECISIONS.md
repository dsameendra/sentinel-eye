# Sentinel Eye for macOS: decision log

ADR-style records. Status is **Decided** or **PENDING USER**. A PENDING entry states a recommendation but changes
nothing until the user answers. Parity IDs refer to `docs/mac/PARITY.md`; evidence is in `docs/mac/spikes/`.
Where this file and the code disagree, the code wins and this file gets fixed. Evidence figures are copied from the
spike documents (measured on one Apple Silicon Mac against a synthetic rig; never the real recorder).

| ID | Title | Status |
|---|---|---|
| D-01 | Fully native UI | Decided |
| D-02 | Live transport and decode | Decided (real-DVR H.265 check is a manual user step) |
| D-03 | Playback client | Decided (two follow-ups) |
| D-04 | Bundling | Decided |
| D-05 | PyAV bundles GPL libx264/libx265 | **PENDING USER** |
| D-06 | LGPL ffmpeg: no libx264 | Decided |
| D-07 | Process lifecycle | Decided (start timeout to add) |
| D-08 | Local Network permission | Decided (prompt behaviour is a manual check) |
| D-09 | Signing and distribution | Decided |
| D-10 | Updates | **PENDING USER** |
| D-11 | AI enhancer on Mac | **PENDING USER** |
| D-12 | Backend hooks and two backend fixes | Decided (each is its own test-first unit); one sub-item needs approval, see entry |
| D-13 | Data and credentials | Decided (RTSP password in argv to be evaluated in the spec) |
| D-14 | LAN access | Decided |
| D-15 | Target platform and toolchain | Decided |
| D-16 | Testing strategy | Decided |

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
- **Consequences:** Every F-row needs a native implementation and test. Web-only items are N/A (NA list, still
  pending approval, see STATUS). W-006 needs a native live player (D-02). `web/` is not modified by the Mac work.
- **Parity IDs:** all F-*; NA-001..NA-015; W-006; X-008, X-009; M-010.

## D-02 Live transport: RTSP client, VideoToolbox, one display layer per tile

- **Status:** Decided. The H.265 behaviour on the real DVR is unverified here and is a manual user check.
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
  - The launcher runs `python3.14 -I -B -m uvicorn --app-dir Resources/app server:app` (`-I` ignores `PYTHON*`; `-B` stops
    bytecode writes). Signing is inside-out. The only entitlement is `com.apple.security.cs.disable-library-validation`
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
  (pinned tarball plus `build-ffmpeg.sh`, no patches). ffmpeg tarball hash is trust-on-first-use: verify the upstream GPG
  signature once in CI. Health-check timeout must be generous. Not tested: macOS below 26, x86_64, the `rtsp` push into
  go2rtc, go2rtc's `ffmpeg:` transcode source.
- **Parity IDs:** M-001..M-005, M-021, E-001, E-011, E-018.

## D-05 PyAV bundles GPL libx264 and libx265

- **Status:** **PENDING USER.**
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
- **Consequences:** Until decided, no public release can be cut. Whichever option is chosen, `tools/test_export.py` must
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

- **Status:** Decided.
- **Context:** Ad-hoc signing changes the designated requirement on every build. That breaks Keychain item access and
  TCC/Local Network grants across updates. Ad-hoc also has no Team ID, which is why library validation must be disabled
  (D-04). No Apple Developer ID is assumed.
- **Decision:**
  - Sign every release with a **stable self-signed code-signing identity, "Sentinel Eye Code Signing"** (same pattern as
    the Earmark/Downer apps), not per-build ad-hoc.
  - **Not notarized.** First-open Gatekeeper steps (right-click Open, or `xattr -dr com.apple.quarantine`) are documented
    in the README and the DMG background.
  - **arm64 only; `LSMinimumSystemVersion` 26.0.**
  - DMG built with a **pinned `dmgbuild`**; a SHA-256 file is published alongside.
  - **GitHub Actions builds the release.** The signing identity (.p12 and its password) is stored as repository secrets.
    A credentials record is kept on the user's Desktop, owner-only. Neither the .p12, the password nor the record is
    ever committed or printed.
- **Evidence:** SPIKE-3 (entitlement experiment, ad-hoc `flags=0x10002(adhoc,runtime)`, `TeamIdentifier=not set`, DMG verify
  VALID). Whether a self-signed stable identity keeps the Local Network and Keychain grants across updates is **not yet
  proven** and is a manual check (SPIKE-4 open item 5).
- **Consequences:** The self-signed identity does not remove the Gatekeeper warning. The certificate's expiry and renewal
  need a calendar note. Rotating the identity resets Keychain and TCC grants for users, so rotate rarely.
- **Parity IDs:** M-008, M-038, M-039 (grants and data survive updates); distribution rows in PARITY section M.

## D-10 Updates

- **Status:** **PENDING USER.**
- **Context:** AGENTS.md forbids off-LAN network calls, with one exception for pinned, checksum-verified model downloads.
- **Options:**
  - **(a) RECOMMENDED:** no built-in updater. A "Check for updates" menu item opens the GitHub releases page in the user's
    browser. The app itself makes no off-LAN call.
  - (b) Sparkle with automatic checks **off** and an opt-in setting. Enabling it adds an off-LAN call to the update feed
    (an exception to the AGENTS.md rule that the user must approve), and an EdDSA update-signing key would be created
    and must be guarded.
- **Evidence:** AGENTS.md "Security rules", `SECURITY.md`.
- **Consequences:** Under (a) updates need a manual DMG install, and the data dir survives it (D-13). Under (b) the CSP and
  the "no network calls off the LAN" statement in the About text need an explicit exception.
- **Parity IDs:** M-* (About, version), F-014 (Help menu).

## D-11 AI enhancer on Mac

- **Status:** **PENDING USER.** (PARITY Q-7.)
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
  need `com.apple.security.cs.allow-jit`. Option (a) widens the off-LAN exception, which needs the user's approval
  and an AGENTS.md update.
- **Parity IDs:** F-082, F-127, F-150..F-152, F-171, R-027..R-033, E-010, S-029..S-034.

## D-12 Backend hooks and two fixes

- **Status:** Decided as a plan. Each item lands **test-first as its own unit**. The `/docs` item below needs the user's
  approval to touch `app/` (PARITY Q-16).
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
  - **Two fixes that apply to everyone** (they change `run.sh` and Docker behaviour):
    - `go2rtc.source_for` must **quote exec paths that contain spaces** (bug found in SPIKE-3). It builds
      `exec:{sys.executable} {RELAY} ... --settings {SETTINGS_FILE}` unquoted. With the bundled go2rtc, unquoted
      `exec:/.../sp ace/x.sh` fails with `fork/exec /.../sp: no such file or directory`; `exec:"/.../sp ace/x.sh"` runs.
      `~/Library/Application Support/SentinelEye` contains a space, so encrypted streams (the DVR case) would break.
      Identical behaviour for space-free paths.
    - `/docs`, `/redoc` and `/openapi.json` must **not be reachable by non-admins** (PARITY B-016). Rig evidence: a signed-in
      viewer received a 58-path OpenAPI listing including admin routes. **Proposed fix:** disable them
      (`docs_url=None`, `redoc_url=None`, `openapi_url=None` on `FastAPI(...)`, `server.py:92`). Nothing in `web/` calls them.
      Needs the user's approval (affects `run.sh` and Docker users).
- **Evidence:** SPIKE-3 (hooks, quoting test, git finding); PARITY B-016 and E-section.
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
  - **Mac-app-owned secrets** (the session token, the loopback app secret) go in the **Keychain**.
  - **Known risk:** with Stream Encryption off, the `_main_h264` source is `ffmpeg:rtsp://<user>:<password>@...`
    (`go2rtc.py:29-31`), so the go2rtc-spawned ffmpeg very likely carries the recorder password in **`argv`, visible via `ps`**
    to other local users (PARITY M-009; whether macOS 26 shows other users' arguments is to verify on the rig with
    `ps -ww -o args`). The spec must evaluate moving it out of argv (config or environment instead of the URL, or routing the
    transcode through the relay). PARITY Q-5 (Keychain for the recorder password) stays open.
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
  shows the LAN URL and a QR code for phones and TVs.
- **Evidence:** PARITY M-005, M-006, M-010, R-054, F-140; SPIKE-3 (ports, bind addresses).
- **Consequences:** Plain-HTTP LAN phones and TVs lose Playback (WebCodecs needs HTTPS or localhost); HTTPS on LAN is an open
  question (PARITY Q-8). `/docs` must be closed before LAN is usable (D-12). Trusted-network settings (F-145) interact
  with loopback and are specified in the SPEC.
- **Parity IDs:** M-005, M-006, M-010, F-140, F-145, F-087, Q-8.

## D-15 Target platform and toolchain

- **Status:** Decided.
- **Decision:** macOS 26.0+ (`LSMinimumSystemVersion` 26.0), Apple Silicon only, Xcode 27.3 with the Swift 6.4 toolchain,
  project generated by **xcodegen** (Earmark pattern). Visual design is **Liquid Glass**, adapted from the tokens in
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
  Adding any dependency (mutmut, muter, dmgbuild) is "ask first" under AGENTS.md; they are pinned and used only in dev/CI.
- **Parity IDs:** all Verification columns.
