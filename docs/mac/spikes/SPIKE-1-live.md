# Spike 1: native live grid with VideoToolbox

Branch `mac/spike-live`. Code: `mac/spikes/live/` (SwiftPM, macOS 26, arm64, no third-party code).
Run: `swift build -c release`, then `mac/spikes/live/run.sh <label> <rtsp-url> <tiles> <layer|vt-hw|vt-sw> [seconds]`
(`matrix.sh` runs the whole matrix). Raw per-tile results: `mac/spikes/live/results/*.json`.

## Decision

**go2rtc RTSP re-stream (TCP interleaved) -> own RTSP client + RTP depacketizer in Swift (Network.framework)
-> access units -> `VTDecompressionSession` (HW or SW) -> `AVSampleBufferDisplayLayer`** (one per tile, in an
`NSViewRepresentable`). No third-party dependency, no WKWebView, about 600 lines of Swift in total
(RTSP 190, depacketizers 70, tile pipeline 230). Samples are marked `DisplayImmediately`, so the layer never
waits on a timebase: the display latency floor is one screen refresh.

Streams used (the ones the backend already configures): `rtsp://127.0.0.1:<rtsp>/<channel>_sub` and `_main`
(`app/go2rtc.py: stream_names`). The sub streams are `preload`ed by the backend, so a tile attaches to a hot stream.
Unencrypted rig only: real recorders go through `hikrelay` + go2rtc `exec:`, which is invisible to the client.

Three decode paths are implemented and selectable per run:

| mode | what decodes |
|---|---|
| `layer` | compressed samples go straight to `AVSampleBufferDisplayLayer` (Apple decides, always HW when it can) |
| `vt-hw` | our `VTDecompressionSession`, `EnableHardwareAcceleratedVideoDecoder=true` |
| `vt-sw` | our session, `EnableHardwareAcceleratedVideoDecoder=false` (the property read back says "software") |

Software H.265 decode works on macOS 26 through VideoToolbox (the session reports `UsingHardwareAcceleratedVideoDecoder=false`),
so AGENTS.md's "decode H.265 in software" rule can be honoured natively with no ffmpeg in the display path.

## Alternatives rejected

- **(b) fMP4/MSE over `/api/ws` or `/api/stream.mp4`.** Feasible, but needs an fMP4 parser plus go2rtc's MSE buffering,
  and gains nothing: the RTP path has the same codecs, fewer bytes of framing and no segmenter latency. Keep as the
  fallback if RTSP ever proves awkward (for example through a future authenticated proxy).
- **(c) HLS / LL-HLS with AVPlayer.** go2rtc's HLS is segment-based (seconds of latency), and 16 AVPlayers are heavy. Not tried: rejected on design.
- **(d) WebRTC via a native library.** Big dependency (libwebrtc or similar) for no benefit on a LAN where TCP RTP is
  already sub-frame; also the web app's WebRTC is the stack the Mac app is meant to leave. Not tried.
- Decoding with `AVPlayer`/`AVAssetReader`: no low-latency control. Not tried.

## Measurements (rig, 60 s window after a 5 s warm-up, one Mac, all processes local)

Each tile is its own RTSP session to the app's go2rtc (`t1_sub` = 960x480 H.264, `t1_main` = 1920x1080 H.265, which
chain to the fake camera's go2rtc). 16-tile runs show 16 subscriptions of the same stream. CPU is `ps %cpu`
averaged over 2-3 s samples (100% = one core). **Software decode runs in `VTDecoderXPCService`, not in the app
process**, so the app column alone understates it: always read "VT XPC" with it. Idle% is system-wide `top`.

| run | decoder | src fps (rx) | fps min..max | dropped | errors | lostRTP | pipe p50/p95/max ms | app CPU% | app RSS MB | go2rtc(app) CPU% | go2rtc(fake) CPU% | VT XPC CPU% | idle% |
| h264x16-vthw | hardware | 25.0 | 25.0..25.0 | 0 | 0 | 0 | 1.44/1.85/3.4 | 10.4 | 97 | 0.3 | 0.1 | 5.1 | 0.1 |
| h264x16-layer | n/a | 25.0 | 25.0..25.0 | 0 | 0 | 0 | 0.03/0.17/1.2 | 11.2 | 90 | 0.6 | 0.1 | 8.6 | 58.7 |
| h264x16-vtsw | software | 25.0 | 25.0..25.0 | 0 | 0 | 0 | 1.14/3.87/8.2 | 16.5 | 86 | 0.7 | 0.2 | 45.2 | 60.2 |
| h265x16-vthw | hardware | 25.0 | 25.0..25.0 | 0 | 0 | 0 | 3.16/5.34/7.1 | 10.7 | 113 | 1.0 | 0.4 | 7.7 | 54.3 |
| h265x16-vtsw | software | 25.0 | 25.0..25.0 | 0 | 0 | 0 | 7.37/15.22/43.0 | 12.8 | 98 | 1.0 | 0.4 | 166.9 | 30.1 |
| h265x16-layer | n/a | 25.0 | 25.0..25.0 | 0 | 0 | 0 | 0.02/0.07/0.3 | 11.0 | 89 | 1.1 | 0.4 | 9.8 | 46.1 |
| h265x1-vthw | hardware | 25.0 | 25.0..25.0 | 0 | 0 | 0 | 1.09/1.29/4.7 | 1.0 | 90 | 0.1 | 0.3 | 3.5 | 60.8 |
| h265x1-vtsw | software | 25.0 | 25.0..25.0 | 0 | 0 | 0 | 1.64/2.21/4.6 | 1.1 | 85 | 0.1 | 0.3 | 10.4 | 58.5 |
| h265x1-layer | n/a | 25.0 | 25.0..25.0 | 0 | 0 | 0 | 0.04/0.06/0.1 | 1.3 | 84 | 0.1 | 0.4 | 2.9 | 51.2 |

