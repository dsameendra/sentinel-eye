# Sentinel Eye — Specification

Status: **DRAFT for approval, round 2** (playback/review, sections 1–14) · Author: Claude · Date: 2026-09-22.
Round 1 decisions (recorded here): no local video recorder — the DVR is the only video store; milestone order
accepted; multi-operator accounts approved; ML/AI dependencies approved; DVR-config and export are "give me
recommended + possible options" (done in sections 6 and 10); browser floor accepted; the `smartSearch` spike
is approved. Section 11 lists what is still open.

Section 7.8 (the AI frame enhancer, tier L2) was a separate document until this merge; its own status was
**build-as-written, implemented same session · Date: 2026-09-22**. It extends the live-adjust filter chain
(tier L0, section 7 and `web/js/enhance.js`'s own header comment) that section 5 item 13 and section 13's
M5/M6 rows describe.

---

## 1. Goals

Let an operator find and review the footage that matters — quickly — from a DS-7208HQHI-K1 (8 analog channels,
encrypted streams, no AcuSense), and export a verifiable clip, all through Sentinel Eye, with no plugin and no
manual DVR menus. The same building blocks improve the live view.

Non-goals: PTZ, audio, two-way talk, cloud sync, mobile apps, editing/re-encoding footage, a second video archive
(the DVR is the one archive — see section 2).

---

## 2. What your DVR actually gives us (measured, not assumed)

Everything below was measured on your DVR with read-only requests, most of it twice, on 2026-09-22.

### 2.1 Recordings

| Fact | Evidence | Consequence |
|---|---|---|
| **Only the main (HD) streams are recorded** (tracks 101…801). Sub-stream tracks 102…802 exist but are disabled. | `record/tracks`; playing `tracks/102` → `400 Bad Request` | **All playback is HD.** There is no recorded SD to fall back to — this matters for how many channels can play at once (2.2). |
| Recording is **continuous 24/7** (`CMR`, schedule type "timing"). No motion-tagged recording. | schedule blocks; search returns only `timing` | The DVR's *recordings* carry no motion metadata by themselves — events come from its **logs** (2.3), a separate system. |
| ~**43 days** of history: **2026-08-10 19:02 → now**, confirmed by querying every month (July: none, August: 10–31, September: 1–22) and the earliest search result. Disk (1 TB) is **full and looping** (0 free, `quota` mode) ⇒ intake ≈ **22 GB/day**. | `dailyDistribution` × 3 months; `search`; `Storage` | The oldest day disappears every day, at roughly the same rate a new day is added. Anything you want to keep past ~43 days has to be exported (section 10) before it rolls off. |
| Search returns **merged spans**, not files (e.g. one span 00:00:00 → 10:57:49). Gaps between spans are real recording holes (power loss, disk swap, etc). | `ContentMgmt/search` | The timeline's "coverage" lane is exact and cheap to draw — a handful of rows per day, not per second. |
| Main streams are **H.265, 1080p (ch 1,3,5,6,7,8) / 720p (ch 2,4), 15 fps**. | probe | Same codec/decrypt path the live view already uses. |

### 2.2 Playback (RTSP) — the number that shapes this whole spec

| Fact | Evidence | Consequence |
|---|---|---|
| Playback is `rtsp://…/Streaming/tracks/<ch>01?starttime=…&endtime=…`, `PLAY` with `Range: clock=…`. Same **AES-128 encryption**, same key — our relay decrypts it unchanged. | decoded a recorded frame end-to-end | No new crypto work. |
| **Hard cap: 4 simultaneous playback sessions.** The 5th request gets `453 Not Enough Bandwidth`, every time, regardless of channel mix. | ladders of 4/5/6/8/12/16 sessions, always exactly 4 succeed | **This is the ceiling for the whole feature**, not a queuing detail: without local recording, **at most 4 channels can play back at once, and every one is HD.** A "16-camera synchronized playback" wall is not physically possible against this DVR. See section 4 for what we build instead. |
| The 4-session cap is **playback-only** — confirmed separately with zero live sessions running (still 4), and with 4 playback sessions held open, all 8 live sessions still connected fine. | isolated re-tests | Watching live video never competes with reviewing recordings; the two use different budgets. |
| Seek inside a session is fast: first frame in **70–100 ms**. `PAUSE`/resume work. | seek test | Scrubbing is smooth for however many channels you have open (≤4). |
| Speed via `Scale:` **⅛×, ¼×, ½×, 1×, 2×, 4×, 8×, 16×** work. **32×/64× → 453 Not Enough Bandwidth.** **Reverse (`Scale: -1`) → 400 Bad Request.** | scale sweep | Reverse play and ≥32× speed do not exist on the wire; we build both ourselves on top of the forward feed (section 5.4–5.5). |
| Playback starts at the **previous keyframe** before the time you asked for. First measured as 2–9 s early (2026-09); re-measured 2026-11-15 against the on-screen clock: **4.8–13.3 s early in 6 runs** (ch 1 and 5, footage from 10 min to 10 days old), 19.1 s once — and the keyframe interval is now **14–20 s on ch 1/4 and 50 s on ch 2** (playback at 8×/16×, keyframe-to-keyframe), so a session can start up to ~a minute early. | first run: requested 20:40:00, on-screen clocks read 20:39:58 / :57 / :49 / :56 across 4 channels; second: `tools/measure_playback_time.py` | Frames before the request are kept (decoding needs them) and labelled with their true recorded time (2.4); the player shows them leading up to the request rather than a blank pane (at 1× that could be ~50 s), and a paused seek stops on the requested frame. Exports start at that keyframe and say so. |

### 2.3 Events

| Source | What it contains | Notes |
|---|---|---|
| **Alarm log** (`ContentMgmt/logSearch`) | `motionStart/Stop/<ch>`, `lineDetectionStart/Stop/<ch>`, `hideStart/Stop/<ch>` (camera covered/tampered) | Real, per-channel, timestamped. Example: Sep 21 → 755 entries (motion on ch 1,2,3,7; line-crossing on ch 4 ×156; tamper on ch 1/4). **Hard cap: 2,000 entries per query** (a 10-day query silently returned only Sep 1–5) → we must query per day, and split by hour on any day that hits the cap. |
| **Exception log** | `videoLost/<ch>` (explains recording gaps — e.g. all channels lost video 2026-09-17 14:50:53), `illlegealAccess` (failed logins) | Used to label gaps in the coverage lane with a reason instead of leaving them blank. |
| **Live event stream** (`Event/notification/alertStream`) | Same event types, pushed live, heartbeat ~9 s | Captures events from the moment Sentinel Eye is running, in real time — no polling needed for "now". |
| **Analytics capability** | Line-crossing + intrusion ("field") **supported but disabled** on most channels; face detection is *advertised* in capabilities but returns `403 notSupport` when actually queried — it does not work on this hardware. Motion is enabled per-channel already. | No object attributes, no human/vehicle classification, no face recognition, no plates from the DVR, ever. That is entirely our own AI (section 4.3). |
| **Line-crossing/intrusion is a single shared hardware resource for the whole DVR, not per-channel.** Tried to enable it on a second channel (ch 1) while it was already on for ch 4: rejected (`humanEnginesNoResource`). Freed ch 4, ch 1 then enabled fine; with ch 1 on, a third channel (ch 3) was rejected the same way. **Only one channel, system-wide, can run this analytic at a time.** All test changes were reverted; the DVR was left exactly as found (ch 4 only, verified byte-for-byte against a backup taken first). | Direct ISAPI test (enable/disable sequence on ch 1/3/4, each checked against a saved backup) | Section 6's original three-option menu assumed several channels could each get line-crossing — that assumption was wrong. Section 6 is corrected below to reflect the real, single-channel constraint. |
| **DVR "smart search"** | `isSupportSmartSearch=true`; the endpoint exists (`400 badXmlFormat`, not `404`) but the request schema is undocumented | **Spike run, inconclusive — schema not recovered.** `/ISAPI/ContentMgmt/smartSearch` confirmed distinct from a 404 (also confirmed via the capability doc: `isSupportSmartSearch`/`isSupportSmartSearchRecordByUTC`/`isSupportSmartSearchPictureByUTC` all `true`). Tried, over the ~1h budget: the known-good `CMSearchDescription` schema used successfully elsewhere (`ContentMgmt/search`, `logSearch`) as-is and extended with a `metadataList`/`metadataDescriptor` (VMD) block and a `MotionSearchDescription` region block; a `SmartSearchDescription` root with `trackIDList`/region-grid and a minimal no-region form; `channelID` in place of `trackList`; and `?format=json` bodies mirroring each shape (JSON *is* accepted as a request format by this firmware — confirmed by a distinct, more specific error appearing only there — but every JSON body shape still failed identically, suggesting the JSON path independently validates structure before even reading content). Every attempt returned the same generic `badXmlContent`/`badXmlFormat`, with no field-level hint distinguishing a close guess from a wrong one. **Conclusion: not solvable by black-box guessing** — it needs Hikvision's own ISAPI reference for this endpoint (not public), which this project doesn't have access to. **Decision: abandoned, falling back to section 6.3's background scan job** (decode + our own detector through the existing 4-session queue) for pre-AI-index history search, as the spec always planned as the fallback either way. Worth revisiting only if a copy of the vendor's private ISAPI doc turns up. |

### 2.4 Timing — the foundation of any synchronised playback

* The DVR's `…Z` timestamps are **DVR local time (UTC+5:30, no DST) mislabelled as Z**. We store UTC internally and convert only at the edges (display, DVR requests).
* Playback carries no RTCP clock, but **RTP timestamps behave as one shared 90 kHz clock across channels and sessions.** Verified at **two moments 13.7 hours apart** (crossing the 32-bit counter's ~13.25 h wrap once), cross-checked against each channel's burned-in clock: offsets matched to within about a frame every time. Not yet proven over days or across a DVR reboot — the calibration is re-checked continuously in M0 and any jump is flagged, never silently absorbed.
* One calibration constant converts an RTP timestamp to an absolute time, accurate to about one frame (67 ms). That is the basis for frame-locked multi-camera playback.
* **Update — measured and fixed (2026-11-15, `tools/measure_playback_time.py`).** The one-frame accuracy held only
  near the calibration's own measurement, and the player's time for older footage could be hours off. Measured
  against the recorder's on-screen clock, with the calibration history the app had stored since 2026-09-26:
  * **Recordings keep the RTP timestamps they were recorded with.** Footage from 2026-10-15 converts to within
    ±1 s of its on-screen clock using calibrations measured 2026-10-14 to 10-16, and is off by days using today's.
  * **The RTP base resets for the whole recorder at once** every so often (probably on reboots). Every channel
    jumps together — `a_const` mod the 32-bit wrap period went 10916 → 1058 → 29377 → 39865 → 3976 → 45607 →
    14089 → 6489 s over seven weeks. Between resets it drifts about 0.4 s/day, and single measurements scatter
    about ±1 s (not one frame). Picking the calibration *nearest in time* (the previous behaviour) crosses a reset
    whenever one lies between the footage and the measurement — footage from 2026-11-05 came out 4.1 h (−14909 s)
    early with the 11-14 calibration. That was the "1–2 hours off, varying by day" symptom.
  * **The label used to hide it:** every segment's first frame was stamped with the requested time, so the
    on-screen clock, multi-camera sync and an export's time range were all wrong by the keyframe pre-roll (above:
    up to ~a minute), however good the calibration.
  * **Asked for a time it has no recording of, the recorder silently serves the next one it has** — asked for
    10-09 (older than its oldest recording), it served 10-15, six days later, with a 200 OK.

  **What the app does now** (`timebase.choose_label`, used by playback, thumbnails and export alike): the stored
  history is split into regimes at resets (a lone disagreeing measurement is treated as a bad reading, not a
  reset). A regime's answer for the first frame is trusted only if it falls in the plausible window — from 60 s
  before the request to 3 s after — and the regime was demonstrably in force when the footage was recorded: it has
  measurements on both sides of that time, or it is the newest regime and the footage is newer than its first
  measurement. Then every frame gets its true recorded time (`time_source: calibration`, ± about 1.5 s plus
  0.4 s/day beyond the nearest measurement). Otherwise — footage in a gap between regimes, older than every
  calibration, or served from much later than asked — the first frame is labelled as the requested time and the
  segment is flagged approximate (`time_source: anchor`; the player shows "≈", the export manifest says so, and an
  anchored export of a time the coverage index says wasn't recorded is refused). Re-checked after the change: every
  calibrated first frame was within 0.7 s of the on-screen clock, including 30-day-old footage from an earlier
  regime; the 11-05 footage (no calibration in its regime) is flagged approximate.

  Since then (7.2): one master clock across panes, and every channel's calibrations pooled per round — the RTP
  clock is shared, single readings scatter ±0.5 s per channel (σ 0.35–0.98 s around their round's median, no channel
  more than 0.3 s off on average), so labelling each camera from its own rows let two cameras disagree by up to
  ~1.6 s about the same instant. Still open: footage in an uncalibrated regime stays approximate (a calibration can only be
  measured live, so a regime nobody calibrated during can't be recovered later).

### 2.5 This Mac
Apple M3 Pro, 18 GB RAM, 190 GB free. Not a constraint for a DVR-playback-only design — no large local archive is being written (section 4). Small amounts of disk (event thumbnails, exported clips you choose to keep) are the only storage this feature adds.

### 2.6 Two things that could have broken this spec, checked before writing it down

* **Is the playback engine's foundation (WebCodecs H.265 decode) actually reliable on this DVR's video?** Worth
  asking, because this codebase already found that the *browser's other* HEVC decode path (MSE, used for live
  HD viewing) stutters badly on this DVR's stream — 82 of 149 expected frames over 8 s, half the frames dropped.
  Tested directly: a real 10-second, 149-frame recorded clip from this DVR fed to `VideoDecoder` (`hvc1.1.6.L153.B0`,
  no forced hardware decoder) produced **149 outputs, zero errors, in 315 ms**. Different code path, clean result —
  the playback engine in section 7 is built on it. If a future browser/OS update regresses this, section 7.2 names
  the fallback (server-side transcode, already built for live HD).
* **Is the 4-session cap a true limit, or a bandwidth budget that a slow (1×) session could dodge?** Tested: one
  session at 16× speed plus three at 1× all ran together; a 5th session at plain 1× was still refused. **It's a
  count, not a budget** — section 7.3's plain fair-share queue is correct as written, no per-session speed weighting needed.

---

## 3. Decision recorded: no local video recorder

You don't need a second archive — the DVR's disk already holds ~43 days, and that's enough. Sentinel Eye will
**not** write a continuous copy of any stream to this Mac. Concretely, this changes the shape of several features
versus how they're usually described in CCTV software (which normally assumes an NVR with its own array):

* **All time-shifted playback comes from the DVR**, through the 4-session budget in 2.2. That budget is shared by
  every consumer at once: an operator scrubbing a camera, a second operator reviewing another one, a background
  search scan reading history, and a batch export job. Sentinel Eye queues fairly across all of them and always
  tells you what's queued and why — it never silently fails with the DVR's raw "not enough bandwidth" message.
* **Multi-channel synchronized playback tops out at 4 cameras**, always HD (2.1). Not a Sentinel Eye limit — a
  DVR limit. This directly changes feature 2's original ask ("up to 16+"); see 4.1's alternative for wall-scale review.
* **Search over history that predates our own AI index** relies on the DVR's alarm log (motion/line-crossing/tamper
  — channel-dependent, section 2.3) or a background re-scan through the 4-session queue (section 6.3) — it does
  not get the richer categories (vehicle vs. person, colour, plates) unless that footage is re-scanned by our AI,
  which itself needs a playback session per channel being scanned.
* **Nothing about the live view changes.** Live viewing uses its own 8 sessions (already proven independent of the
  playback cap), so the live grid, instant replay and live AI indexing (4.2–4.3) are unaffected by all of the above.

---

## 4. What we build instead

### 4.1 Multi-camera review, within the 4-session ceiling
* The group player supports **up to 4 frame-locked panes** at once (section 5.2) — this is the real ceiling, stated
  plainly rather than implied. Opening a 5th pane pauses the least-recently-active one and shows why (with a
  one-click swap), rather than erroring.
* For scanning *more* than 4 channels' worth of history, the practical pattern is **sequential review**: open 4,
  step through, swap in the next 4 — the UI supports a "channel queue" so this is a few clicks, not manual bookkeeping.
* If this turns out to be too limiting in practice, the fix is a small NVR/recorder box or upgraded DVR firmware —
  outside this spec, but worth knowing the ceiling is a hardware fact, not a software one.

### 4.2 Live-forward AI index (no video storage, events only)
The 8 live sessions are already open for the grid. While a channel is live, we can run our own detectors on that
feed **without recording video** — and persist only what a search needs: a `(time, kind, channel, region, attrs,
confidence)` row plus a small JPEG crop (kilobytes, not video). This means:
* **From the moment a channel's AI index is turned on, forward, region/attribute/object search is instant** (section 6) —
  no DVR session needed, because nothing has to be re-decoded.
* **Before that moment**, only the DVR's own alarm log (motion/line-crossing/tamper, section 2.3) is searchable instantly; anything richer requires an on-demand background scan through the DVR (section 6.3), bounded by the same 4-session budget.
* Per-channel opt-in (CPU cost, section 8), default **off** until you choose which channels matter (section 11.2).

### 4.3 Instant replay ring (RAM only, not a recorder)
A small **in-memory** ring buffer (default 2 minutes) per *live* channel, built from the same 8 live sessions —
nothing is written to disk, and it holds only the last couple of minutes. This is what powers "jump back 10 s"
on a live tile (section 9.2). At the measured SD bitrates (section 2.6-equivalent: ≈195 KB/s for all 8 channels
combined), 2 minutes × 8 channels of **compressed** frames is on the order of **40 MB total**, not written to
disk and discarded on restart. This is a live-view convenience, separate from the "no archive on this Mac"
decision (section 3) — but it is still something on this machine holding recent video in memory, so it's called
out explicitly here rather than left implicit; turn it off per channel if you'd rather not.

---

## 5. Feature assessment (every requested item, updated for "DVR-only")

Legend: ✅ works as asked · 🟡 works with a stated limit · 🔬 needs the approved spike · ❌ not possible as worded (alternative given)

| # | Requested feature | Verdict | Approach |
|---|---|---|---|
| 1 | Multi-scale adaptive timeline, 24 h ↔ 1 s, wheel/gesture zoom | ✅ | Canvas timeline over a pre-aggregated summary; anchored zoom reusing the existing zoom controller. |
| 2 | Synchronised multi-channel playback, "16+" | 🟡 **hard ceiling: 4** | Frame-locked, HD, from the DVR — 4 is the DVR's own limit (section 2.2), not a design choice. Sequential "channel queue" review covers more cameras across time (4.1). Your DVR has 8 channels total; 16 is unreachable on this hardware regardless. |
| 3 | Instant asynchronous review (detach a pane, grid keeps monitoring) | ✅ | Per-pane clock; a pane switches live↔playback independently of its neighbours. |
| 4 | Empty-footage skipping | 🟡 | Instant and precise once a channel's AI index exists (4.2). Before that, only as precise as the DVR's alarm log — which only exists for channels with motion/line-crossing *enabled on the DVR* (today: motion ch 1,2,3,7; line-crossing ch 4). The UI always labels which case applies to the footage you're viewing. |
| 5 | Speed 2×–64× and ½×–⅛× | 🟡 | ⅛×…16× native from the DVR. 32×/64× and reverse speeds are built by us on the decoded feed (5.4); DVR itself refuses ≥32× and reverse outright. |
| 6 | Strict frame-by-frame, forward **and backward** | ✅ | Forward = next decoded frame. Backward = decode the preceding GOP (14–50 s on this recorder, 2.2) into memory and step through it — the DVR has no reverse primitive, so this is entirely client-side. |
| 7 | Instant rewind macros (−5/−10/−30 s, custom) | ✅ | Hotkeys + configurable buttons; DVR seek is 70–100 ms. |
| 8 | Draw a box → find clips with change there | 🟡 | **Instant** for anything after a channel's AI index existed (4.2 — a bitmask over a 16×9 motion grid). **Older history:** background scan job through the DVR (≤4 sessions, ≤16× speed) — a progress bar, not instant, and it competes with any live review for the same 4 sessions. The `smartSearch` spike (2.3) may remove this limitation entirely if it works. |
| 9 | Attribute/category search (human/vehicle/two-wheeler/colour/backpack) | 🟡 | Our own AI, only on footage that passed through the live index (4.2) or was explicitly re-scanned. Attribute reliability (backpack, body type) is lower at SD/night than object class. |
| 10 | VCA violation indexing (line-crossing, loitering, counter-flow) | 🟡 | **Line-crossing, intrusion, tamper, motion, video-loss:** DVR's own log — but only where *enabled on the DVR itself* (section 6, recommendations given). **Loitering, counter-flow:** our own AI on tracked objects (needs a tracker; live-forward only, same as feature 9). |
| 11 | Event colour coding | ✅ | Fixed, colour-blind-safe palette (section 5.1). |
| 12 | Digital zoom during playback + enhancement | ✅ | Zoom/pan is already built and shared; enhancement in section 7. |
| 13 | On-the-fly gamma/sharpen/contrast, haze/shadow clean-up | ✅ | WebGL shader chain on the playing frame (tier L0, section 7 and `web/js/enhance.js`'s own header comment). Extended well beyond the original 5: edge-aware sharpen, noise reduction, a fast dehaze approximation, CLAHE-inspired local contrast, chromatic-aberration correction, digital WDR (highlight-rolloff tone mapping), single-scale Retinex illumination correction, temporal-median rain/snow-streak reduction, and auto white balance for IR-tinted night footage — every one independently strength-adjustable and stackable in the same pass, not a fixed preset list, plus a Playback-only draggable ROI (enhance runs only inside the box, cheaper and more concentrated than full-frame) and a cursor-follow "digital flashlight". Deliberately not implemented: blind-deconvolution motion deblur — a misestimated blur kernel fabricates confident-looking structure, the same failure class CCSR's diffusion denoising was rejected for in the L2 AI enhancer (section 7.8.2a), and this app's own stated rule is real pixels only, nothing invented. |
| 14 | ML frame-enhancement mode | 🟡 | Tier L2, server-side, on a chosen still/short clip, with forensic labelling (section 7.8). |
| 15 | Multi-cut clipper → one export batch | ✅ | Non-destructive range list; each range exported as a DVR playback session, honouring the 4-session queue. |
| 16 | Dual-format export incl. native `.EXE`/`.DAV` | 🟡 | See section 10 for the full menu of options — a recommended default plus the alternatives, per your request. |
| 17 | Incident tags & bookmarks shared across operators | ✅ | Approved: user accounts + live sync (section 9). |
| 18 | Bandwidth-aware dual streaming (SD in dense grids, HD when maximised) | ✅ | Already true live. In playback everything is HD (2.1 — the DVR never recorded SD), so this specific saving doesn't apply to *playback*; it stays true for the live grid. |
| 19 | Smart event & AI search | 🟡 | One search box over the unified event index (section 6); richness depends on whether a channel's AI index was running at the time (4.2), same caveat as 8–10. |

---

## 6. Recommended DVR configuration (revised: this DVR shares one analytics engine)

**Correction from the first draft of this section:** I assumed line-crossing could be enabled per-channel
independently, the way motion detection is, and wrote a menu of "targeted vs. broad vs. minimal" options on
that basis. Testing it directly (section 2.3) showed that's wrong: **this DVR has one shared line-crossing/
intrusion engine for all 8 channels combined — only one channel in the entire system can run it at a time.**
Turning it on for a second channel doesn't add coverage, it *moves* the engine away from whichever channel had
it. Today that channel is **ch 4 (Back Right)**, already generating 150–484 line-crossing events/day.

Given that hard constraint, the real options are:

1. **Recommended — leave it where it is (ch 4).** It's already configured, already producing events, and I
   don't know why ch 4 specifically was chosen (possibly deliberately, by whoever set up the DVR). Doing nothing
   costs nothing and risks nothing.
2. **Move it to a different single channel** — if you tell me which one matters most for line-crossing
   specifically (as opposed to plain motion, which is already independent per-channel and unaffected by this
   limit), I'll reconfigure it there instead. Candidates by camera view: ch 1 (Road Right), ch 3 (Gate), ch 6
   (House — actually a road view despite the name), ch 7 (Road Left) all show a road or a driveway suitable for
   a crossing line; I looked at a current snapshot from each before writing this.
3. **Turn it off entirely** and rely only on motion (still independent per-channel, already on for ch 1,2,3,7)
   plus our own AI going forward (section 4.2) — simplest, but loses the one DVR-side line-crossing signal you
   currently have.

I'd keep **option 1** unless you have a specific reason to move it — tell me the channel and I'll do it (with the
same before/after verification I used in testing: read the current config, back it up, change it, confirm the
new state, and I'd show you the result before considering it final). Intrusion/field detection shares the same
one-engine-for-the-whole-DVR limit, confirmed by the same mechanism (`isSupportFieldDetection` sits behind the
same capability the error referenced) — so it competes with line-crossing for the same single slot, not a
separate one. Plain **motion detection has no such limit** — it really is independent per channel, already on for
ch 1, 2, 3, 7, and can be extended to the rest with no trade-off.

---

## 7. Playback UI and engine

### 7.1 Timeline
* **Lanes** (per channel, collapsible, plus a combined lane): coverage, events, bookmarks, selected clips.
* **Colours:** coverage green; motion yellow; AI objects blue; alarms/line-crossing/intrusion red; tamper/video-loss
  grey-hatched (a labelled gap, not a blank one); bookmarks a white flag; selected clips a cyan bracket.
* **Scales** (auto, cross-fade on zoom): 24 h · 6 h · 1 h · 10 min · 1 min · 10 s · 1 s (frame ticks ≤ 2 s), each
  drawn from a pre-aggregated summary so panning cost is pixels, not events.
* **Input:** wheel / trackpad pinch anchored at the cursor (Chrome/Firefox via wheel+ctrl, Safari via its gesture
  events — the same controller already built for the live view's zoom/pan), drag to pan, click/drag to seek,
  shift-drag for a range, `[`/`]` mark in/out, `←/→` step, `,`/`.` frame, `J K L` shuttle.
* Calendar date-jump with recording-day dots (from `dailyDistribution`) and an event-density heat strip.
* DVR-local time shown by default, with a UTC toggle.

### 7.2 Playback engine (browser)
* **WebCodecs `VideoDecoder`** per pane, fed GOPs that carry absolute time; one master clock (speed-scaled) decides,
  every animation frame, which decoded frame of each pane is the latest one ≤ `T` and paints it — this is what
  keeps panes frame-locked and makes stepping/reverse/speed uniform across all of them.
  **Verified on a real recorded GOP from this DVR**: a 10-second, 149-frame H.265 clip fed to `VideoDecoder`
  (`hvc1.1.6.L153.B0`, Annex-B, no hardware-decoder pinning) produced 149 outputs, zero errors, in 315 ms —
  a different, working decode path from the MSE/live-view stutter noted elsewhere in this codebase (that one
  goes through the OS's dedicated HEVC decoder; WebCodecs here ran in software and was clean). If a future
  Chrome/OS update changes that, the documented fallback is server-side H.265→H.264 transcode per pane
  (already built for live HD, ~5–9% CPU each) — reverse and 32×/64× would then buffer transcoded GOPs instead
  of raw ones, everything else in 7.4/7.5 is unchanged.
* Supported: Chrome/Edge 94+, Safari 16.4+, Firefox 130+ (your choice, confirmed). Older browsers get single-camera
  MSE playback (today's live-view path) with no frame-lock or reverse, clearly labelled.
* Up to **4 panes**, each backed by its own DVR playback session (the hard ceiling, section 2.2/3 — **confirmed to be a true count cap**, not a bandwidth budget: a 16× session plus three 1× sessions all ran together, and a 5th session was refused regardless of speed mix).
* **Strict-sync toggle:** ON waits for the slowest pane ("buffering CH5"); OFF lets panes skip to stay closer to real time.
* **Detach pane:** a pane keeps its own clock once detached; "sync to group" re-attaches it.

**Status (2026-11): one master clock is built; strict sync only (no toggle, no detach).** `web/js/masterclock.js` (pure,
tested by `tools/test_masterclock.mjs`) holds the clock and the scheduling decisions; `web/js/wcplayer.js` is a
passive renderer of it; Playback's one animation-frame loop asks every pane where it stands at `T`, holds the clock
while any pane can't show `T` yet (the bar says "Buffering *camera*", the pane says so too), then paints every pane's
newest decoded frame ≤ `T`. A single pane takes the same path. Measured on the recorder in Chrome
(`tools/e2e_playback_sync.py`, footage ~15 min old, frames here 40 or 80 ms apart around 15 fps):
* 1 camera at 1×: the frame shown is at most 93 ms behind `T` (median 46 ms) — always the newest one ≤ `T`; `T` runs
  at 0.5/1/2× exactly; ±1 frame steps move the picture one frame each (40/80 ms) and back through the same frames; a
  paused seek lands on the newest frame ≤ the requested time.
* 2 cameras at 1× (1 min sampled every 100 ms): cross-pane spread median 1 ms, p95 41 ms, max 80 ms; shown frame
  behind `T` median 38 ms. At 4×: spread median 2 ms, max 41 ms; the clock waited 19% of the time for the recorder.
  The burned-in clocks of both panes read the same second as the readout in the screenshot taken.
* 4 cameras at 1× (1.8 min): spread median 29 ms, p95 68 ms, max 77 ms; behind `T` median 40 ms, max 95 ms; the
  clock waited 2% of the time. At 4× (1.2 min): spread median 64 ms, max 75 ms (at 4× `T` moves ~67 ms per screen
  refresh, so panes land on neighbouring frames); waited 29% of the time — the recorder's delivery, not the player.
  All four burned-in clocks matched the readout to the second. Start: 14 s to get all four to `T` (7.7 s for two).
* Seeks with 4 cameras: ±10 s within what's buffered re-decodes from each camera's keyframe (ch 2's is 50 s
  back): 2.6–5.5 s; paused, every pane landed on its newest frame ≤ `T` (23–55 ms before it). One that needs fresh
  sessions took up to 17 s (four logins one at a time, then the pre-roll).
* Memory, 4 cameras for 5 min: 76 open `VideoFrame`s throughout, JS heap 7–17 MB, ~10 MB of encoded video held.
* Re-run on the final code at about 03:00 recorder time, with the recorder slow (a probe asked for 4× got under 1×):
  4 cameras at 1× spread median 25 ms, max 66 ms, the clock waiting 28% of the time; at 4× it waited 90%. Sync held;
  only throughput fell. The skew numbers depend on the player, the waiting on the recorder.

How a pane gets to `T`: each session still starts at its own camera's keyframe before `T` (2.2); its frames before
`T` are decoded and closed unseen, and the clock starts when every pane can show `T`. The pre-roll comes at the
feed's speed, so the feed starts as fast as the recorder's budget allows for this many cameras (16× alone, 4× with
four; stepped down at once if the recorder answers 453) and drops to twice the playing speed once comfortably
ahead. What arrives is kept encoded (~5 KB a frame): up to ~14 s of playing time ahead of `T` — then the recorder's
feed is paused (RTSP PAUSE, kept alive, resumed with `PLAY npt=now-`: real back-pressure, nothing is ever dropped;
a consumer that stops reading for 5 s gets its feed paused for it) — and a minute behind it for stepping back (at most 48 MB). The 48 MB limit that pauses the feed counts only the
bytes ahead of `T`, so footage kept behind it cannot stall high-bitrate panes. A pane whose recording the browser
cannot decode closes its recorder session and stores nothing more. Only
a few frames around `T` are decoded at once (6–48 ahead by speed, 12 behind); open `VideoFrame`s stay around 20 a
pane. All panes in a recording gap: `T` jumps to the first footage after it. A pane whose labels are approximate
(`anchor`, 2.4) is placed on the clock by those labels — it can be up to a keyframe interval off the others, and its
"≈" tooltip says so. Labels themselves come from every channel's calibrations pooled (2.4), so two cameras' labels
for one instant agree. A session that ends cleanly (server restart, network blip, the page coming back from the
back/forward cache — leaving the page closes its sessions) reopens at `T` as `T` reaches the end of what it has; one
refused because the server isn't ready yet (just started) is retried every 2 s for a minute.

### 7.3 Session scheduling
Every consumer of DVR history — a playback pane, a background search scan, an export job — draws from the same
4-session pool. A fair-share queue serves them in request order, a maximised/focused pane gets priority over a
background scan, and the UI always shows *why* something is waiting ("3 of 4 sessions busy — CH2 playback queued").

### 7.4 Speed spectrum
⅛×–16× via the DVR's own `Scale` header. 32×/64× ("scan speed") and all reverse speeds are built by decimating or
walking the decoded frames ourselves, because the DVR refuses both on the wire (2.2). No audio (none is recorded).

**Status (2026-11): ⅛×–16× built; 32×/64× and reverse are not.** The playing speed is the master clock's (7.2);
the recorder's feed speed is separate and steered by the player (fast while short of footage, 2× the playing speed
when ahead, paused when far enough ahead). A feed speed change used to re-`PLAY` with `Range: clock=<current>`, and
the recorder restarted from the keyframe before it — the picture jumped back up to a keyframe interval and replayed
it. Measured candidates (`tools/NOTES.md`): `PLAY` with `Range: npt=now-` and the new `Scale:` carries on from the
next frame at every speed, with the shortest hold (≤ 0.8 s) — that is what the server sends now, keeping the video
that arrives ahead of the reply. If a recorder ever refused it, the server reopens at the newest frame it handed out
and flags the replayed pre-roll; the player never shows a frame older than `T` anyway, so the picture can only hold,
never jump back. Changing 1×→4×→1×→8× while playing with 2 cameras: `T` and every pane's picture never went
backwards; the picture held at most 3.8 s (at 8× with 2 cameras the recorder delivered well under 8× here — the clock
waited 66% of that stretch, and the bar said so). The delivered rate at high speed is the recorder's: ch 1 averaged
~3-3.5× when asked for 8–16×.

### 7.5 Frame stepping and reverse
Forward step = next decoded frame. Backward step / reverse play = decode the preceding GOP (14–50 s ⇒ up to ~750 frames, 2.2)
into memory and walk it backwards; the next GOP back is pre-fetched at the boundary. Reverse at ≤4× is smooth on
this hardware; faster reverse uses keyframe-stride "scan" mode.

**Status (2026-11): stepping built, reverse play not.** A step moves the master time to the next/previous frame of
the focused pane (the enlarged one, else the first) and every pane shows its frame for that instant. The 12 frames
behind `T` stay decoded (instant); further back, the pane re-decodes from the keyframe before, out of the encoded
minute it keeps — no recorder round trip; past that minute a step back is a paused seek. A step forward past the
newest frame waits up to 3 s for it.

### 7.6 Rewind macros
Default −5 s / −10 s / −30 s (`1`/`2`/`3` with Shift), fully configurable, plus "jump to previous/next event".

**Status (2026-11):** −5/−10/−30 and +5/+10/+30 are built (not yet configurable). Previous/next event is built
(transport buttons and `[` / `]`): one indexed query (`GET /api/timeline/events?order=asc&after=…&limit=1`, or
newest-first with `before=`) across the selected cameras, any kind, bookmarks included; it seeks to 3 s before the
event's start. Because a seek starts at the keyframe before the target (up to ~a minute early, 2.2), the next press
steps from the event it last jumped to, not from the pre-rolled playhead (`web/js/eventspans.js eventJumpRef`).

### 7.7 Skip-empty
Toggle. Uses the unified event index (section 8); "not empty" = any motion/AI/alarm span, padded by a configurable
pre/post-roll (default 3 s / 5 s), merged if closer than 10 s. The jump itself is visible on the timeline, never silent.

**Status (2026-11): built** (Playback's timeline header, More menu, `S`; remembered per device). "Not empty" =
motion, line-crossing, intrusion, tamper or bookmark on any selected camera, padded 3 s / 5 s (not yet
configurable), merged under 10 s — a pure module, `web/js/eventspans.js`, tested by `tools/test_eventspans.mjs`.
Events are fetched oldest-first from just before the playhead to the present (a newest-first capped fetch would
drop the rows nearest the playhead); a fetch cut short by its 5,000-row limit is extended as the playhead nears
its end. A gap is skipped only when it is longer than 30 s × max(1, speed) — a seek reconnects the recorder and
replays up to a minute of keyframe pre-roll, so shorter gaps are faster to play through. Every skip flashes the
skipped stretch on the timeline (and a toast, at most every few seconds). It never acts within 8 s of a deliberate
seek, while scrubbing, during a segment's keyframe pre-roll, or before the playhead reaches its last skip's
target; with no events ahead (or none at all) it says so once and plays on rather than jumping to the end. It
relies on the recorder's own motion/alarm log — no AI index exists yet (M3).

### 7.8 AI frame enhancer (tier L2)

L0 (the WebGL live-adjust chain covered in section 5 item 13 and `web/js/enhance.js`) runs in real time on a
playing or paused picture. This section is the other enhancement tier the roadmap named but didn't design in
detail: a heavier, server-side, ML-based pass on a single paused frame or short burst, for when L0's classical
adjustments aren't enough to make out a face or plate.

#### 7.8.1 Goal

From a single paused frame, or a short burst of consecutive frames, produce the clearest, sharpest,
highest-resolution version of that moment a forensic reviewer could plausibly use — especially faces and
licence plates — while being explicit, every time, that the output is AI-reconstructed detail and not
proof of what the original pixels actually contained.

Non-goals: real-time enhancement of a live/playing stream (L0 already covers "on the fly"); enhancing a
whole clip/export batch in one action (out of scope for this pass — one frame/burst at a time, from
Playback, paused); any claim that L2 output is usable as unaltered evidence (see 7.8.6).

#### 7.8.2 Why AI/ML here, and which models

A single frame from this DVR is at best 1080p, H.265, day/night IR, often at some distance — a face or
plate can be a few dozen pixels wide. Classical upscaling (bicubic, Lanczos) doesn't add real detail, it
just interpolates existing pixels smoother — this is what "CSI zoom and enhance" jokes are about, and why a
naive implementation would look impressive on a demo image and useless on real DVR footage. A trained
super-resolution model, by contrast, has learned what real faces/plates/textures look like and can
plausibly reconstruct detail that's genuinely missing at the source resolution — which is powerful, and
exactly why it must never be presented as if it were the original (7.8.6).

**Chosen models** (both open source, both run locally, no cloud calls — the DVR is a LAN-only device and
nothing about this feature should call out to the internet at inference time):

| Model | Role | License | Why this one |
|---|---|---|---|
| **Real-ESRGAN** (`RealESRGAN_x4plus`, x4v3 variant for speed) | General-purpose 4x super-resolution/upscale — the background, the plate, the scene | BSD-3-Clause (Tencent ARC) | The de-facto standard open-weight photo upscaler; trained specifically on realistic degradations (compression, noise, blur) rather than clean synthetic downscaling, which matches DVR footage far better than a generic SR model. Actively maintained, small (~64MB), fast enough on this Mac's GPU (MPS). |
| **GFPGAN** (`v1.4`) | Face restoration — detects faces in the frame, restores/sharpens them specifically, blends back into the (Real-ESRGAN-upscaled) background | Apache 2.0 (S-Lab, NTU) | The standard companion to Real-ESRGAN for exactly this combination — GFPGAN's own reference pipeline *is* "GFPGAN faces + Real-ESRGAN background," so this isn't two models awkwardly bolted together, it's the documented, intended way to run them. Meaningfully better on small/blurry faces than Real-ESRGAN alone, which is generic and doesn't have a face-specific prior. |

No dedicated license-plate model is used — open, reliable, permissively-licensed plate-specific
super-resolution models are not readily available, and a wrong/overconfident plate reconstruction is the
single worst thing this feature could produce (a fabricated character on a plate is actively dangerous in
a way a slightly-too-smooth face is not). Plates get Real-ESRGAN's general upscale plus a classical (non-AI)
levels/contrast/sharpen pass (percentile contrast stretch + CLAHE + unsharp mask, pushed harder than the
face/general path — 7.8.2c/7.8.2d) — real detail made more legible, nothing invented. This is called out
explicitly in the UI (7.8.5), not silently downgraded.

##### 7.8.2a CCSR-v2 was tried and removed — diffusion denoising destroys exactly what this tool exists to read

A later pass added CCSR-v2, a diffusion-based (Stable Diffusion 2.1) SOTA restoration model, as a second,
user-selectable "best quality" engine (SUPIR, the model actually requested at the time, needs 28GB+ RAM and
CUDA-only tooling — a hard wall on this Mac's 18GB unified memory, surfaced to the user before writing
integration code; CCSR was the viable alternative). It was fully vendored, patched for MPS, tuned to avoid
out-of-memory, and worked end-to-end — but real DVR-footage testing showed its denoising step doesn't just
smooth sensor noise, it actively redraws small high-frequency detail (burned-in timestamps, plate
characters, small signage text) into plausible-looking but wrong shapes, because that's what a diffusion
model's learned prior does to anything it treats as "noise" rather than "signal." That's the single worst
failure mode this whole feature is designed against (7.8.6) — a confident-looking but fabricated
character — so the model was removed entirely rather than kept as an option a reviewer could reach for by
mistake. The vendored code and this section are gone from a later revert; this paragraph is kept only as a
record of why, since the natural next idea ("just use the SOTA diffusion model") was tried and has a
specific, confirmed reason not to work for this tool's actual content.

##### 7.8.2b Real forensic-enhancement practice, adapted to what's implementable here

The two improvements below (7.8.2c, 7.8.2d) are a direct translation of how manual forensic frame
enhancement is actually done — de-noise/stack a base layer, isolate the plate or face before upscaling it,
use a restoration model's *fidelity* control deliberately rather than at a fixed default — into what an
in-browser single/burst-frame tool can do without external software (Topaz Video AI, Photoshop) or a full
compositing pipeline. The one piece deliberately not adopted is producing a single "final composite" image
(video + plate callout + face callout stitched together): this tool's output is an interactive, zoomable
single image per subject, not a rendered still for a report, so a separate crop-per-subject workflow (below)
serves the same purpose without inventing a new artifact type.

##### 7.8.2c Region-of-interest crop — isolate before you upscale

The operator can drag a box over the displayed frame (source or result — the box is stored as fractions of
the frame, so it means the same thing on either) to crop to just a plate or face *before* alignment and
upscaling. This is the single highest-leverage change here: a plate that's 3% of a 1080p frame is still only
~3% of the frame after a flat 4x upscale of the whole scene — cropping first means every one of the AI
pipeline's output pixels goes to the subject that was actually asked about, not mostly to background
resolution nobody needed. Plate mode's fusion also changes when multiple frames and an ROI are combined
(7.8.2d): a tight crop is small enough, and moves close enough to rigidly, that ECC's own translation alignment
tracks it directly, so there's no separate "independently-moving subject" risk left to protect against —
see the median-stack note below.

##### 7.8.2d Two more direct translations of manual practice

- **Median stacking for plate mode.** When plate mode runs on more than one frame, fusion uses a plain
  per-pixel median across the ECC-aligned stack instead of the motion-adaptive weighted blend used
  elsewhere. The blend's whole reason to exist (7.8.2, "multi-frame input") is protecting an independently-
  moving subject *elsewhere in a wide shot* from being averaged away — but that risk doesn't apply to a
  rigid plate/text region the way it does to a person walking through a wide scene, and a median is more
  robust than a mean against exactly the compression-block and sensor speckle noise that makes DVR digits
  ambiguous: it rejects outlier frames instead of blending them in, and every output pixel is a real pixel
  value from one input frame rather than an interpolated in-between value.
- **Fidelity slider — a real blend, after finding GFPGAN's own one does nothing.** `GFPGANer.enhance()`
  takes a `weight` parameter (0 = reconstruct freely from its learned face prior, can invent features; 1 =
  barely touch the input, stays blurry) that a first version of this slider passed straight through. A
  later report that the slider "didn't seem to do anything" turned out to be correct: read directly against
  the installed `gfpgan` package's model code (not assumed), both `GFPGANv1Clean.forward` and
  `GFPGANv1.forward` accept `weight` only via `**kwargs` and never reference it anywhere in the method — a
  known real limitation of the public GFPGAN release, not a mistake in this integration. Replaced with an
  actual linear blend instead: `_enhance()` now also runs a second, plain Real-ESRGAN pass with no face
  synthesis at all, and mixes it with GFPGAN's restoration by the slider value (0 = full restoration, 1 =
  the real upscaled pixels, 0.5 = even blend — same direction and default as before, now genuinely doing
  what it always claimed to).

**Multi-frame input:** when a short burst of consecutive frames is provided (not just one), they're aligned
(OpenCV ECC, translational — handles the small motion typical over a handful of frames at ~15 fps) and
fused *before* the AI pipeline runs, using a **per-pixel motion-adaptive weighted blend against the
reference (middle) frame**, not a flat median/mean. This replaced an earlier flat-median version after
directly confirming it had a real negative-impact failure mode, asked about and investigated on request:
whole-frame alignment corrects for camera/background motion, but does nothing for a subject moving
independently of the background — a person, a car — and a median or mean at a pixel the subject only
covers in some of the frames pulls that pixel toward the *other* frames' background value, softening or
partially erasing exactly the subject a reviewer is usually trying to see. The fix compares every aligned
frame to the reference pixel-by-pixel: where they closely agree (static, well-aligned background) the other
frames blend in at close to full weight — genuine sensor/compression noise reduction; where they disagree
sharply (motion, a moving subject, a misalignment residual) that frame's contribution fades toward zero, so
the fused pixel falls back to the reference frame alone rather than being averaged with content that
doesn't belong there. A learned video-super-resolution model (BasicVSR-class) was considered and rejected
for the same reason as before: heavy, slow on CPU/MPS, and this classical approach — now motion-aware —
gets most of the achievable benefit for a handful of frames spanning well under a second.

##### 7.8.2e Choosable models, and the pairings — measured

The upscaler and the face model are a setting (Settings → Enhancement; `app/enhance_models.py`), with
three pairings recommended from measurements rather than taste. On offer: Real-ESRGAN x4plus; SwinIR's
real-world 4x models (Apache-2.0, loaded with spandrel) in standard (M) and large (L) sizes, each as the
*PSNR* ("faithful") or *GAN* ("sharp") training; and GFPGAN v1.4, v1.3 and RestoreFormer for faces.
CodeFormer was left out: its licence is non-commercial. SwinIR was admitted only after showing it does not
fail the way CCSR did (7.8.2a) — no model may read *worse* than Real-ESRGAN on plates.

`tools/bench_enhance.py` (synthetic plates and stock photos, no real footage), on an M3 Pro:

| Upscaler | Plates: plate reader exact / chars | Scenes: PSNR / SSIM | Faces (+GFPGAN v1.4): PSNR / SSIM | Full 640×360 frame |
|---|---|---|---|---|
| Real-ESRGAN | 12/16 · 88% | 23.36 dB · 0.685 | 21.77 · 0.626 | 3.6 s |
| SwinIR · faithful (M PSNR) | 12/16 · 88% | **25.07 dB · 0.742** | 23.67 · 0.689 | 12.4 s |
| SwinIR · sharp (M GAN) | 11/16 · 89% | 23.24 dB · 0.676 | 22.63 · 0.640 | 11.0 s |
| SwinIR Large · faithful (L PSNR) | 11/16 · 88% | **25.09 dB · 0.743** | **23.73 · 0.692** | 22.0 s |
| SwinIR Large · sharp (L GAN) | **13/16 · 92%** | 23.34 dB · 0.681 | 22.66 · 0.652 | 21.2 s |
| *plain bicubic* | — | 24.11 dB · 0.694 | — | — |

What it shows: the PSNR-trained SwinIR models are the only upscalers more faithful than plain bicubic
interpolation (~1.7 dB above Real-ESRGAN); the GAN ones trade that for synthesised texture, like Real-ESRGAN.
On faces the upscaler matters more than the face model — GFPGAN v1.3 and v1.4 scored within 0.05 dB of each
other with every upscaler; RestoreFormer scored marginally higher PSNR but the lowest SSIM (freer with
facial structure). No upscaler read plates worse than Real-ESRGAN. Hence the pairings: **Balanced**
(Real-ESRGAN + GFPGAN v1.4, fastest, the long-standing default), **Faithful** (SwinIR Large · faithful +
GFPGAN v1.3, best on scenes and faces) and **Most detail** (SwinIR Large · sharp + GFPGAN v1.4, best plate
reads). Limits: one face (scikit-image's public-domain astronaut portrait) and 16 synthetic plates — enough
to rank, not to promise; re-run the bench after changing a model.

Weights download into `data/models` on first use (or from Settings), checked against SHA-256s pinned in the
catalog, so updates and environment rebuilds keep them; an older install's Real-ESRGAN/GFPGAN v1.4 (inside
site-packages) and plate model (fast-plate-ocr's cache) are adopted, not downloaded again. A chosen model
that can't be used — spandrel missing, offline on first use — falls back to Real-ESRGAN with a note on the
result, never failing the job. Every result names the models that made it.

#### 7.8.3 Pipeline

```
N frames (1–11, from the paused position's decode buffer, already in memory client-side)
  → [roi set] crop every frame to the operator-drawn region (7.8.2c) — before anything else
  → [N > 1] align to the middle frame (ECC, translation), then fuse → 1 frame:
      mode = "plate": per-pixel median across the aligned stack (7.8.2d)
      otherwise: motion-adaptive weighted blend against the reference frame
  → Real-ESRGAN x4 upscale (background/whole-frame)
  → GFPGAN face detection + restoration (fidelity weight from the operator, default 0.5 — 7.8.2d), blended
    back into the upscaled frame (only if ≥1 face found)
  → [mode = "plate" or no faces found and mode = "auto"] levels stretch + CLAHE + unsharp mask
  → clamp output to a sane max dimension (6000px longest side) — high enough that a 1080p source's full 4x
    output (4320px) is never touched; only kicks in for a source that was already larger going in.
    **Previously set to 2048px, which is smaller than a 1080p source's own 4x output — every enhancement
    was silently downscaled most of the way back to its original size before the operator saw it, which
    doesn't just discard the added detail, it actively softens/aliases it on the way down. This was the
    main cause of a directly reported "looks worse than the original" bug**, found and fixed by comparing
    a same-region crop of the source against the (mis-clamped) result pixel-for-pixel.
  → PNG (lossless — this is the one place in the app a re-encode-with-loss would undermine the point)
```

Runs server-side (`app/enhance_ai.py`) — this needs real GPU/CPU compute (PyTorch, MPS-accelerated on this
Mac), not something to run in the browser. Frames themselves come from the *client's* already-decoded
WebCodecs buffer (`wcplayer.js`, which already holds ~30s/450 frames for stepping) — no new DVR playback
session is opened for this, so it doesn't touch the 4-session budget at all (2.2/7.3) and works on
whatever's already on screen, paused, this instant.

#### 7.8.4 API

- `POST /api/enhance` — body `{channel, at_utc, mode: "auto"|"face"|"plate"|"general", images: [base64 PNG, oldest→newest], roi: [x, y, w, h]|null, weight: 0.0-1.0}` (1–11 images, same dimensions). `roi` (optional, 7.8.2c) is fractions of the frame to crop to before enhancing. `weight` (default 0.5, 7.8.2d) is GFPGAN's fidelity knob. Optional `upscaler` / `face` (catalog ids) override Settings → Enhancement for this job; the finished job's status carries `models: {upscaler, face, note}` — what actually ran (7.8.2e). `GET /api/enhance/models` lists every model's state for Settings, and `POST /api/enhance/models/download {kind, id}` (admin) fetches one ahead of use. Starts a background job (same job/poll pattern as `/api/export`) since a burst + face restoration can take several seconds. Returns `{job_id}`.
- `GET /api/enhance/{job_id}` — `{state: queued|working|done|error, progress, error}`.
- `GET /api/enhance/{job_id}/result` — the enhanced PNG, once done.
- `GET /api/enhance/{job_id}/source` — the fused-but-not-AI-processed reference frame (the "before"), for the popup's before/after comparison — this is what the input actually looked like, not a claim about ground truth.
- `POST /api/enhance/{job_id}/ocr` — body `{which: "result"|"source", region: {cx, cy, w, h, angle}|null,
  plate: bool}`. `region` is the operator's box: centre and size as fractions of the picture, `angle` in
  degrees clockwise as drawn (the server levels the box, crops, scales and reads several cleaned variants,
  keeping the reading most agree on); `plate` reads the box as a licence plate — with the optional plate
  reader (fast-plate-ocr's global model) on both the enhanced and the original frame, most confident
  reading kept; without it, Tesseract limited to plate characters with no dictionary. Runs synchronously
  (about a second, no job/poll) and returns `{lines: [{text, confidence}], crop, engine}` — `crop` a PNG data
  URL of the levelled patch that was read (region reads only, else null), `engine` "plate" or "tesseract".
  `tools/bench_ocr.py` and `tools/bench_plates.py` measure it on synthetic text.
  Optional, on-demand — never run automatically as part of the main pipeline (see 7.8.4a).

##### 7.8.4a OCR (optional, on demand)

Added on request as a genuinely useful but clearly-secondary aid: a "Read text" button in the popup that
runs **Tesseract OCR** (`pytesseract` + the local `tesseract` binary — Apache 2.0, the standard open-source
OCR engine, no cloud call) on whichever image is currently showing (enhanced or source) and lists what it
read, each line with Tesseract's own confidence score. This is deliberately kept separate from the main
enhance pipeline and the "modes" in 7.8.3:

- It's a **read**, not a generative step — nothing about the image changes, and nothing here can invent a
  character the way a generative model could. That makes it lower-risk than the SR/face pipeline, but not
  risk-free: OCR itself misreads low-resolution or stylised plate text often enough that its output must
  never be presented as a determined plate number, only as a suggested reading to check by eye.
- Every result carries its confidence score and a repeated "verify by eye" note in the UI — Tesseract will
  confidently emit wrong text on real DVR footage (glare, low res, oblique angle), and a lone number without
  that caveat is exactly the kind of thing that gets mistaken for a fact later.
- Optional and on-demand (a button, not automatic) because it's not useful on most frames (no plate/sign in
  frame) and shouldn't add latency to the main enhance path for the common case that doesn't need it.
- **Angled text** (a sign or plate facing partly away from the lens — not the camera itself tilted, a
  whole-frame rotation is rare here): Tesseract's default page segmentation assumes roughly-horizontal
  lines and its own orientation detection only corrects 90°-multiple rotations, neither of which covers
  this. `app/enhance_ai.py`'s `ocr()` now runs a CLAHE contrast pass first, tries the image upright, and —
  only when that reads poorly (no text, or low confidence) — re-tries a spread of small rotation angles
  (±5° to ±20°) and keeps whichever attempt actually recognised the most text at the highest confidence.
  Straight-on text (the common case) stays fast; only the angled/weak case pays for the extra search.

#### 7.8.5 UI (Playback page)

- A new toolbar button, enabled **only while paused** (mirrors the fact that this operates on the exact
  frame on screen, not a moving target) — icon: a corner-bracket "focus/scan" glyph, distinct from L0's
  wand icon, since this is a heavier, different-purpose operation.
- Click: grabs up to 11 frames centered on the current paused position from the primary pane's already-
  decoded buffer, immediately opens the enhancer popup in a loading state, and starts the job.
- The popup is a large, near-fullscreen overlay (not the small dialog style used elsewhere) with:
  - The result image in a **zoom/pan viewport** (reuses `ZoomPan`, the same component Live/Playback panes
    already use) and a **fullscreen** toggle, exactly as asked — this is meant to be inspected closely.
  - A **before/after toggle** (not a slider — a slider invites treating the transition itself as
    meaningful, when it isn't; a clean toggle between two labelled, static images is more honest).
  - A **permanent "ENHANCED — AI-reconstructed detail, not the original recording" label**, on screen at
    all times the enhanced image is showing, plus the same text baked into the downloaded file's own
    metadata/filename (7.8.6).
  - **Download both** — the enhanced PNG and the source (pre-AI) reference frame together, never the
    enhanced one alone, so whoever receives it always has the real frame it came from right next to it.
  - A **mode switch** (Auto / Face priority / Plate & text / General) to re-run with a different emphasis
    without re-grabbing frames — Auto picks face-restoration if GFPGAN finds a face, else the plate/general
    classical-sharpen path.
  - A **fidelity slider** (7.8.2d), shown for Face priority/Auto, controlling GFPGAN's real-pixels-vs-reconstruct
    trade-off — defaults to 0.5, re-runs on release.
  - A **"Select region" tool** (7.8.2c): drag a box over the image to isolate a plate or face; clears with one
    click. Re-runs automatically on release, cropping to that region before every later step.

#### 7.8.6 Forensic integrity (§14's stated risk, addressed directly here)

This is the one feature in the whole app where "looks impressively clearer" and "is trustworthy" can
diverge, and the entire design above is shaped around keeping that visible rather than papering over it:

- Every enhanced output is **watermarked in the UI and named on disk** as enhanced (`..._ENHANCED.png`),
  never indistinguishable from an original frame or export.
- The **source frame is always available alongside** the enhanced one — one without the other is not
  offered as a download option.
- **No plate-specific generative model** is used, specifically because a hallucinated character is far
  worse than a blurry-but-honest one — plates get real-detail sharpening, not invented detail.
- The before/after toggle exists so a reviewer can always see exactly how much the model changed, not just
  the flattering final frame.
- This tool **produces investigative leads, not evidence** — that framing is stated in the popup itself,
  not left implicit. Export's existing signed evidence package (§10) explicitly does *not* run this
  pipeline; the two are kept separate on purpose.

#### 7.8.7 What this does not attempt

- No video-level super-resolution model (BasicVSR/EDVR-class) — see 7.8.2's multi-frame note; the align-and-
  fuse approach is a deliberate, explained trade-off, not an oversight.
- No license-plate-specific *generative* recognition (no model that outputs "the plate is ABC123") — the
  app enhances pixels, a human reads them. Plain OCR (7.8.4a) is offered as an optional convenience on
  top of that, but it reads what's on screen, it doesn't reconstruct or guess a plate the way the SR/face
  pipeline reconstructs image detail — the two are a different kind of claim and are kept visibly separate.
- No batch/background enhancement of a whole clip or export — one frame/burst at a time, operator-driven,
  matching how the feature was asked for ("when paused on a frame").

---

## 8. Event index

One table, one search box:

`events(id, source, channel, kind, start_utc, end_utc, confidence, region_json, attrs_json, snapshot_path)`

| source | kinds | how it gets in |
|---|---|---|
| `dvr-live` | motion, line-crossing, intrusion, tamper, video-loss | `alertStream` subscriber, always on once Sentinel Eye is running, persisted immediately. |
| `dvr-log` | same, backfill | Startup + nightly: per-day `logSearch` (split by hour if a day hits the 2,000 cap) across the DVR's full ~43-day retention; start/stop pairs stitched into spans; de-duplicated against `dvr-live`. |
| `live-ai` | person, vehicle, two-wheeler + colour/attribute, loitering, counter-flow (+ a 16×9 motion grid for region search) | Our detector/tracker on the **live** feed of any channel with AI indexing turned on (4.2) — no DVR session, no video written to disk, only event rows and small crops. |
| `scan-ai` | same kinds, for a chosen historical window | On-demand background job, reads DVR history through the session queue (7.3), decodes and runs the same detector; used for "search before the index existed" or explicit re-analysis of a specific window. |
| `manual` | bookmark, incident | Operators (section 9). |

**Status (2026-11):** `dvr-live`, `dvr-log` and `manual` are built. The recorder reports each event twice (live,
then in its log); rows of either source whose starts are within 2 s are one event (`db.upsert_event`; a one-time
clean-up merged the duplicates stored before). Backfill runs at start and hourly, re-reading today each time, and a
day is only marked complete once fully fetched; events still open at midnight stay one span. A live event that
stops sending "active" closes 120 s after the last one. Search pages newest first with a keyset cursor
(`before=<start_utc>,<id>`; `order=asc` + `after=` for looking forward), `channel` and `kind` may repeat, at most
5,000 rows a request; `GET /api/timeline/events.csv` streams every matching row as CSV (recorder-local and UTC
times, camera, kind, source, duration, bookmark fields; formula-like cells prefixed with `'`; capped at 100,000
rows with a closing note; operator role; audited `events.export_csv`). A daily clean-up
(`PlaybackService.prune_pass`) deletes `dvr-live`/`dvr-log` rows, their thumbnails and cached coverage from before
the oldest recorded day minus 2 days — per channel, only once a full coverage pass has established that day for
certain (every month probe answered, and the first day not in the oldest month probed); never `manual` rows or
`calibration_history`, which `timebase.regimes` needs whole. `GET /api/timeline/retention` reports, per channel,
the oldest recording still on the recorder (from the oldest day's own spans, re-read every coverage pass) — the
basis of Playback's roll-off warning and the Events "overwritten" tags.

Search = filters (channel(s), time range, kind, attribute, region box, minimum duration) → ranked, grouped clips
(adjacent events merged with pre/post-roll) → click opens the player at that clip. Results also draw as a dedicated
lane on the timeline, and every result is labelled with which of the five sources produced it.

---

## 9. Collaboration: incidents, bookmarks, handoff (approved)

* **Bookmark** = `(time, channels[], title, note, severity, author, created)`. **Incident** = a named group of
  bookmarks + clips + exported sets + an append-only note log (each entry stamped author/time).
* Shown on the timeline (flag glyph) and a side list; searchable; carried into an export's manifest (10.2).
* **Accounts:** local users (`Viewer / Operator / Admin`), password-hashed, session cookie over **HTTPS** (a
  self-signed cert is fine on a LAN — I'll add a one-click "trust this once" note in Settings, or you can supply
  your own cert/reverse proxy if you have one). An **audit log** records who viewed or exported what, when.
* **Live sync:** one WebSocket carries `bookmark.created`, `incident.note`, and lightweight presence ("Operator X
  is reviewing CH3 at 21:05") to every connected browser.

**Status (2026-11):** bookmarks are built — created from Live or Playback, listed in Playback's Bookmarks panel
(this day or all, search, severity filter, jump-to that adds the bookmark's cameras, edit, delete) and in Events.
`PATCH /api/bookmarks/{id}` edits title/note/severity (same validation as create; the mirrored `events` rows
follow; `edited_by`/`edited_utc` kept; audited `bookmark.update`). With sign-in on, operators may edit or delete
their own bookmarks (matched by account id, `author_user_id`) and admins anyone's; bookmarks from before account
ids were recorded are admin-only; sign-in off allows everything as before. Bookmarks on the exported cameras inside
an export's range go into its signed manifest (10). Incidents and live sync are not built.

The web app offers only what the server will allow: Events shows Delete bookmark to the author or an admin, and a
viewer's Live layout, camera order and quality are kept in that browser (they are not sent to `PUT /api/display`).

---

## 10. Export — recommended option and the full menu

Every export is a **stream copy** (no re-encode, no quality loss, fast) of the chosen range(s) from the DVR,
decrypted the same way live/playback video already is. You get to pick the container/packaging per export
(or set a default), from most to least recommended:

The manifest's `app.version` is `SENTINEL_VERSION` when set (1-64 of `A-Za-z0-9._+-`; the macOS app bundle has no checkout, and running `git` there would trigger the Command Line Tools installer). Unset, it is `git describe` of the checkout, or `unknown` when there is no `.git`.

| Option | What you get | Why / why not |
|---|---|---|
| **① Recommended — signed evidence package** | `clip.mp4` (H.264/H.265, plays anywhere) + `manifest.json` (SHA-256 of every file, camera, exact DVR time range, source, operator, any enhancement applied) + an **Ed25519 signature** (key lives on this install, public key exportable for a third party to verify) + a single offline `verify.html` (drop the folder on it → ✓/✗, no install) + an optional frame-step `player.html`. | Tamper-evident and portable — this is what a `.EXE`/`.DAV` package is *for*, without needing Hikvision's own tooling. Slightly more files than a bare clip. |
| **② Plain MP4 or MKV** | Just the video file, optionally with a burned-in timestamp/camera-name overlay (this one step re-encodes; off by default). | Fastest, simplest, works in any player. No tamper-evidence — fine for a quick look, not for anything that might be disputed later. |
| **③ Original DVR file, unmodified** | The exact proprietary container the DVR itself would export, fetched via ISAPI `download` and passed straight through — no decryption, no re-encoding, no Sentinel Eye processing at all. | The most "native" and least trustworthy-to-question option precisely because nothing touched it — but it only plays in Hikvision's own player/SDK, and cannot carry our manifest or signature. Offered for the specific case where a recipient (e.g. police, insurer) insists on the original vendor file. |
| ④ `.EXE`/`.DAV` self-contained player, as literally requested | **Not offered.** `.DAV` is a *Dahua* format (wrong vendor); a Hikvision-style self-extracting `.exe` player package cannot be authored outside Hikvision's own SDK. Option ① is the closest available substitute and is stronger in one respect (an open, third-party-verifiable signature instead of a vendor-specific opaque player). | — |

Default going forward: **① for anything that might matter later, ② for a quick look**. Batches (the multi-cut
clipper) can mix — each range in a batch can carry its own choice, or you set one for the whole batch.

**Status (M4):** ① and ② are built and verified, now including the multi-cut batch UI — a non-destructive
clip list, built from repeated range picks, exported as one batch (each clip still its own single-range
job, run in order through the existing 4-session queue, never in parallel); ③ is not built (needs the ISAPI
native-download endpoint, not yet reverse-engineered); the optional `player.html` is not built.
`manifest.json` does not yet carry "any enhancement applied" (7.8's L2 tier is built, but export and the AI
enhancer remain deliberately separate pipelines — 7.8.6).

**Status (evidence and time accuracy, 2026-11):** the manifest is version 2 (additive — version 1 packages still
verify): per clip the codec, picture size, the first and last frame's recorded time in UTC and DVR-local time with
the recorder's UTC offset, the keyframe pre-roll before the requested start, `time_source` (calibration | anchor)
and a plain-language accuracy statement (2.4); top level the app version, the recorder's model/serial/firmware
when it answers, and the signing key's fingerprint (SHA-256 of the raw public key). `verify.html` shows the
fingerprint and asks the recipient to compare it with "Evidence signing key" in the exporting install's Settings
(first-time key creation is serialized via `fcntl.flock` on the `data/` directory fd so concurrent callers agree on one key, and a truncated or unparseable key is left untouched). The key is created `0600` with `O_EXCL` (a failed write leaves no file) on every install; an existing key keeps its bytes and is only tightened to `0600`, and it still loads when the permission change is refused (a bind-mounted key owned by another user).
(Status for admins, This device for operators). H.264 recordings export, play and thumbnail like H.265 ones. Clips are muxed as frames arrive (memory
stays flat) and stored uncompressed in the zip. A queued or running export can be cancelled
(`DELETE /api/export/{id}`), which releases its recorder session and removes its partial files. Exports run one at a
time in request order on a single server-side worker (they used to start at once and compete for the recorder's
playback sessions), so a batch survives its browser tab; `GET /api/export` lists every job with its queue
position, percent and expiry, shown by the Exports panel in the top bar, and the list is kept in
`exports/jobs.json` across restarts (unfinished jobs come back as interrupted). Bookmarks on the
exported cameras inside the range are listed in the manifest (`bookmarks: [{id, time_utc, time_local, cameras,
title, severity, note, author, created_utc, edited_by?, edited_utc?}]`, additive — absent when there are none) and
shown by `verify.html`. Export refuses a range with no recording.

---

## 11. Benefits for the live view (built from the same parts)

1. **Seamless grid ↔ focus:** re-parent the already-running player into the focus stage instead of tearing it down
   and reconnecting — no black frame, no stream restart, and the grid's other tiles keep running behind it.
2. **Instant replay on any live tile:** "◀ 10 s" from the RAM-only ring (4.3), with one-click return to live.
3. **Event awareness on live tiles:** motion/line-crossing/tamper/video-loss badges from `alertStream`, optional
   border flash, per-channel mute.
4. **Detach-and-review:** open a tile in playback while the rest of the grid keeps monitoring live.
5. **Live enhancement (L0)** on any tile — presets as quick-fill starting points, every slider under them
   individually adjustable and stackable (`web/js/enhancePanel.js`); snapshot saves the enhanced or the
   original frame, your choice. Playback panes additionally get a draggable ROI (enhance only inside the
   box) and a cursor-follow digital flashlight, both interactive-inspection tools that don't make sense on a
   moving live tile.
6. **Bookmark from live** in one keypress.

---

## 12. Decisions from round 2

1. **AI indexing per channel (4.2): confirmed configurable in Settings.** Every channel gets its own on/off toggle
   on the Channels page (next to the existing name/fps/aspect controls), default **off**. No default list is
   hard-coded — you turn on whichever channels matter once you can see the CPU cost per channel in Status, and
   change it any time. This lands in M3 (the milestone where the AI index itself is built); the toggle exists in
   Settings from that milestone on.
2. **DVR configuration (section 6): keep option 1 (leave ch 4 as it is) unless told otherwise** — this is the
   revised recommendation after discovering the DVR's line-crossing/intrusion engine is a single resource shared
   by all 8 channels (section 2.3), not independent per channel like I'd first assumed. I made no DVR changes;
   everything was tested and then reverted, verified byte-for-byte against a backup. If you'd rather move it to a
   different single channel (candidates and how in section 6, option 2), tell me which one.

Everything else in this document (accounts+HTTPS, export menu, session-queue behaviour, milestone order) is ready
to build as written.

---

## 13. Milestones (each ends with tests and your sign-off)

| M | Deliverable | Acceptance |
|---|---|---|
| **M0 foundations** | Time model (calibrate, unwrap, DVR-local↔UTC, continuous drift check); event ingest (`alertStream` + capped/paginated log backfill); coverage index from DVR search | Backfill matches DVR UI counts for a sampled week; a forced clock jump is detected, not silently absorbed; unit tests for 32-bit wrap and 2,000-entry-cap splitting |
| **M1 single-camera playback** | Full timeline, DVR playback via WebCodecs, ⅛×–16×, forward/back frame-step, rewind macros, calendar | Scrub any minute of any recorded day; each step changes the decoded frame index by exactly 1 (verified by asserting on `VideoDecoder` output count, not by eye); seek < 300 ms; Safari gesture path verified in real Safari (not simulated) |
| **M2 multi-camera sync (≤4) + live-view upgrades** | Group player (≤4 panes, session queue, strict-sync, detach), seamless grid↔focus, instant-replay ring, live event badges | The frame each pane paints is compared by its **RTP-derived absolute timestamp** (section 2.4), not the on-screen clock: median cross-pane skew < 1 frame over 30 min, logged continuously — the burned-in clock (1 s resolution) is used only as a periodic spot-check, not the measurement itself; a 5th requested pane queues visibly, never errors; focus↔grid never shows a black frame |
| **M3 event search** | Unified index, live-forward AI on opted-in channels, region/attribute search, skip-empty, background scan job, `smartSearch` spike | Region search on indexed footage returns in < 1 s; scan job on un-indexed history reports progress and completes; skip-empty behaviour matches the index-vs-log distinction in feature 4 |
| **M4 clipper + export + accounts** | Multi-cut clipper, all three export options, bookmarks/incidents, user accounts + HTTPS + audit log, live sync | Exported clip is frame-identical to source (decode-compare); verifier catches a 1-bit change; two logged-in browsers see each other's bookmark in < 1 s |
| **M5 enhancement L0 + L1** | WebGL live-adjust chain + presets; ffmpeg/OpenCV multi-frame fusion/denoise | Real-time at 1080p on this Mac; L1 measurably improves a test plate crop; originals never modified |
| **M6 AI depth + L2** | Attribute model, loitering/counter-flow, ML enhancement (super-resolution, low-light, denoise) | Precision/recall reported on a hand-labelled 1-hour sample from your cameras; every L2 output is tagged "ENHANCED" and ships with the untouched original |

**Status:** M0-M2 complete and verified. **M3 is only partially built** — the alarm/log event search UI
(camera/kind/date-range filters, deep-links into playback, a thumbnail per event, server-side paging and CSV
export) is done, and skip-empty and previous/next event are built on the recorder's own event log (7.6, 7.7);
live-forward AI indexing and region/attribute search are not started (they need a detector/tracker choice and
per-channel CPU budget decisions, section 12.1, before code); the background scan job is not built; **the
`smartSearch` spike ran and is closed, inconclusive** (2.3) — the endpoint is real but its schema couldn't
be recovered by black-box probing, so region/motion search over pre-AI-index history will go through the
background scan job (the fallback the spec always named), not a DVR-side smart query. **M4 is
split into pieces shipped separately, not one commit:** bookmarks (done); clipper + export options ①②
(done, including the multi-cut batch UI — option ③ is not built; exports run at the DVR's 16x
playback speed, verified frame-identical at that speed); **accounts + HTTPS + audit log + live sync
declined by you** — this is a local-network, single-operator deployment, so this piece of M4 was not built
as specified. **Later, accounts and an audit log were added as an opt-in feature that is off by default**
(`docs/superpowers/specs/2026-09-28-authentication-design.md`, README "Sign-in"): with no accounts the app
behaves exactly as the single-operator deployment above, and bookmarks/exports keep the "Operator"
placeholder; once sign-in is on they carry the signed-in user's name. The web app assumes no role: if it cannot ask
the server who is signed in when it starts, it shows "Can't reach the server" with a Retry button and opens no view. HTTPS stays the job of a reverse
proxy in front, and live sync is still not built. **M6's ML-enhancement half is
now also built, out of the original order** (section 7.8 — Real-ESRGAN + GFPGAN, optional multi-frame
align/fuse, optional on-demand OCR, launched from a paused Playback frame): every output is watermarked
"ENHANCED" both in the UI and on disk and always ships with its unenhanced source frame, matching this
row's acceptance bar. M6's *other* half (attribute model, loitering/counter-flow) is not started — those
need the live-forward AI index from M3 as their input, which isn't built. M5's L1 (ffmpeg/OpenCV multi-frame
fusion/denoise, no ML) is also not built; the multi-frame handling that exists now is the enhancer's own
classical align-and-fuse pre-step (7.8.2d), not a general-purpose L1 tier. The live L0 filter chain has since
grown noise reduction and auto white balance beyond its original set, still real-time and zero-cost when off.

**Operations (2026-11).** A recorder-lockout breaker (`app/recorder_guard.py`): the first rejection of credentials
actually sent stops every automatic login — background loops, the alertStream, live relays, playback, thumbnails —
until a changed connection is saved in Settings or an admin calls `POST /api/recorder/retry` (marker `data/recorder_auth_failed.json`,
holding only a short fingerprint of the rejected credentials; `/api/status` reports `recorder_auth_failed`). Logins
are serialised across processes so the first rejection stops the rest. Connection and channel changes apply without
a restart. Nothing guesses the recorder's time zone: playback, exports and thumbnails answer 503 until its UTC
offset is read, and it is re-read hourly. Settings → Status shows the recorder's health in plain words (reachable,
sign-in, live events, event-history sync, recording index, per-camera clock calibration ok/approximate/failed, UTC
offset, oldest recording, daily clean-up) — `/api/status` gives viewers and operators only yes/no answers, since
raw errors can name the recorder's address; Live and Playback show a dismissible notice when the recorder is
unreachable or rejected the sign-in. The daily clean-up is described in section 8. go2rtc is pinned by version and
SHA-256 in `run.sh` and the Dockerfile; logs keep one older generation past 10 MB; CI runs every recorder-free suite.

---

## 14. Risks

| Risk | Mitigation |
|---|---|
| 4-session contention (playback + scan + export all competing) | Fair-share queue, visible wait reasons, priority to the pane you're actually looking at |
| DVR disk loops — oldest day vanishes daily | UI shows the oldest available time and warns when a range you're reviewing is close to rolling off; export early |
| Timestamp model unproven over days/reboots | Continuous re-check, not a one-time calibration; a detected jump halts sync rather than silently drifting |
| Alarm-log noise/cap (line-crossing up to ~480/day on one channel) | Per-day + hourly-split queries; merge-if-close in the UI; section 6 gives a lower-noise DVR config option |
| ML enhancement mistaken for evidence | Mandatory "ENHANCED" tagging, original always exported alongside, L1 (non-hallucinating) is the default for anything evidentiary |
| Accounts/HTTPS add a new attack surface on a LAN device | Self-signed cert acceptable for LAN use; password hashing, no default credentials, audit log from day one |

## Note: ffmpeg/ffprobe path overrides

`SENTINEL_FFMPEG` and `SENTINEL_FFPROBE` (absolute paths, read by `app/binpath.py`) choose the ffmpeg and ffprobe the backend spawns; unset, the bare names resolve from `PATH` exactly as before. When `SENTINEL_FFMPEG` is set, the generated go2rtc config gains an `ffmpeg: bin:` block. An invalid value exits at import. Used by the macOS app to run its bundled binaries. Set both variables together; the paths must not contain whitespace. `SENTINEL_GO2RTC` (same rules) chooses the go2rtc binary (default `bin/go2rtc`). `SENTINEL_WEBRTC_BIND` (an IPv4 literal; invalid values exit at import without echoing the value) sets the address of go2rtc's WebRTC `listen` (default all interfaces, `:port`); the macOS app uses `127.0.0.1` unless LAN access is on. The generated go2rtc config always sets `webrtc.ice_servers: []` to disable STUN so go2rtc makes no off-LAN requests (H-13 / AC-031).
## Note: go2rtc stream sources (every install)

For an unencrypted recorder, `go2rtc.source_for` builds each `_main_h264` transcode source from go2rtc's own main stream (`ffmpeg:<channel_id>_main#video=h264<hw>`; with the app secret, the internal stream name), never from the recorder URL. go2rtc starts ffmpeg with that string on its command line, so the recorder password is not in `ps`, and `_main` and `_main_h264` share one recorder session (`docs/mac/SPEC.md` SEC-d). Encrypted `exec:` sources do not carry credentials and are not chained.

go2rtc splits an `exec:` source on whitespace, so `app/go2rtc.py` wraps a path (Python, `hikrelay.py`, settings file) that contains whitespace in double quotes; space-free strings are unchanged. A path containing `"`, a newline, `#`, `{` or `}`, or that is not valid UTF-8, cannot be passed (go2rtc cuts sources at `#` and `{output}` is its template): the encrypted channels' streams are left out, and each go2rtc start prints one line saying encrypted live view is off, without the path (`docs/mac/SPEC.md` H-4, AC-004).

## App secret (macOS app)

`app/appsecret.py` handles `SENTINEL_APP_SECRET`, which only the macOS app sets (see `docs/mac/SPEC.md` SEC-a, SEC-b).
It is read once at import and popped from `os.environ`; `enabled()` reports whether it was set, `matches()` compares a
presented value in constant time, and `go2rtc_credentials()` derives the go2rtc API and RTSP credentials with
HMAC-SHA256 over fixed labels. It is unset under `run.sh` and Docker, so nothing changes there. An empty value (`SENTINEL_APP_SECRET=` with nothing), one shorter than 32 characters, or one with any character outside `A-Z a-z 0-9 - _` stops the backend at start-up. So does `SENTINEL_APP_MODE` set without a secret (that variable is not secret and is not removed).

`GET /api/app/hello?n=<nonce>&p=<http|ws>` exists only when the secret is set (the macOS app's mutual-authentication handshake, `docs/mac/SPEC.md` D-18). It is public, answers `200 {"proof", "purpose"}` with `Cache-Control: no-store` for a canonical 43-character base64url nonce (32 bytes) and `p` of `http` or `ws`, and `400` with no proof for anything else. Unset, the path is an unknown `/api/` path as before. Shared vectors: `tools/vectors/hello.json`. From U-98 the proof (label `sentinel-eye/app-hello/v2`) is bound to the connection: it covers this connection's server and client IP and port as the backend sees them, so a relay between app and backend cannot forge one the app accepts. The route also answers `400` for any proxy header (`Forwarded`, `X-Forwarded-*`, `Via`, ...) or a missing endpoint (ports are 1-65535; port 0 is refused). The Mac bundle starts the backend with `mac/SentinelEye/Resources/serve.py` (explicit `--bind` sockets, never `0.0.0.0`, `proxy_headers=False`); `run.sh` and Docker keep the uvicorn CLI unchanged.
With the secret set, `app/go2rtc.py` also configures go2rtc's API on a fresh owner-only (`0700`) Unix socket (refusing paths over 103 bytes without logging them) with derived credentials, `local_auth: true`, and `allow_paths: ["/api/streams", "/api/ws"]`; selects a random loopback RTSP port outside `FORBIDDEN_PORTS` and verifies ownership via `lsof` (killing and respawning up to 5 attempts if squatted); spawns go2rtc with `umask 0077`; restricts WebRTC candidates and filters to loopback unless `lan_state(WEBRTC_HOST)` is true (RFC 1918 IPv4 literal present on a local interface); and translates stream and preload names via `appsecret.internal_stream_name` (32 lowercase hex HMAC-SHA256, label `sentinel-eye/go2rtc-stream/v1`, shared vectors `tools/vectors/go2rtc_streams.json`). With the secret unset, config rendering and spawning are unchanged apart from the config file's creation, which is the same on every install: `go2rtc.yaml` (and the export signing key) are created `0600` by `os.open`, a looser existing file is tightened, and a symlink or other non-regular file in their place is refused (U-89). So is a `go2rtc.yaml` open to group or others that cannot be tightened. A refused `go2rtc.yaml` stops server start-up.
With the secret set, backend go2rtc calls (`Go2rtc._get`, `Go2rtc.status`, and `ws_proxy` in `app/server.py`) dial the Unix socket with HTTP Basic auth (`sentinel:<derived>`), invert internal stream names back to public names in `status()` (omitting unknown names), and filter client-to-upstream `/ws` signalling: strict JSON parsing rejects duplicate keys in any case, extra keys, non-string fields, non-object roots, and invalid JSON with close code `1008`; binary frames and disallowed types are dropped without closing (logged at most once per connection, no payload); only `mse` is forwarded when `lan_state(WEBRTC_HOST)` is false; when true, `webrtc/offer` strips all `a=candidate:` lines (preserving line endings and `a=end-of-candidates`) and `webrtc/candidate` permits only UDP `typ host` candidates matching the connected peer IP (excluding loopback/unspecified) or a `.local` mDNS hostname. Forwarded messages are re-serialised canonically (`json.dumps`). With the secret unset, go2rtc is reached over TCP and `/ws` applies the filter below (*Live signalling filter*).

`GET /api/app/hello?n=<nonce>&p=<http|ws>` exists only when the secret is set (the macOS app's mutual-authentication handshake, `docs/mac/SPEC.md` D-18). It is public, answers `200 {"proof", "purpose"}` with `Cache-Control: no-store` for a canonical 43-character base64url nonce (32 bytes) and `p` of `http` or `ws`, and `400` with no proof for anything else. Unset, the path is an unknown `/api/` path as before. Shared vectors: `tools/vectors/hello.json`.

With the secret set and no accounts yet, only a request carrying a matching `X-Sentinel-App` header (exactly one copy, no proxy headers) is the admin; every other request is signed out. Trusted-network (`bypass_cidrs`) entries are ignored for loopback peers. Once accounts exist, sign-in works as usual and the header changes nothing. Unset, none of this applies.
The interactive API docs are closed on every install; see *API docs closed* below.

## Live signalling filter (every install)

The `/ws` proxy in `app/server.py` never forwards a client's raw text to go2rtc, with or without
`SENTINEL_APP_SECRET` (`docs/mac/SPEC.md` H-14, AC-040). A message must be a JSON object with `type` and optionally a
string `value`, with no other or duplicate key in any case; anything else closes the socket with `1008`, and so does
one over 64 KiB. Only `mse`, `webrtc/offer` and `webrtc/candidate` are forwarded, re-serialised; other types and
binary frames are dropped and the socket stays open. Offers lose every `a=candidate` line. A candidate is forwarded
only if it is a UDP `typ host` one for the socket's peer IP (never loopback) or a `.local` name (which go2rtc still
resolves on the LAN), optionally followed
by the `generation`, `ufrag`, `network-id` or `network-cost` attributes browsers add. No forwarded address is used: uvicorn's defaults
(`run.sh`, Docker) take a loopback peer's address from `X-Forwarded-For`, so when that header is present only
`.local` candidates are forwarded. Docker needs no mode switch: the rule is the same there, where the peer may be the bridge gateway and
a phone sends a `.local` name. With the secret set and LAN access off, only `mse` is forwarded.

## Settings redaction for non-admins

`GET /api/settings` gives viewers and operators (signed in or through a trusted network) only `channel_zero` and
`configured` for the connection, and returns each channel's `sub_path`, `main_path` and `playback_path` as `""`,
because a free-form path can carry a token (`docs/mac/PARITY.md` B-009). Admins, including a no-accounts install, get
the saved values. Only the response is changed, never the stored settings.

Error text from the recorder side can name the same things, so `app/server.py` hides it from non-admins on every
surface that carries it: `error` frames on `/ws` (a leading `mse:` / `webrtc/offer:` stays, because the web player
matches it, as does "codecs not matched"; everything else becomes "stream unreachable", which the live tile shows as
"Can't reach the camera"), `error` on `/api/playback/ws`, the thumbnail `503` and an export job's
`error`. A message reaches them only when the whole of it is one of the app's own sentences (recorder lockout, too
many cameras at this speed, all playback sessions busy, and the fixed thumbnail and export reasons; `_SAFE_ERRORS`).
A new sentence is hidden until it is added there. Admins, and an install with sign-in off, see errors as before.

## API docs closed

`app/server.py` builds FastAPI with `docs_url`, `redoc_url` and `openapi_url` all `None` on every install (`run.sh`,
Docker and the macOS app; `docs/mac/SPEC.md` H-5, AC-005). `/docs`, `/redoc` and `/openapi.json` answer 404 to anyone
signed in, including a no-accounts admin; a signed-out caller gets the sign-in gate's usual answer.
