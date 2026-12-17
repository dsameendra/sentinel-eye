# Spike 2: frame-locked 4-camera playback in a native client

Branch `mac/spike-playback`. Code: `mac/spikes/playback/`. Wire contract:
[PLAYBACK-WS-PROTOCOL.md](PLAYBACK-WS-PROTOCOL.md). Raw summaries: `mac/spikes/playback/results/`.
Everything here ran against a **fake** `/api/playback/ws` serving synthetic footage; no recorder was contacted.

## Decision

**GO.** The existing playback WebSocket is enough for a native client: no backend change is needed. A Swift port of
`masterclock.js` + `wcplayer.js`'s store/pump, one `VTDecompressionSession` per channel, one
`URLSessionWebSocketTask` per pane and an `AVSampleBufferDisplayLayer` per pane reproduced the web semantics in all
four scenarios: **every displayed set of four frames was the exact frame the master clock selects (0 mismatches in
about 66 000 pane-ticks over five runs, checked against the footage index and against the label burnt into the decoded
pixels)**.

Two caveats, stated up front:

1. "Skew within one frame interval" holds **nominally only on the jitter-free control** (worst lag 0.976 of 1/fps, spread
   50-67 ms against 83.3). On footage with +-10 ms label jitter (as the DVR's labels have) it holds against each frame's
   *actual* successor spacing (worst 0.98), while the nominal ratio is 1.10-1.24 and the spread 90-95 ms against 83.3:
   a frame may lag T by its real gap, nominal + up to 20 ms. That is label noise surfaced by the strict
   "newest <= T" rule (which the web client applies too), not a presentation fault.
2. The fake server is mine. Passing it proves the client matches my reading of the protocol, not that the real
   `playback_ws` agrees. Follow-up (cheap): run the real `playback_ws` with `RtspClient` faked as
   `tools/test_playback_feed.py` does, and point this client at it.

## What was built

```
mac/spikes/playback/
  Package.swift                      SwiftPM, macOS 26, arm64, Swift 5 language mode (no strict-concurrency churn in a spike)
  Sources/PlaybackCore/              Foundation only
    MasterClock.swift                line-for-line port of web/js/masterclock.js (clock, frameAt/shownIndex, paneState,
                                     shouldWait, gapJump, feedPlan, decodeAhead, trimDecoded, skew)
    Protocol.swift                   JSON notes, 9-byte frame header, Annex-B -> length-prefixed samples + parameter sets
  Sources/PlaybackSpike/             the app (SwiftUI window, 2x2 grid) + headless scenarios
    WSLink.swift                     URLSessionWebSocketTask wrapper (no Origin, 64 MiB max message)
    ChannelDecoder.swift             VTDecompressionSession per channel, hw/sw/auto, reads back what VT actually chose
    Pane.swift                       port of wcplayer.js: encoded store, decode pump, status, feed steering, eviction
    Model.swift                      port of playback.js: seekTo/play/pause/setSpeed/stepFrame/_tick/_onSegment, per-tick log
    Display.swift                    AVSampleBufferDisplayLayer panes (DisplayImmediately: the clock picks the frame), SwiftUI controls
    Footage.swift, Metrics.swift, Scenarios.swift   ground truth (file index + barcode), judging, CLI scenarios
  Tests/PlaybackCoreTests/           swift-testing port of tools/test_masterclock.mjs (+ protocol/Annex-B cases)
  fake_ws.py                         fake /api/playback/ws (pre-roll, bursty pacing, hold/resume/speed acks, 16-stream budget, queued, 403s)
  tools/gen_footage.py               4 x 1080p synthetic channels with burnt-in label digits and a 34-bit barcode
  run_scenarios.sh, run_bench.sh     the runs below
```

Main footage (6 min each, 4 Mbit/s, no B-frames, in-band parameter sets, AUD per access unit, no scene-cut keyframes):

| ch | codec | fps | starts at | keyframe every |
|---|---|---|---|---|
| ch1 | H.265 | 15 | T0 + 0.0 s | 20 s |
| ch2 | H.265 | 15 | T0 + 7.3 s | 50 s |
| ch3 | H.264 | 15 | T0 + 2.1 s | 30 s |
| ch4 | H.265 | 12 | T0 + 12.9 s | 25 s |

The control/bench set is the same generator with `--codec hevc --jitter 0` (5 min, all four channels H.265, labels exactly n/fps).
Labels of the main set are float64 epoch seconds with +-10 ms jitter, strictly increasing. The same label function drives the burnt-in
digits, the barcode, the JSON index and the wire label, so a decoded pixel can be checked against the label it was
delivered under (this catches VideoToolbox returning a frame for the wrong timestamp, which a log of labels alone
cannot). Seeking 80 s into the footage starts ch2 at its keyframe 22.7 s earlier (pre-roll).

## Frame-lock results

Run: `mac/spikes/playback/run_scenarios.sh FOOTAGE RESULTS PYTHON [JITTER_FREE_FOOTAGE]`. Display tick = 60 Hz timer on
the main queue, one log row per tick (`results/*.csv.gz`: T, per-pane state, shown label, barcode label, oracle
label). "All-ok ticks" = all four panes in state `ok`. Oracle = the newest label <= T in the file index (the web
rule), independent of anything the client received. A run **fails** on any of: oracle or barcode mismatch, the clock
running while a pane was not `ok`, a pane `off` on any measured tick, a pane lagging more than its real gap or
the spread exceeding the largest real label gap, or (play runs) an effective speed under 90% of the request.
No committed run had a pane `off` on a measured tick.

**Which "one frame interval"?** The wire labels of the main footage carry +-10 ms of jitter, as the DVR's RTP-derived
labels do, so the real spacing of a channel's labels is 1/fps plus up to 20 ms (largest real gap: 103.0 ms for the 12 fps
channel against 83.3 nominal). A frame chosen as "newest <= T" can therefore lag T by its real gap, not by 1/fps. The
table reports the literal test against real spacing; the **jitter-free control** (same decode/clock path, labels exactly
n/fps, 4 x H.265, 300 s) shows the nominal test passing, which isolates the overshoot to the injected jitter.

