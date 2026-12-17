# Playback WebSocket protocol (`/api/playback/ws`), as a native client must follow it

Source of truth: `app/server.py` (`playback_ws`, line ~941; `_ws_admit`), `app/playback_session.py`
(`PlaybackReader`, `Frame`, `public_segment`), and the web client `web/js/wcplayer.js`, `web/js/playback.js`,
`web/js/masterclock.js`. Nothing here changes the backend; the Swift spike
(`mac/spikes/playback/`) implements exactly this against a fake server (`fake_ws.py`) that speaks it.

One socket is one recorder playback session for one channel. Frame-locked multi-camera playback is N sockets
(4 at most: the recorder's hard session cap) plus one client-side master clock. The server knows nothing about
the other panes.

## 1. Connecting

```
GET ws(s)://HOST:8007/api/playback/ws?channel=<id>&start=<ISO8601 instant>&speed=<NICE speed>
```

| Param | Rule |
|---|---|
| `channel` | A configured, enabled channel `id` (e.g. `ch1`), not the recorder's channel number. |
| `start` | ISO 8601 instant with a zone (`2026-10-21T09:15:00.250Z`; fractional seconds fine, max 64 chars). A naive time is taken as UTC. Anything else: accept, then close 1008 "Invalid start time". |
| `speed` | One of `0.125 0.25 0.5 1 2 4 8 16` (strings). Else close 1008 "Invalid speed". It is the *feed* speed, not the display speed (see 5). A request above 1 is "adaptive": the server takes the fastest of `1..speed` the recorder budget allows right now. The granted value comes back in `playing.scale`. |

Authentication and admission (`_ws_admit`), in this order:

- Auth disabled on the server: everyone is admin. Otherwise the session cookie `se_session` is read from the
  upgrade request (a native client signs in over HTTP, `POST /api/auth/...`, keeps the cookie in its cookie
  storage, and URLSession sends it on the upgrade automatically), else a LAN "bypass" role by source address,
  else anonymous.
- Role needed: `viewer` if `start` is between 120 s ago and 30 s in the future ("replay window", the live view's instant
  replay; `-30 <= age <= 120` in `_within_replay_window`),
  otherwise `operator`. Anonymous: accept then close **4401**. Not allowed (or a "limited" session): accept then
  close **4403**.
- If an `Origin` header is present its host must equal `Host`, else close **1008** before accept. URLSession sends
  no `Origin` for a `URLRequest` that does not set one, which is what a native client wants. Do not set one.
- Unknown/disabled channel: close **4404** *before* accept. Recorder locked out (`recorder_guard`): accept, send
  `{"type":"error",...}`, close. Calibration or time zone not known yet: close **4409** *before* accept.

Awkward for a native client: a close before `accept` is an HTTP 403 to the upgrade, not a WebSocket close frame,
so URLSession reports a failed handshake (`task.closeCode == .invalid`, `task.response.statusCode == 403`) and the
close code is lost. The web client has the same problem and treats "1006 and nothing received yet" as "retry in 2 s,
up to 30 times" (that covers 4409 right after server start). The native client must do the same: *no segment
received yet and no close code => retry*; 4404 is indistinguishable from 4409 there, so a permanently unknown
channel retries for a minute and then shows an error. 4401/4403 do arrive as real close codes (they are sent after
accept).

The maximum message size matters: a 1080p keyframe is 40-250 KB. URLSession's default `maximumMessageSize` is 1 MiB;
the spike sets 64 MiB. Compression: none negotiated.

## 2. Client -> server (JSON text only)

| Message | Effect | Gate |
|---|---|---|
| `{"type":"seek","t":"<ISO>","scale":"<speed>"}` | Re-issue PLAY at `t` on the same session (new segment, see 3). A missing/invalid `scale` keeps the current speed. An invalid `t` is ignored. Clears a hold. | operator+, or `t` within the replay window |
| `{"type":"speed","scale":"<speed>"}` | Change the feed speed in place: carries on from the next frame (RTSP `PLAY npt=now-`). Acknowledged with a `feed` message. | **operator+ only; silently ignored for viewers** |
| `{"type":"hold"}` | Back-pressure: PAUSE the recorder's feed (kept alive). Never moves time, so any role. Acknowledged with a `feed` message when applied. | any |
| `{"type":"resume"}` | Resume a held feed where it stopped (`PLAY npt=now-`). Acknowledged with a `feed` message. | any |

Anything else, non-JSON, or non-object JSON is ignored silently. There are no pings from the app layer (WebSocket
ping/pong is the library's). Closing the socket tears down the recorder session; do it as soon as a pane is
discarded or the app is backgrounded, because the recorder allows only 4 sessions in total and a stalled client
holds one until the 15 s idle timeout.

The web player never uses in-session `seek` for review: every seek that needs new footage opens a **fresh socket**
(`WCPlayer.connect`), which makes "which frames belong to which position" trivial. `seek` is only used by instant
replay. Recommendation for native: do the same (new socket per seek), and use `seek` only if a seek must not
give up a recorder session slot (see risks).

## 3. Server -> client

### 3.1 JSON text

```
{"type":"playing", "codec":"hevc"|"h264", "time_source":"calibration"|"anchor", "approx":bool,
 "display_from":<epoch s>, "first_utc":<epoch s>, "bound_s":<s>, "scale":"<granted feed speed>"}   // once, before the first frame
{"type":"segment", ...same fields without "scale"}                                                  // before the first frame after each in-session seek
{"type":"feed", "scale":"<speed>", "hold":bool [, "refused":"<speed>"|"hold"]}
{"type":"queued", "busy":<n>, "limit":<n>}                                                           // waiting for one of the 4 recorder slots (max 25 s)
{"type":"error", "message":"..."}                                                                    // fatal for this socket; the server then closes it
```

- `display_from` = the requested instant. The session starts at the keyframe **before** it (14-50 s earlier on
  this recorder), so frames from there to `display_from` are the **pre-roll**: truthfully labelled with their
  recorded time, needed to decode, not to be shown as the answer to the seek. **There is no per-frame `pre` bit on
  the wire**: the client derives it as `t < display_from` (the server's `Frame.pre` is never sent).
- `first_utc`: the recorded time of the first frame. Labels are good to about a second (calibration scatter), so
  `first_utc` can be slightly after the requested time; the master clock rule `shownIndex` (a first frame up to
  `GAP_S` = 2 s after T is shown rather than nothing) exists for this.
- `approx`/`time_source: "anchor"`: no trustworthy calibration for that time; labels are relative-accurate and
  anchored to the request. Show an "approximate time" marker.
- `scale` in `playing` is the speed the session actually got (adaptive requests may be granted less).
- `feed` acks: sent after a `speed`/`hold`/`resume` is applied. `refused:"<speed>"` = the recorder's budget (a sum of
  16 "real-time streams" across all open sessions, shared with exports and live) would not allow it; `scale` is
  then the speed still in force. `refused:"hold"` = the recorder would not PAUSE; the feed carries on. A resume that
  was auto-held (the server paused a client that stopped reading for 5 s) is not acknowledged. The web client
  suppresses re-asking for a refused speed for 10 s.
- `queued` is sent at most once, at the start, when no slot is free; `playing` follows when one frees.
- `error` examples: recorder lockout message; "all playback sessions in use"; the bandwidth refusal.
- A normal end (footage exhausted, session closed by the recorder): the socket closes with 1000 and no message.
  The client treats a close after a segment as "feed ended" and reopens at T when T nears the end of what it has
  (at most once per 5 s per pane).

### 3.2 Binary frame (one per access unit)

```
byte 0       1 = keyframe, 0 = delta
bytes 1..8   recorded time, UTC epoch seconds, IEEE-754 float64, BIG-endian
bytes 9..    one access unit, Annex-B (start codes included), H.264 or H.265
```

- Decode order == display order (the recorder sends no B-frames); labels are strictly increasing within a segment
  except after a recorder restart from a keyframe (a frame whose label is not newer than one already received:
  decode it, never show it as new). The native client must keep the "`shown` only if `t > newest + 1 µs`" rule from
  `wcplayer.js` (`onMessage`).
- Parameter sets (SPS/PPS, or VPS/SPS/PPS) are in-band on keyframes. A decoder session must be built from them
  (AVCC/HVCC conversion for VideoToolbox: strip start codes, 4-byte big-endian lengths, parameter sets go to the
  format description, AUDs dropped). A keyframe with different parameter sets means a new decoder session.
- A JSON note is always sent on the same ordered socket *before* the first frame of its segment, so a
  `segment` message is a reliable "everything before this was the old position" marker.
- Labels are 90 kHz RTP times mapped through the timebase (`timebase.choose_label`), so they jitter by about a
  frame per cycle in places but never go backwards within a segment; a pane at 15 fps and one at 12 fps do not
  share frame instants.

## 4. Flow control and back-pressure

The server never drops a frame: `reader.q` (200 items) is bounded and `_put` blocks the RTSP reader. A consumer
that stops *reading the socket* for 5 s gets the recorder feed PAUSEd for it (auto-hold) and resumed when the
queue is half drained. So a native client must

1. keep a receive loop running at all times (URLSession: re-arm `receive` immediately; do not do decode work
   inline),
2. buffer received frames **encoded** (about 5 KB per delta, 40 KB per keyframe at 1080p15; the web player keeps
   up to 48 MB per pane, 60 s behind T), and decode only a few frames ahead of T,
3. regulate the feed with `hold` / `resume` / `speed` from how much *playing time* is buffered ahead of T
   (`feedPlan` in `masterclock.js`): boost to the fastest the budget allows below 4 s ahead, steady 2x the playing
   speed above 8 s, `hold` above 14 s, `resume` below 9 s (hysteresis), `hold` whenever > 48 MB are held. The
   recorder's budget per pane is `maxSpeedFor(panes)`: 16 / panes, snapped down to a NICE speed (4 panes -> 4x,
   2 -> 8x, 1 -> 16x).

Delivery is bursty: 0.5x-1.5x of the requested speed in swings of seconds (tools/NOTES.md), several-second
near-stalls after a speed change, and the pre-roll arrives at the *feed* speed (a 50 s pre-roll takes 50 s at 1x,
12 s at 4x). This is why strict sync exists: the master clock waits for the slowest pane.

## 5. Display speed is not feed speed

The WebSocket only knows the *feed* speed. Display speed lives in the client's master clock
(`T(now) = T0 + (now - t0) * speed`). The pane picks the frame `newest <= T`; slow-motion and pause are free (no
server traffic), the feed just has to stay ahead of T. Speeds offered by the web UI: `0.125 0.25 0.5 1 2 4 8 16`,
greyed out above `maxSpeedFor(panes)`. Pausing keeps all sessions open (the feed is held by back-pressure) so
resume and frame stepping need no recorder round trip. Stepping back past the buffered minute reopens a session.

## 6. Master-clock semantics the client must reproduce (from `masterclock.js` / `playback.js`)

- Clock: playing and not waiting => `T = T0 + dt * speed`; otherwise frozen. `seek/play/pause/setSpeed/setWaiting`
  rebase first, so none of them moves T by itself.
- Pane frame: newest received frame with `t <= T + 2 ms` (`EPS`); if none, the first frame when it is <= `T + 2 s`
  (`shownIndex`).
- Pane status for T: `off`, `connecting`, `gap` (first frame > T + 2 s, or the next frame > T + 2 s while the
  current is > 2 s old), `starved` (feed has not reached T), `decoding` (frame arrived, not decoded), `ok`.
- Strict sync: clock waits while any pane is `connecting|starved|decoding`; once waiting it restarts only when every
  `ok` pane has >= 1 s of playing time buffered. When every live pane is in a `gap`, jump to the earliest next
  footage.
- Seek: set clock to T (keep play/pause), open a fresh session for every pane that does not already cover
  `T..T+1` in its buffer (with `speed` = the budget maximum so the pre-roll is quick). Each pane decodes through the
  pre-roll without showing it past T. A paused seek lands on each pane's frame `<= T` (exactly the requested
  frame once all are `ok`).
