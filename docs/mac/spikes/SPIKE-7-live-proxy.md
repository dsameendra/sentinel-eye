# Spike 7: live video through the backend's /ws proxy as fMP4

Branch `mac/spike-live-proxy`. Code: `mac/spikes/live-proxy/` (SwiftPM, macOS 26, arm64, **Swift 6 language mode**, no third-party code).
Run: `swift build -c release`, then `run.sh <label> <ws url> <src> <tiles> <layer|vt-hw|vt-sw> [seconds] [args]`; `matrix.sh` runs
everything against a running rig; `latency_ab.py` is the proxy-vs-direct arrival comparison.
Context: U-14 found go2rtc 1.9.14 cannot authenticate RTSP on loopback, so the app must not read RTSP from go2rtc.

## Decision

**Recommend A**: the app opens `ws://127.0.0.1:<port>/ws?src=<channel>_sub|_main` on the backend (the path LAN browsers use),
speaks go2rtc's MSE protocol, demuxes the fMP4 itself and decodes with `VTDecompressionSession` / the display layer.
It met the spike-1 bar on every row (25.0 fps on every tile, 0 dropped, 0 decode errors, 0 reconnects). The 16-tile grid
uses H.264 sub streams (backend cost 5-7% of a core); the proxy only gets expensive with many main H.265 tiles
(16 x 8 Mbit/s: uvicorn ~38% of a core). Keep B (go2rtc API on a Unix socket with `local_auth`) as an optimisation that
swaps only the transport: the demuxer, decoder and tiles are unchanged. B is not free: `URLSessionWebSocketTask` cannot dial
a Unix socket, so B means our own WebSocket framing over `NWConnection`, and go2rtc's Unix-listen/`local_auth` support
was not checked here.

Why A is the safer default: auth, role checks (`_ws_admit(ws, "viewer")`), the stream allowlist (`src` must be in
`desired_streams`) and the Origin check are already done by the backend, nothing new to expose, and the encrypted-recorder
`exec:` sources stay invisible to the client.

## Protocol (observed with `websockets` before any Swift was written)