| Footage / scenario | Ticks measured (all-ok) | Oracle mismatches | Barcode mismatches | Running while a pane not ok | Pane off | Max lag behind T, ms (ch1/ch2/ch3/ch4) | Lag / actual gap to next frame | Lag / nominal 1/fps | Max spread of the 4 shown frames | Effective speed |
|---|---|---|---|---|---|---|---|---|---|---|
| jitter +-10 ms, 1x, 60 s after lock | 3601 (3600) | 0 / 14400 | 0 | 0 | 0 | 73.4 / 73.6 / 73.6 / 90.0 | 0.976 | 1.103 | 89.8 ms (real max gap 103.0) | 1.00x |
| jitter +-10 ms, 4x, 60 s after lock | 3600 (3600) | 0 / 14400 | 0 | 0 | 0 | 74.0 / 64.1 / 61.1 / 100.3 | 0.978 | 1.203 | 95.1 ms | 4.00x |
| jitter +-10 ms, chaos (10 seeks, 8 pauses, speeds 1/2/4/0.5/1, steps) | 6806 (2188) | 0 / 8752 | 0 | 0 | 0 | 79.3 / 82.5 / 80.6 / 97.8 | 0.980 | 1.238 | 89.9 ms | n/a |
| **jitter-free control**, 1x, 60 s | 3600 (3600) | 0 / 14400 | 0 | 0 | 0 | 52.2 / 51.9 / 51.9 / 70.4 | 0.845 | **0.845** | **66.7 ms** (<= 83.3) | 1.00x |
| **jitter-free control**, 4x, 60 s | 3601 (3599) | 0 / 14396 | 0 | 0 | 0 | 58.7 / 64.7 / 64.7 / 81.3 | 0.976 | **0.976** | **50.0 ms** (<= 83.3) | 3.83x |

Own nominal intervals: 66.7 ms (ch1-3), 83.3 ms (ch4). In the control, every pane lags T by less than its own frame
interval and the four shown frames are within the largest interval, as asked. With jitter the lag stays below the real
gap to the successor (0.98) and the spread below the largest real gap, but exceeds the nominal 1/fps by up to 24%:
that is the label noise, not a presentation error. Because the footage index is the oracle, "0 oracle mismatches" is
the strongest statement: every pane showed exactly the frame the web rule selects, in every run, 66 000 pane-ticks.

Chaos landing checks (the "pause/seek lands on the requested frame" semantic): 5 paused seeks, each followed by +2/-1
frame steps: **10/10 landed on exactly the oracle frame in all four panes**, the picture and T stayed frozen for 1 s of
pause each time, and 3 mid-play pauses held T. Seeks took a median ~6 s (max ~12 s) to lock; that is the keyframe
pre-roll (up to 50 s of footage decoded through at the 4x feed), inherent to the server protocol, not the decoder
(see risks).