- On `segment/playing` with `display_from < seekTarget - 1` and `< T` (the recorder could not serve the instant: the
  newest 1-2 minutes are not playable and the server backs off to what it will serve), move the clock back to
  `display_from`.
- Frame step: pause; focus pane's previous/next *received* frame time becomes T (next frame may need to wait up
  to 3 s for delivery; back beyond the buffer reopens a session just before).

## 7. Things that are awkward for a native client

1. Close-before-accept (4404/4409) is a bare HTTP 403 for URLSession: no close code (see 1).
2. `speed` messages are silently ignored for viewers; a viewer's feed stays at the speed it connected with, so
   `maxSpeed` for a viewer pane is 1 and a viewer cannot catch up through a long pre-roll. Roles are only visible
   from the account, not from the socket.
3. Pre-roll has no wire flag (derive from `display_from`), and `display_from` can be moved by the server.
4. In-session `seek` has no sequence number, only the ordered `segment` marker; the web client avoids it.
5. Hold/resume acks are inconsistent: a hold is acked when applied, a resume only when the server itself did not
   auto-hold, and a refused speed leaves `feed.scale` unchanged. A client must treat acks as hints, never block on
   them.
6. The recorder budget is global (16 streams), so seeking four panes at once can transiently exceed it while the
   old sockets are still closing; the adaptive `speed` param exists for exactly that and the granted speed
   comes back in `playing.scale`.
7. Labels are floats of epoch seconds with +-10 ms-level jitter and calibration scatter; frame equality must use a
   tolerance (`EPS` 2 ms for selection, 0.1 ms for "the same decoded frame").
8. Keyframes are 14-50 s apart per channel and not aligned across channels, so after a seek the panes become ready
   at different times and "ready" is the slowest decoder's pre-roll, not the network.