All runs: every tile delivered every frame (fps min = max = source fps), 0 dropped, 0 decode errors, 0 lost RTP packets.
Per-tile numbers are in the JSON files; they are identical across tiles to the first decimal.

Notes on reading the table:

- **Source fps is the rig's, not ours.** The fake camera is a go2rtc `ffmpeg:virtual` encoder that is not paced: it ran
  25 fps in the final pass, but 25 (H.264) and 16-21 (H.265, encoder-bound) in an earlier pass of the same matrix
  (H.265 x16: 18.0 hw / 16.3 sw fps with no drops, so the decoder kept up with what it was given). The configured
  12/15 fps are not honoured by the virtual source. Pass criterion "at least 20 fps or the source fps" is met either way.
- **Pipeline latency** = last RTP packet of the frame received -> sample enqueued on the display layer (decode included).
  `layer` mode shows ~0.03 ms because it only enqueues (decode happens inside the layer afterwards, unmeasured).
- **Glass-to-glass is not measured.** The rig has no wall-clock overlay (testsrc draws a frame counter) and no
  absolute source clock, so the true end-to-end figure is unknown. What is known: network + depacketize + decode +
  enqueue is 1-7 ms median, 15 ms p95 worst case (16x 1080p software), and the display adds up to one refresh
  (8-16 ms). go2rtc's own relay adds no buffering for RTSP. The source-side encoder delay of the rig is outside this spike.
  Arrival jitter vs the RTP clock was 5-6 ms p50, 12-29 ms p95 for H.264 (stored in the JSON); it is meaningless for H.265 in the first pass because that source ran
  slower than its RTP clock.
- The first row's idle% (0.1) is a measurement artefact: another process was busy on the Mac during that pass (the same
  config measured 54-60% idle later).
- Comparison with Chrome's web grid was not done (optional).

## H.265: hardware vs software

- Hardware (`vt-hw` and `layer`): 16x 1080p at 25 fps has a pipeline time of about 3 ms, app 11% CPU, VT XPC 8%.
- Software (`vt-sw`): works, no drops, no errors. 16x 1080p H.265 costs **~167% CPU in VTDecoderXPCService** (about 1.7
  cores) and idle fell to 30%; pipeline p95 15 ms, max 43 ms. A single 1080p tile costs ~10%. H.264 SW at 16x 960x480 is 45%.
- This rig's H.265 is clean libx265 output, so it cannot reproduce the stall AGENTS.md records for the real DVR's
  stream under hardware decode (errors until the next keyframe). The design handles both: the decode mode is a
  per-tile parameter, so the app can default H.265 to `vt-sw` (as the web stack does) and offer hardware as a setting. If the
  hardware session returns a decode error, the tile already drops and waits for the next keyframe (`haveKey=false`), which
  would be the hook for an automatic hardware-to-software fallback. **This must be validated against the real DVR by the user**
  (not run here).
- Recommendation: main-stream H.265 in the grid is cheap in hardware; use software only for the one or few tiles shown
  large, or when HW errors, keeping the sub (H.264) streams for the 16-tile grid.

## Reconnect

Killed (`kill -9`) the app's go2rtc while 16 H.264 tiles were playing (the backend watchdog restarted it). Each tile
retried with backoff 0.25 s, 0.5 s, 1 s (three failed attempts each while go2rtc was down), then reconnected:
**first tile playing again 1.9 s after the kill, all 16 by 3.9 s.** Zero decode errors; measured fps over the run
dipped to 22.6-23.8 only because of the outage. A 2 s no-data watchdog covers a stalled (not closed) stream. Not tested:
killing the camera side only, sleep/wake, network change.

## Screenshots (synthetic rig footage only)

`docs/mac/spikes/img/spike1-h264-16-vthw.png`, `spike1-h265-16-vthw.png`, `spike1-h265-16-vtsw.png`, `spike1-h265-1-vthw.png`.
These are **composites of the latest decoded frame of each tile** written by the app (`--snapshot`), not window
captures: `screencapture -l` could not capture the spike window from the agent sandbox ("could not create image from
window") and a region capture picked up unrelated desktop content, so it was discarded. The grid window itself rendered
(window id logged) and the frame counters in the images prove decode output; on-screen presentation through the
`AVSampleBufferDisplayLayer` was not visually verified. Do that by hand on first run.

## Risks and open items

1. Real DVR H.265 HW-decode stall is unverified here (see above). Real recorder behaviour (keyframe interval 14-50 s) means a tile
   can wait that long for its first picture after connect, so the app should show the sub stream first (as the web UI does).
2. The depacketizer drops an access unit on a sequence gap and waits for a keyframe (TCP: none seen). Unvalidated: B-frames
   (go2rtc/Hikvision sub streams are IPPP; with B-frames `DisplayImmediately` would show frames out of order), H.265 DONL streams,
   packet-per-frame AUD/SEI handling beyond the basics, SDP without sprop sets (in-band parameter sets are handled).
3. RTSP auth: go2rtc here is open on 127.0.0.1. If the bundled go2rtc gets credentials, add Digest/Basic to `RTSPSession`.
4. Sleep/wake and display changes are not handled; tiles reconnect via the no-data watchdog but this was not tested.
5. `AVSampleBufferDisplayLayer` direct API is deprecated in macOS 15 in favour of `sampleBufferRenderer`; the spike already uses the renderer.
6. Software H.265 for many tiles needs ~1.7 cores at 16x1080p: do not default the grid to it.
7. Measurements come from one Apple Silicon Mac with a localhost rig; absolute CPU and latency figures will differ on others.