Screenshots (synthetic footage, visual confirmation): `img/spike2-window-1x.png` (the real window, taken with
`screencapture -l`, which worked without extra permission for the app's own window) and
`img/spike2-composite-1x.png` (the four buffers actually presented, composited by the app). The burnt-in readouts in
the window shot are 110.000, 109.959, 109.958, 109.987 s: each within its own frame interval of the others. (The small
HUD text refreshes at 10 Hz and can be up to 100 ms older than the pictures; the burnt-in digits are the ground truth.)

## Master-clock port: identical frame choice

`swift test` (Swift Testing; output in `results/swift-test.txt`) runs all 56 cases of `tools/test_masterclock.mjs`
with the same case names in the same order, plus protocol and Annex-B checks:

```
56/56 passed
Test masterClockPort() passed, Test protocolAndAnnexB() passed
Test run with 2 tests in 0 suites passed
```

`node tools/test_masterclock.mjs` prints the same 56 PASS lines (`results/node-masterclock.txt`); the two case lists were
diffed and are identical. The end-to-end runs above are the integration proof that the port selects the same frames.

## HW vs SW decode (4 x H.265 1080p, 4 Mbit/s each; 30 s after first lock)

Footage: the jitter-free all-H.265 set. `ChannelDecoder` with `--decoder hw` (HW required), `sw`
(`EnableHardwareAcceleratedVideoDecoder=false`) or `auto`. The session's real choice is read back
(`UsingHardwareAcceleratedVideoDecoder`): `HW` on every channel for hw; for sw the property is absent and the decoder runs
in `VTDecoderXPCService`. **VideoToolbox does have a software HEVC decoder on this machine (M3 Pro, macOS 27.3) and it is
selectable: no extra dependency.** Its CPU is charged to `VTDecoderXPCService`, not the app, so the table sums both:

| Mode | Speed | App CPU | VTDecoderXPCService CPU | Total | App RSS avg / max | Effective speed |
|---|---|---|---|---|---|---|
| HW | 1x | 24% | 9% | 34% of one core | 177 / 222 MB | 1.00x |
| HW | 4x | 44% | 28% | 71% | 287 / 362 MB | 3.72x |
| SW | 1x | 11% | 65% | 76% | 180 / 218 MB | 1.00x |
| SW | 4x | 13% | 156% | 169% | 275 / 347 MB | 4.00x |

Reading it: SW costs about 2.2x the CPU of HW at 1x and 2.4x at 4x; four H.265 1080p streams at 4x in software take
1.7 cores and still hold 4.00x, so SW is viable on any Apple-silicon Mac, at a battery cost. (The HW 4x run's 3.72x is
below SW's 4.00x: scheduling noise on a shared machine, not decode capacity; the 90% criterion held.) The app's own CPU is
mostly instrumentation (a barcode read of every presented frame, the 60 Hz timer, array maps in `Pane.decodedAt`)
plus the loopback traffic, so treat that column as an upper bound. The machine was shared (machine-wide busy 16-35% with
nothing else of ours running), so expect a few points of noise. App RSS excludes the XPC process's own memory. Frame lock
held in every mode (`results/bench-*.txt`).

**What this does not tell us:** HW H.265 decode worked on synthetic x265 footage. `tools/NOTES.md` records that
VideoToolbox HW H.265 decode errors on *this DVR's* stream (stalls to the next keyframe). That is a property of the
DVR's bitstream and cannot be tested without the recorder. Recommendation: ship `auto` for H.264, **SW as the H.265
default** (as the notes say), with a settings switch to try HW and a watchdog (decode errors > N, or no frame out for 2 s
while input flows => recreate the session in SW mode). Re-measure with the real DVR by the user.

## Findings in the existing protocol/web client

1. **Latent web stall (`FEED.maxBytes`).** `wcplayer.js` passes the pane's *total* encoded bytes (ahead and behind T)
   to `feedPlan`, which holds the feed whatever the time above 48 MB. With the recorder's real ~5 KB frames that is
   minutes of footage, but with a higher bitrate (4 Mbit/s here: 96 s of ch2 = 48 MB) the buffer *behind* T alone
   trips it while the pane is starved for T: the feed is held, T cannot advance, and eviction cannot free anything
   (the next keyframe is inside `KEEP_ENCODED_BEHIND_S`). Reproduced with the web rule against the final fake
   (`--web-byte-cap`, 4x, 60 s: `results/play4x-web-byte-cap-stall.txt`): effective speed 1.22x, the clock waiting on
   2490 of 3587 ticks; the same run without the flag: 4.00x, 0 waiting. (The run still prints PASS in that file: it
   predates the 90%-of-requested-speed criterion; the effective-speed line is the evidence.) The native port counts only
   bytes *ahead* of T (documented deviation in `Pane.steerFeed`). Worth fixing in the web client too (`web/` was out
   of scope here).
2. The real server **waits up to 25 s for a slot** and sends `queued`; my first fake refused instantly, which made
   chaos seeks fail (four old sockets closing while four new ones open exceed 4 sessions / 16 streams). The client
   handled `queued` fine once the fake behaved like the real pool; the lesson is that a seek storm *will* hit this.
3. See PLAYBACK-WS-PROTOCOL.md section 7 for the awkward bits (403-only closes, silent `speed` for viewers, no `pre` flag,
   inconsistent acks, global speed budget).

## Risks and open items

- **Pre-roll latency.** After every seek the panes decode up to 50 s of footage through before the clock can start:
  5-12 s here with a fake that serves at exactly 4x on loopback. On the real DVR delivery is "0.5-1.5x of Scale, with
  several-second near-stalls" (NOTES.md) so expect longer. Nothing in the client can shorten it (only the server could,
  e.g. keyframe-only pre-roll); UI must show a progress state, and seeks within the 60 s buffer are instant.
- **Real-recorder behaviour is unverified:** 453 mid-session, the 400 "too close to now" back-off (`display_from`
  moves), calibration-based labels, in-session `seek`, HEVC HW decode stalls, auth cookie + `wss`. Exercised against the
  fake: the 403-then-retry path (`--refuse-first 3`: three refused handshakes, then a normal lock after 11 s), `queued`
  (`--queued 1.5`), and the seek-storm slot wait. Implemented but **not** exercised: `error` notes (`--error-channel`),
  4401/4403, refused speeds (`feedRefused` stayed 0), the `display_from` clock move-back, in-session `seek`.
- **Threading.** The spike does everything on the main queue (WebSocket receive, VT callbacks hopped to main, 60 Hz
  timer). Fine at 4 x 1080p x 4x here (the tick ran at 59.5-60 Hz in every log), but a product build should move the store/
  decode to a dedicated queue and drive presentation from `CADisplayLink`/`NSView.displayLink`, not a timer.
- **What "skew" measures.** Lag is `T - shown label` at each tick; it is the frame-choice skew. The real display adds up to
  one vsync (16.7 ms) after the tick and AVSampleBufferDisplayLayer latency, which the log cannot see; the screenshot
  confirms the content, not the photon time. Barcode verification proves the pixels belong to the label.
- **Memory.** 4x playback peaked at 422 MB RSS (decoded frames are 3 MB each, ~36 per pane at 4x). The web caps at 48
  decoded frames per pane; keep the cap and the 8-frame step-back window.
- **Seeking one pane at a time costs a slot.** Native follows the web: a new socket per seek. If seek storms prove
  slow, in-session `seek` (no new login, 70-100 ms) is the lever, but it has no sequence number (only the `segment`
  marker) and must reset the pane store on that marker.
- Spike scope only: no signed-in session, no `wss`, no viewer-role (1x) handling, no zoom/enhance, no HEVC 10-bit.

## Reproduce

```sh
V=/path/to/.venv/bin/python3          # needs numpy, websockets
$V mac/spikes/playback/tools/gen_footage.py /tmp/pbfootage --seconds 360                      # main set, ~7 min, ~700 MB, keep out of git
$V mac/spikes/playback/tools/gen_footage.py /tmp/pbj0 --seconds 300 --codec hevc --jitter 0     # 4 x H.265, jitter-free (control + HW/SW bench)
mac/spikes/playback/run_scenarios.sh /tmp/pbfootage /tmp/pbresults $V /tmp/pbj0                 # play 1x, 4x, chaos, control 1x/4x (~12 min)
mac/spikes/playback/run_bench.sh /tmp/pbj0 /tmp/pbresults $V                                    # HW vs SW (~3 min)
(cd mac/spikes/playback && swift test)
# interactive: fake_ws.py /tmp/pbfootage & ; .build/release/PlaybackSpike --footage /tmp/pbfootage --gui
```