1. Connect `/ws?src=t1_sub`. Send text `{"type":"mse","value":"avc1.640029,avc1.64002A,avc1.640033,hvc1.1.6.L153.B0"}`
   (the browser's list; go2rtc offers H.265 only if a `hvc1` entry is present).
2. Reply 1 (text): `{"type":"mse","value":"video/mp4; codecs=\"hvc1.1.6.L153.B0\""}` (the codec string go2rtc picked; we ignore it
   and take the config record from the init segment instead).
3. Binary message 1: `ftyp`+`moov` (674 bytes H.264, 744 bytes H.265). Then one binary message per frame: `moof`+`mdat`.
4. Rig facts: `trun` has only the data-offset flag (0x1), one sample per fragment; sizes, duration and sample flags come from `tfhd`
   defaults (tfhd flags 0x020038: default-base-is-moof, duration, size, flags). `tfdt` is version 1 (64-bit), timescale 90000,
   restarts at 0 per connection. No B-frames, no composition offsets.
5. Keyframe fragments: sample flags without the non-sync bit (0x00010000). The first fragment after connect is a keyframe.

## Parser notes (`MP4.swift`, ~190 lines)

- Rolling `BoxBuffer`: append messages, take whole boxes, **never end on a `moof`** (hold it until its `mdat` is there).
  Do not assume one box or one message per fragment.
- Format description: `CMVideoFormatDescriptionCreate` with codec type + `SampleDescriptionExtensionAtoms {"avcC"|"hvcC": record}`
  copied verbatim from the sample entry (`avc1`/`avc3`/`hvc1`/`hev1`; the child boxes start 78 bytes into the entry). No parameter-set
  parsing. NAL length size read from the record (avcC byte 4, hvcC byte 21), 4 in practice. mdat is already length-prefixed.
- Timing: PTS = `tfdt` + running sum of durations + CTS offset; sample size/flags from `trun`, else `tfhd`, else `trex`;
  `data_offset` is relative to the moof start (`default-base-is-moof`). Samples carry `DisplayImmediately` like spike 1.
  With B-frames (none from this rig or Hikvision sub streams) that flag would show frames out of order: switch to a timebase.
- `URLSessionWebSocketTask.maximumMessageSize` is set to 64 MB (default is 1 MB; a real 1080p H.265 keyframe fragment can pass that).
- **go2rtc looks one frame ahead.** Fragment k's duration is `tfdt(k+1) - tfdt(k)` (91, 3509, 3600... in the first fragments),
  so go2rtc cannot emit a frame before the next one is seen. Expect about one frame interval (40 ms at 25 fps) more than RTSP.
  This was inferred from the boxes and **not measured** (see Latency).
- Swift 6 mode compiles with warnings only: `AVSampleBufferDisplayLayer` and `NSApp` are `@MainActor` in the SDK while spike 1's
  tile creates and feeds them from background queues. In the real app create the layer on the main actor and keep
  `sampleBufferRenderer` (documented thread-safe) in a `nonisolated(unsafe)` property, as done here.

## Measurements (same rig, same procedure as spike 1: 5 s warm-up, 60 s window, one Mac, all local)

`t1_sub` = 960x480 H.264, `t1_main` = 1920x1080 H.265, both 25 fps from the rig. CPU is `ps %cpu` every ~3 s (100% = one core), by PID.
Pipeline = WS message received -> sample enqueued (decode included); spike 1 measured last RTP packet -> enqueued.
The backend ran with a scratch `SENTINEL_DATA`, no accounts (so `/ws` admits as the no-accounts admin; no app secret set).
Raw per-run output: `/private/tmp/.../spike7/out/*.json|.ps` (not committed; numbers below are the averages).

| run | decoder | fps min..max | drop/err/reconn | pipe p50/p95/max ms | app CPU% | app RSS MB | uvicorn CPU% | go2rtc(app) % | go2rtc(fake) % | VT XPC % | idle % |
|---|---|---|---|---|---|---|---|---|---|---|---|
| h264x16-vthw | hw | 25.0..25.0 | 0/0/0 | 1.53/3.10/8.7 | 29.3 | 121 | 7.0 | 1.6 | 0.4 | 32.9 | 78.0 |
| h264x16-layer | n/a | 25.0..25.0 | 0/0/0 | 0.10/0.90/9.2 | 25.6 | 94 | 6.9 | 1.6 | 0.3 | 27.3 | 74.3 |
| h264x16-vtsw | sw | 25.0..25.0 | 0/0/0 | 1.19/3.46/7.9 | 20.7 | 107 | 5.2 | 1.0 | 0.2 | 59.3 | 74.6 |
| h265x16-vthw | hw | 25.0..25.0 | 0/0/0 | 2.36/4.82/10.9 | 11.4 | 118 | 37.2 | 1.1 | 0.4 | 11.1 | 62.7 |
| h265x16-vtsw | sw | 25.0..25.0 | 0/0/0 | 4.71/10.40/74.6 | 15.1 | 118 | 39.0 | 1.2 | 0.4 | 192.4 | 44.4 |
| h265x16-layer | n/a | 25.0..25.0 | 0/0/0 | 0.07/0.27/3.1 | 14.3 | 103 | 40.3 | 1.4 | 0.4 | 9.4 | 51.5 |
| h265x1-vthw | hw | 25.0..25.0 | 0/0/0 | 1.07/1.20/2.1 | 1.0 | 84 | 2.7 | 0.0 | 0.3 | 2.4 | 68.3 |
| h265x1-vtsw | sw | 25.0..25.0 | 0/0/0 | 1.46/1.92/4.4 | 1.1 | 84 | 2.8 | 0.0 | 0.2 | 10.7 | 64.8 |
| h265x1-layer | n/a | 25.0..25.0 | 0/0/0 | 0.05/0.06/0.1 | 0.7 | 84 | 2.7 | 0.0 | 0.2 | 1.9 | 62.9 |
| *direct (no backend)* h264x16-vthw | hw | 25.0..25.0 | 0/0/0 | 1.78/3.89/8.9 | 31.1 | 92 | 0.1 | 1.3 | 0.3 | 31.7 | 72.3 |
| *direct (no backend)* h265x16-vthw | hw | 25.0..25.0 | 0/0/0 | 3.02/5.41/7.9 | 11.0 | 100 | 0.0 | 1.1 | 0.3 | 9.0 | 61.2 |

Per-tile fps was identical across tiles (min = max). The p50 column is the mean of per-tile p50s, p95/max are the worst tile.
Frame-to-frame gap on screen (worst tile): p95 45-47 ms for 25 fps H.264 and single tiles; p95 58-63 ms and max 127-196 ms for 16 x H.265
through the proxy (direct: p95 45.7, max 110), so the proxy adds some bursting at ~127 Mbit/s, but no frame was dropped.

### Side by side with spike 1 (RTSP, own depacketizer; spike 1 table, same rig and Mac)

| run | RTSP fps | fMP4/proxy fps | RTSP pipe p50/p95 ms | proxy pipe p50/p95 ms | RTSP app CPU% | proxy app CPU% | RTSP VT XPC % | proxy VT XPC % | extra process |
|---|---|---|---|---|---|---|---|---|---|
| h264x16 vt-hw | 25.0 | 25.0 | 1.44/1.85 | 1.53/3.10 | 10.4 | 29.3 | 5.1 | 32.9 | uvicorn 7.0% |
| h264x16 layer | 25.0 | 25.0 | 0.03/0.17 | 0.10/0.90 | 11.2 | 25.6 | 8.6 | 27.3 | uvicorn 6.9% |
| h264x16 vt-sw | 25.0 | 25.0 | 1.14/3.87 | 1.19/3.46 | 16.5 | 20.7 | 45.2 | 59.3 | uvicorn 5.2% |
| h265x16 vt-hw | 25.0 | 25.0 | 3.16/5.34 | 2.36/4.82 | 10.7 | 11.4 | 7.7 | 11.1 | uvicorn 37.2% |
| h265x16 vt-sw | 25.0 | 25.0 | 7.37/15.22 | 4.71/10.40 | 12.8 | 15.1 | 166.9 | 192.4 | uvicorn 39.0% |
| h265x16 layer | 25.0 | 25.0 | 0.02/0.07 | 0.07/0.27 | 11.0 | 14.3 | 9.8 | 9.4 | uvicorn 40.3% |
| h265x1 vt-hw | 25.0 | 25.0 | 1.09/1.29 | 1.07/1.20 | 1.0 | 1.0 | 3.5 | 2.4 | uvicorn 2.7% |
| h265x1 vt-sw | 25.0 | 25.0 | 1.64/2.21 | 1.46/1.92 | 1.1 | 1.1 | 10.4 | 10.7 | uvicorn 2.8% |

Reading it: fps, drops and errors are identical to RTSP. The pipeline times are not comparable one-to-one (different start event) but
are the same order. Two real differences: (1) **uvicorn costs ~37-40% of a core at 16 x 1080p H.265** (127 Mbit/s relayed
message by message through Python); the grid on sub streams costs ~7%. (2) **App CPU for the 16 H.264 tiles is ~29% vs 10%**
for RTSP. The direct run (no proxy) shows the same ~31%, so it is the fMP4 path inside the app (16 `URLSession` sockets, a `Data`
copy per fragment, a `CMBlockBuffer` copy per sample), not the proxy. It is unoptimised and still small; H.265 tiles (fewer, bigger
messages) do not show it. The extra VT XPC CPU on the H.264 rows is the same effect (the numbers move with the sampling interval;
the 16 x H.264 software row is a decode-bound row either way).

## Latency

- **Glass-to-glass was not measured** (as in spike 1): the rig has no wall-clock overlay and the source encoder's delay is outside this spike.
- **Cost of the proxy** (`latency_ab.py`: one proxied and one direct connection to go2rtc's `/api/ws` read at the same time, fragments matched
  by size sequence, 100% matched; both read in one Python event loop so a fraction of a ms is bias): proxy arrival minus direct arrival,
  idle: **H.264 sub p50 0.3 ms, p95 0.5 ms; H.265 main p50 1.0 ms, p95 1.1 ms**. While 16 H.265 tiles were running through the proxy:
  **p50 15 ms, p95 24 ms, max 30 ms** (the backend was at ~37% CPU and the Python reader added two more streams). Still less than one frame at 25 fps.
- Time to first frame after connect: single H.265 main tile 166-224 ms (proxy), direct 113 ms vs proxy 135 ms for the first fragment;
  H.264 sub ~660-680 ms (the rig's sub stream waits for a keyframe, ~1.2-1.6 s with 16 tiles connecting at once).
- Proxy vs direct first fragment: +22-46 ms (handshake through two hops).
- go2rtc's one-frame look-ahead (above) is the main extra latency of fMP4 over RTSP: one frame interval. Not measured against RTSP.

## Risks and open items

1. Only the unencrypted rig. The real recorder goes through `hikrelay` + `exec:`; nothing in the client changes, but keyframes there are 14-50 s apart,
   so first picture can take that long: show sub streams first, as the web UI does.
2. Not validated against the real DVR's H.265 (the AGENTS.md HW-decode stall). The tile modes are the same as spike 1, so the same
   software-decode default for H.265 applies and the user must validate.
3. In production the backend runs with the app secret: `/ws` then needs the `X-Sentinel-App` header and no proxy headers
   (`principal_for`). `URLRequest` can set it (`--app-header` in the spike); not exercised here (rig has no secret).
   The Origin check passes because URLSession sends no `Origin`.
4. Backend load: 16 main streams through Python is ~38% of a core and adds ~15 ms p50 / 24 ms p95 jitter. Fine for a grid on sub streams; a
   16-main-tile wall wants B or a fast path. The proxy also copies each message twice (receive, send), and one slow client can stall its own
   relay task only.
5. Reconnect: tiles retry with 0.25 -> 1 s backoff and a 2 s no-data watchdog (copied from spike 1). Kill-go2rtc and sleep/wake were **not** tested here.
6. B (Unix socket + `local_auth`) is untested: needs go2rtc Unix-listen support check and our own WebSocket client (`NWConnection`).
7. Screenshots (`docs/mac/spikes/img/spike7-*.png`) are composites of decoded frames (synthetic rig only), as in spike 1, not window captures.
8. Measurements: one Apple Silicon Mac, loopback, one pass per row; the app-CPU gap on 16 x H.264 should be re-checked after optimising the demuxer.
