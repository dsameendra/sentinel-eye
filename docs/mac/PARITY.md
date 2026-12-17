# Sentinel Eye for macOS — Parity inventory

The authoritative list of everything the Mac app must match. Each row has an ID that the specs, tests and
implementation tickets cite. Built **directly from the code** (`app/`, `web/`) at the commit this file was written
on; where code and `AGENTS.md`/`docs/SPEC.md` disagree, the code wins and the difference is noted. The scout
inventories `docs/mac/inventory/backend.md` and `frontend.md` were **not present** in this worktree
(`docs/mac/**` was empty), so nothing here is inherited from them.

**Assumptions the "Mac approach" column makes** (to be confirmed, see Open questions at the end):
the Mac app is native SwiftUI screens that talk to the bundled FastAPI backend over loopback HTTP and WebSocket
(`Backend reuse`); the existing `web/` UI is still served by that backend, unchanged, to phones, TVs and other
browsers when LAN access is on. `web/` and `app/` are not modified for parity.

Legend. **Mac approach:** `Native` = new SwiftUI screen or control; `Backend` = reuse the existing endpoint or
module unchanged; `N/A` = not applicable (reason given). **Verification:** `UT` unit test, `UI` UI test (XCUITest
or the fake camera rig), `SS` screenshot, `MR` manual on the real recorder (never automated, see AGENTS.md).

## Counts per section

Counts below were produced with ripgrep through the Grep tool in count mode, which is the equivalent of the
`grep -c` commands listed here (no shell was available when this file was written; re-run the commands in a shell
to confirm).

| Section | Rows | Notes |
|---|---|---|
| F (features) | 111 | per screen |
| R (HTTP routes) | 67 | exactly the 67 decorated HTTP routes: 33 in `auth_api.py` + 34 in `server.py` (`/login` and `/pair` included) |
| X (route/UI-caller cross-check) | 12 | routes the UI never calls (2), non-`api.js` callers, frontend calls with no route (0) |
| W (WebSockets and messages) | 8 | 2 sockets plus their messages and close codes |
| S (settings fields) | 42 | 34 leaf fields in `settings.py` (not 30; see S header) plus 2 derived and 6 sign-in config keys |
| P (role permissions) | 13 | |
| K (keys and gestures) | 20 | |
| L (persisted local preferences) | 17 | |
| M (Mac-only requirements) | 28 | |
| NA (N/A, pending user approval) | 15 | |
| B (known web bugs) | 10 | |

Commands used to establish the counts (run from the repo root):

```sh
# HTTP routes: 33 + 34 = 67
grep -cE '^@router\.(get|post|put|patch|delete)\(' app/auth_api.py     # 33
grep -cE '^@app\.(get|post|put|patch|delete)\(' app/server.py          # 34 (includes the 2 stacked decorators on auth_page)
grep -cE '^@app\.websocket\(' app/server.py                            # 2
# Settings leaf fields (Connection 9, Channel 10, Display 15 = 34)
grep -cE '^    [a-z_]+: ' app/settings.py                              # 37 = 34 leaf fields + 3 containers on Settings
grep -n 'CONFIG_DEFAULTS' app/auth.py                                  # 6 sign-in config keys
# Parity rows in this file
grep -c '^| R-' docs/mac/PARITY.md
grep -c '^| S-' docs/mac/PARITY.md
```

Note on `server.py`: `@app.get("/login")` and `@app.get("/pair")` share one handler (`server.py:153-154`) but are two
routes and two decorator lines, so 34 decorator lines are 34 routes. `app.mount("/", NoCacheStatic(...))` (`server.py:1107`)
serves the web app and is listed in X, not R. Both WebSockets are in W, not R.

---

## F — User-visible features

### F.1 App shell, navigation, account menu

| ID | Item | Source | Mac approach | Verification |
|---|---|---|---|---|
| F-001 | Destinations Live, Playback, Events, Settings in the top bar; selected one marked `aria-current`. Playback and Events are **shown locked, never hidden**, for viewers (`data-locked`), except in TV mode where they are removed | `web/js/bar.js:22-27`, `bar.js:63-65` | Native: sidebar or toolbar, locked items disabled with an explanation | UI |
| F-002 | Locked destination click shows toast "Playback needs an Operator or Admin account — ask an admin to change your role." (also "Events needs …") | `bar.js:88-90` | Native: same wording | UI |
| F-003 | Route guard: a viewer who opens `#/playback` or `#/events` is bounced to Live with toast "Your account can watch live only; ask an admin for more access" | `web/js/main.js:18,139-143` | Native: same bounce and wording | UI |
| F-004 | Deep links: `#/live/<cameraId>`, `#/playback/<cameraId>/<epochSeconds>`, `#/events` (alias `#/search`), `#/settings/<tab>`, `#/account`. Notifications, Events results and toasts navigate with them | `main.js:136-189`, `bar.js:139`, `events.js:451` | Native: typed navigation values plus a `sentinel://` or in-app equivalent; LAN browsers keep hash URLs | UT, UI |
| F-005 | Leaving Settings with unsaved edits asks first (`beforeLeave`); stays on the tab if declined | `main.js:145-148`, `settings.js` (savebar) | Native: confirm sheet on navigate or window close | UI |
| F-006 | Global cluster (right of the bar): Exports button (operator and up, hidden when no jobs), Notifications bell (operator and up), account avatar menu | `bar.js:70-73` | Native: toolbar items | UI |
| F-007 | Account menu variants. Auth off: "Sign-in is off — Anyone who can reach this address has full access." plus "Turn on sign-in" (admin). Trusted-network bypass: "Local network — Opened without signing in — this network is trusted." plus "Sign in". Person session: name, role, "2FA on", "Your account", (admin) "Pair a TV or screen" and "Users & security", "Sign out". Device session: name or "This device", "Sign out this device" only | `bar.js:146-172` | Native: menu with the same items and wording | UI |
| F-008 | Server unreachable at boot: card "Can't reach the server" with the error and a Retry button | `main.js:207-214` | Native: failure screen that also covers "bundled backend failed to start" (see M-004) | UI |
| F-009 | Cached shell with `auth_enabled && via == anon` goes to sign-in | `main.js:195` | Native: signed-out state shows the sign-in screen | UI |
| F-010 | Limited session (admin who must enrol 2FA, `limited: true`): app opens the forced 2FA dialog that cannot be dismissed until 2FA is on; every other API returns 403 `2fa_required` | `main.js:196,200`, `web/js/account.js:41-170`, `app/auth_api.py:93,134-135` | Native: modal, non-dismissable | UT, UI |
| F-011 | Keyboard-shortcut reference overlay: opens on `?` from any authenticated page (not in a text field or over a modal); closes on Esc or `?`; text "Works on any Live or Playback screen." and "On the Overview (Channel-zero), B bookmarks every camera at once." | `main.js:22-28`, `web/js/ui.js:338-392` | Native: Help menu item plus the same `?` key; content is regenerated from the real bindings (see B-003) | UI, SS |
| F-012 | Toasts: kinds `ok` and `bad`, default 4200 ms, optional click action; event notifications via `notify()` with thumbnail and click action | `ui.js:213-262` | Native: in-app banner or notification centre item | UI |
| F-013 | Modal dialogs: confirm (danger variant), bookmark editor (title, note, severity), focus trap, Esc closes | `ui.js:269-332` | Native: sheets and alerts | UI |
| F-014 | Theme: Auto follows the OS; Dark; Light. Applies on every screen | `main.js:30-41`, `settings.js:300` | Native: follows macOS appearance by default plus the same 3-way override | UI, SS |

### F.2 Sign-in page (`/login`, `login.html` + `login.js`)

| ID | Item | Source | Mac approach | Verification |
|---|---|---|---|---|
| F-020 | Password step: title "Sign in to Sentinel Eye"; fields Username, Password; checkbox "Keep me signed in on this device" (checked by default in TV mode); button "Sign in"; empty field error "Enter your username and password."; server errors shown inline (401 "Wrong username or password", 429 "Too many attempts; try again in N s") and the password is selected | `web/js/login.js:33-65`, `app/auth_api.py:211-227` | Native: sign-in screen; stores the session in Keychain (M-008) | UT, UI |
| F-021 | Two-factor step: title "Two-factor code", lead "The 6-digit code from your authenticator app.", 6-digit input (`maxlength 7`), button "Verify"; "Lost your phone? Use a recovery code" swaps to "Use a recovery code" with placeholder `xxxx-xxxx`; "Start over". An expired challenge (401 text containing "start again") returns to the password step with the message | `login.js:67-97`, `auth_api.py:235-257` | Native | UT, UI |
| F-022 | "Pair this device instead" button and hint "For a TV or a shared screen — show a code here and approve it from your phone." | `login.js:43-44` | N/A for the Mac app's own sign-in (a Mac signs in with a password). Phones and TVs still get this page from the backend | UI (web, unchanged) |
| F-023 | Pairing screen (TV side): title "Pair this device", QR code to `/pair?code=XXXX-XXXX`, large code, countdown "Waiting for approval · expires in m:ss", polls `pair/poll` every 3 s, "Sign in with a password instead". Expired: "That code expired / Codes last 10 minutes." with "Get a new code". Start fails (for example 429 "Too many pairing codes from this device; wait a few minutes") shows the error and "Back to sign in" | `login.js:99-147`, `app/auth.py:638-652` | N/A in the Mac app (it never pairs itself). Backend serves it to TVs unchanged | MR (TV) |
| F-024 | Already signed in (session) or sign-in off: `/login` redirects straight to `next` (validated by `safeNext`, same-origin path only, else `/`) | `login.js:149-157`, `web/js/api.js:15-26`, `tools/test_safenext.mjs` | Native: signed-in app skips sign-in; `safeNext` rule N/A (no redirects) but LAN pages keep it | UT |
| F-025 | `?pair=1` or TV mode opens the pairing step first | `login.js:156` | N/A (web only) | n/a |
| F-026 | Sign-in rate limit surfaced as 429 with `Retry-After` and message "Too many attempts; try again in N s" (5 free failures, then 1, 2, 4 … s, cap 15 min) | `app/auth.py:771-805`, `auth_api.py:194-197` | Native: show the countdown, disable the button until it elapses | UT, UI |

### F.3 TV Pair page (`/pair`, `pair.html` + `pair.js`)

| ID | Item | Source | Mac approach | Verification |
|---|---|---|---|---|
| F-030 | Approve form (admin person session): title "Pair a TV or screen", lead "Enter the code the TV or screen is showing on its sign-in page.", fields Code (`XXXX-XXXX`, prefilled from `?code=`), "Name it" (max 64, placeholder "Living room TV"), access cards "Watch live / Live cameras only" (viewer, default) and "Watch and review / Also playback, events and exports" (operator), button "Approve". Empty field error: "Enter the code and a name for the device." Server errors inline (404 "That code is wrong or has expired; get a new one on the TV") | `web/js/pair.js:12-46`, `app/auth.py:655-666` | Native: admin screen "Approve a pairing code" (M-012) | UT, UI |
| F-031 | After approval: "<name> is paired — It opens Sentinel Eye by itself in a few seconds. Rename or remove it any time in Settings → Security & sign-in." plus "Back to Sentinel Eye" and "Pair another" | `pair.js:48-53` | Native: confirmation state with the same actions | UI |
| F-032 | Sign-in off: "Sign-in is off — Every device can already open Sentinel Eye. Turn sign-in on in Settings → Security & sign-in to pair devices." with "Open Settings". Not signed in (or bypass): goes to sign-in. Signed in but not an admin person: "Ask an admin — Only an admin can pair a new device." | `pair.js:55-67` | Native: same three states | UI |
| F-033 | Pair codes: 8 characters from `ABCDEFGHJKMNPQRSTUVWXYZ23456789`, shown `XXXX-XXXX`, valid 600 s, max 5 outstanding per IP, device session lasts 365 days; approved role is viewer or operator, never admin | `auth.py:21-23,638-684`, `auth_api.py:437-447` | Backend | UT |

### F.4 Account (`#/account`, also `#/settings/account`)

| ID | Item | Source | Mac approach | Verification |
|---|---|---|---|---|
| F-040 | Account page states: sign-in off ("Sign-in is off", admin sees "Turn on sign-in / Set up"); trusted network ("Trusted network … with <role> access", "Sign in"); device ("<label> — Paired screen · <Role>", nothing else); person (full page) | `account.js:346-374` | Native | UI, SS |
| F-041 | Profile card: avatar, username, "<Role> · signed in <ago> · 2FA on", Edit. Editor: picture styles Initial (colour choices), Designed (presets), Photo (file chooser, cropped square and downscaled client side to a ~256 px JPEG, max 400 000 bytes server side); username change needs the current password (`PATCH /api/auth/profile`); save order is rename first then avatar; toast "Profile updated" or "Nothing to change" | `account.js:231-344`, `app/auth.py:324-346`, `web/js/avatar.js` | Native: avatar editor; image downscale in Swift | UT, UI |
| F-042 | Change password: Current, New (min 10 chars, show/hide), button "Update password"; note "Keeps this session, signs your other devices out."; toasts "Enter your current password", "The new password needs at least 10 characters", "Password updated — your other devices were signed out." | `account.js:363-369,427-438` | Native | UT, UI |
| F-043 | Two-factor: Not set up (button Set up) / enrol (QR + secret in groups of 4 + 6-digit code, Turn on) / recovery codes shown once with Copy and Download (`sentinel-eye-recovery-codes.txt`) and "I saved them" / On (Manage: password, "New recovery codes", "Turn off" with confirm "Turn off two-factor authentication? Signing in will only need your password."). Admin with `require_2fa_admin` cannot turn it off (409 "Two-factor authentication is required for admins") | `account.js:376-397,439-464`, `auth_api.py:337-385` | Native: QR rendered natively; recovery-code export via save panel | UT, UI |
| F-044 | "Signed in on": this person's sessions (device icon, "Chrome on Mac"-style name, "This device", "Active now" / "Last active …", IP), per-row "Sign out", "Sign out everywhere else" when more than 1 other; admin also sees paired screens with "Remove" | `account.js:399-411,465-475`, `auth_api.py:388-409` | Native: also supplies the session-management admin view (M-013) | UI |
| F-045 | "Sign out" (this browser) and device variant "Sign out this device"; after sign-out the page goes to `/login` | `account.js:220,421`, `bar.js:168-171` | Native: clears Keychain session, returns to sign-in | UI |

### F.5 Live

| ID | Item | Source | Mac approach | Verification |
|---|---|---|---|---|
| F-050 | Camera grid in 9 layouts (`1x1 2x2 3x2 3x3 4x3 4x4 1+5 1+7 2+8`); default from `display.layout`; changed from the bar's layout picker (persists via `PUT /api/display`, operator and up) | `web/js/live.js:254`, `app/settings.py:11,112`, `web/js/layouts.js` | Native | UT (layout math), UI, SS |
| F-051 | Paging: Previous/Next page, page indicator, auto-rotate pages every `rotate_seconds` (0 off, else 10..600) with pause/resume button; only when cameras exceed one page; Left/Right keys page | `live.js:340-343,1226-1227`, `settings.py:116,146-151` | Native | UT, UI |
| F-052 | Arrange mode (E key or button): drag a camera onto another to reorder; toast "Drag a camera onto another one to change the order."; "Finish arranging (E or Esc)"; saves `display.order` | `live.js:255,620,1225-1228` | Native: drag and drop | UI |
| F-053 | Quality: Auto (HD for large tiles and Focus, SD for small), Always SD, Always HD; per-tile quality toggle; `main_codec` h264 (server converts H.265) or passthrough. HEVC failure falls back with toast "This browser could not play H.265, so HD now uses a converted H.264 stream." and sets the HEVC-broken flag | `live.js:358,461`, `web/js/tile.js:13-22`, `settings.py:113-114` | Native: AVFoundation/VideoToolbox decode path; **HEVC decode stalls on the user's DVR via VideoToolbox per AGENTS.md**, so default to the server-converted H.264 | MR |
| F-054 | Fit (Letterbox) vs Fill (crop) toggle, this session only; default from `display.fit` | `live.js:95-104,360`, `settings.py:115` | Native | UI |
| F-055 | Focus (large) view: click or press 1-9 on a tile; header with name, Esc "Back to all cameras", Left/Right previous/next camera, quality, fullscreen, snapshot, bookmark, replay, "Open this camera in Playback" (locked toast for viewers), picture adjustments, More | `live.js:726-741,1201-1216,1230` | Native | UI, SS |
| F-056 | Zoom and pan in tiles and Focus: wheel, trackpad pinch, drag to pan, double-click toggles zoom, keys `+` `-` `0`, minimap and zoom HUD; max 8x | `web/js/zoom.js`, `web/js/zoomhud.js`, `live.js:1207-1209` | Native: trackpad magnify, scroll, drag | UT (transform math), UI |
| F-057 | Snapshot: "Save snapshot (S)" writes a JPEG at `display.snapshot_quality` (0.5..1, default 0.92); with no picture yet toast "No picture to save yet." | `live.js:761`, `settings.py:123`, `tile.js` | Native: save panel or Downloads | UI |
| F-058 | Bookmark this moment (B), operator and up: dialog for title, note, severity (info, warning, critical); toast "Bookmark saved." On the Overview (channel zero) bookmarks every camera: "Bookmark saved on every camera."; viewer gets toast "Your account can't add bookmarks" | `live.js:983-1011`, `ui.js:295-332`, `server.py:581-596` | Native | UT, UI |
| F-059 | Instant replay (button in Focus; viewers allowed within the last 120 s): overlay "Instant replay", starts 15 s ago at 1x, Space play/pause, Home start over, Esc back to live, double-click toggles fill; errors "Instant replay: <msg>" or "Instant replay unavailable: <reason>" | `live.js:1034-1100,1192-1200`, `server.py:926-938,943` | Native: uses the playback WebSocket (W-001) | UI, MR |
| F-060 | Live filters ("Picture adjustments", L0): presets Off, Night lift, Shadow & haze lift, Sharpen, Backlight/WDR, Extreme lighting (Retinex), Rain/snow reduction, Custom; starting preset from `display.enhance_default_preset`; group open state and custom preset remembered (L-009, L-010); "Live filters active" badge | `web/js/enhance.js:221-253`, `web/js/enhancePanel.js`, `settings.py:126` | Native: Core Image or Metal pipeline reproducing each preset's parameter set | UT (parameter table), SS, MR |
| F-061 | Event badges on tiles (motion, line, intrusion, tamper, videoloss) from `GET /api/timeline/events` polled every 4 s for the last 20 s, **operator and up only**; bookmarks never badge | `live.js:71,939-957` | Native | UI |
| F-062 | New-event toast "Motion at <camera>, just now": starts after Live opened, 1 per camera per minute, 1 per 15 s overall; click opens that camera in Focus | `live.js:959-985` | Native: in-app banner; macOS notifications are optional (open question Q-9) | UI |
| F-063 | Recorder health notice under the bar (polls `/api/status` every 15 s while visible): "The recorder rejected the saved sign-in. Sentinel Eye has stopped logging in so the recorder doesn't lock the account." (+ "Ask an admin to fix it." for non-admins; admin gets "Try again" and "Settings") or "Can't reach the recorder. Cameras and recordings come back on their own once it's reachable again." (admin gets "Status"); dismissible per session; suppressed on Live when every tile is streaming | `web/js/recorderNotice.js:1-81`, `live.js:76-79` | Native: same states and wording | UT (state mapping), UI |
| F-064 | Overview (channel zero): full-screen multi-camera picture replacing the grid, toggled by one button on this device; off by default except TV mode | `live.js:51-56,91-94,253,1247-1254`, `main.js:92-94` | Native: toolbar toggle; preference in UserDefaults (L-005) | UI, MR |
| F-065 | Full-screen wall with auto-hiding chrome; Exit button; `F` toggles | `live.js:150,1229`, `live.js:1175-1178` | Native: macOS full screen (View menu, Ctrl-Cmd-F) | UI |
| F-066 | TV mode (per browser): large remote-friendly UI, starts on Overview, keeps screen awake (wake lock), own theme/quality/layout, Back/Play keys | `main.js:43-94`, `live.js:1180-1300`, `web/js/tvnav.js` | N/A for the native app (see NA-012); remains in the web UI for TVs | n/a |
| F-067 | Empty states (Live). No recorder and admin: "No cameras yet — Add your recorder's address to start watching." with "Add recorder" (opens the first-run wizard) and "Open settings". No recorder and not admin: "No recorder yet — An admin needs to connect the recorder before the cameras show up here." Recorder but no enabled channels: "No cameras yet — Add or enable channels to start watching." (admin gets "Manage channels") | `live.js:120-143` | Native: same copy | UI, SS |
| F-068 | First-run wizard: Welcome ("No account, no cloud — this runs entirely on your own network. First, let's connect it to your Hikvision DVR or NVR."), Connect (host, username default `admin`, HTTP port default 80, password), Testing ("Reaching <host>… Checking credentials, then listing channels"), Done ("Found N channel(s)", first 3 listed, "+N more", "No channels responded — you can still continue and add them from Settings."), button "Go to Live". Uses `POST /api/discover` then saves settings; Esc closes unless testing | `web/js/onboarding.js` | Native: first-launch setup assistant | UI, MR |
| F-069 | Camera-count and health pills in the bar; unreachable/rejected states reflected | `live.js` (`_healthHTML`, `countLive`), `recorderNotice.js` | Native | UI |

### F.6 Playback

| ID | Item | Source | Mac approach | Verification |
|---|---|---|---|---|
| F-070 | Operator and up only. No enabled cameras: "No cameras — Enable a channel in Settings first." with "Open settings" | `main.js:18`, `web/js/playback.js:125-131` | Native | UI |
| F-071 | Up to 4 cameras at once (the recorder allows 4 playback sessions), camera chips in `display.order`; deep link `#/playback/<id>/<epoch>`; default start 180 s ago | `playback.js:29,41-52,100-107` | Native | UT, UI |
| F-072 | Day stepper (previous/next day) and a calendar/date-time picker in recorder-local time showing which days have recordings (`GET /api/timeline/coverage`) | `playback.js:138-141`, `web/js/datepicker.js:104` | Native: date picker with coverage dots | UT, UI |
| F-073 | Transport: Play/Pause, previous/next frame, back/forward 10 s, previous/next event, "Jump to now" (live edge) | `playback.js:155-164` | Native | UI |
| F-074 | Speeds `0.125 0.25 0.5 1 2 4 8 16` (bar shows 0.5, 1, 4, 16 plus "More speeds"); capped by the recorder budget: sum of session speeds at most 16 (1 camera 16x, 2 cameras 8x, 3-4 cameras 4x); toast "Playing at N× — the recorder can't go faster with N cameras." | `playback.js:23-27,144-145,414` | Native; budget rule is also enforced server-side | UT |
| F-075 | Master clock: all panes show the newest frame at or before one time T, strict sync, buffering while a pane lags | `web/js/masterclock.js`, `docs/SPEC.md` 7.2, `tools/test_masterclock.mjs` | Native: reimplement and port the test vectors | UT |
| F-076 | Timeline: coverage plus event lanes (motion, line cross, tamper, video loss, bookmark), wheel/pinch zoom anchored at cursor, drag to pan, click to seek, keys `←/→` (step), `PageUp/PageDown` (half span), `+/=` and `-/_` zoom; zoom buttons; legend | `web/js/timeline.js:195-280`, `playback.js:176-189` | Native: Canvas or SwiftUI Charts-free custom view | UT (geometry), UI, SS |
| F-077 | Skip empty (S): while playing, jump over stretches with no motion, line crossing, tamper or bookmark on the selected cameras; toasts "Skipped <len> with no events." and empty-range message; persisted (L-011); 8 s grace after a deliberate seek | `playback.js:182,1112-1185`, `web/js/eventspans.js`, `tools/test_eventspans.mjs` | Native: port `eventspans` logic | UT |
| F-078 | Previous/next event (`[` and `]`): seeks a few seconds before the nearest event; toasts "No earlier events on the selected cameras." / "No later events on the selected cameras." / "No later recorded events yet." | `playback.js:1083-1105` | Native | UT, UI |
| F-079 | Bookmark here (B) and Bookmarks list (L): list, edit (title, note, severity, `PATCH`), delete (confirm), toasts "Bookmark updated.", "Bookmark deleted.", "Could not update the bookmark"; edit/delete allowed for the author or an admin (server returns 403 otherwise) | `playback.js:1255-1277`, `web/js/bookmarks.js:55-180` | Native | UT, UI |
| F-080 | Export clip screen: preview still, Trim bar (drag handles, arrow keys nudge 1 s, exact start/end), packages "Signed evidence package" (default; mp4 + `manifest.json` + `signature.json` + `verify.html`, Ed25519) and "Plain MP4"; estimate "Takes about N s/min"; more than 2 h shows "Up to 2 hours per export" and disables Export; overwrite warnings; "Add to clips, keep trimming" builds a multi-cut list ("Clips N", "Clear all", per-row remove, "Export all (N)"); cancel button; status "Export continues in the background — it downloads when ready." | `playback.js:1280-1560`, `server.py:669-703` | Native: save panel receives the download from `GET /api/export/{id}/download` | UT, UI, MR |
| F-081 | Export constraints (server): 1..N channels from enabled list; end after start; maximum 2 h (422 "Clips are limited to 2 hours per export for now"); 429 when `MAX_ACTIVE_JOBS` queued; 503 when recorder blocked or clock unknown; stream copy only, no re-encode | `server.py:669-703`, `app/export.py` | Backend | UT (`tools/test_export.py`) |
| F-082 | AI frame enhancer button (pause first; disabled while playing): sends 1..11 decoded frames and optional ROI; popup shows original and enhanced side by side with the **ENHANCED** label ("ENHANCED — reconstructed detail, not the original recording. An investigative lead, not evidence."), "Save result" (`frame_ENHANCED_<job>.png`), "Save the original frame", mode (Auto, Face priority, Plate & text, General), fidelity slider 0..1, region select, optional "Read text" (OCR) with plate-only option; toast "No decoded frame available to enhance yet." Provenance rule: the original is always kept alongside and the label is always on screen | `playback.js:663,1044-1051`, `web/js/enhancePopup.js:9-11,98-138,544-551`, `server.py:785-897`, `docs/SPEC.md` 7.8 | Native: popup reproducing the layout; frames sent as base64 PNG | UT, UI, SS, MR |
| F-083 | Time label honesty: "≈" prefix and tooltip "Approximate time — no clock calibration covers when this was recorded. The clock in the picture is the reference." when `time_source` is `anchor`; pre-roll frames (before `display_from`) labelled with their true time; a paused seek lands on the requested frame | `playback.js:1029-1042`, `server.py:910-923`, AGENTS.md "Keyframe pre-roll" | Native: must use the server's labels, never a nearest calibration (`timebase.choose_label`) | UT |
| F-084 | Session pool pill ("The recorder's shared playback-session budget is full") from `GET /api/playback/pool`; pane state "queued" while waiting for a slot (`{"type":"queued"}`) | `playback.js:143,1006`, `server.py:555-558,1021-1022` | Native | UT, UI |
| F-085 | Retention/roll-off notice: footage within 3 days of being overwritten gets a dismissible warning; Export warns "The start of this range has already been overwritten by the recorder." / "The recorder will overwrite this footage …" | `web/js/retention.js:7-15`, `playback.js:1375-1379`, `server.py:545-552` | Native | UT, UI |
| F-086 | Picture adjustments (same presets as F-060) applied to all panes; per-pane Enlarge ("inspect"); fit toggle; fullscreen (F); "More" menu | `playback.js:63,169,539` | Native | UI |
| F-087 | Browser support gate: "Can't play recordings in this browser" with the reason (WebCodecs needs HTTPS or localhost; plain-LAN HTTP loses Playback) | `playback.js:204`, `web/js/wcplayer.js` (`unsupportedReason`), AGENTS.md Gotchas | N/A natively (Mac decodes itself). **Remains true for phones and TVs on plain-HTTP LAN** (open question Q-8) | MR |
| F-088 | Recorder notice on Playback as on Live (F-063); WebSocket close 4403 shows "Your account can't review recordings"; 4401 returns to sign-in; a refusal or 1006 before the first segment is retried up to 30 times while the server calibrates (server intent is 4409, but it is sent before accept so clients see a refused handshake) | `wcplayer.js:114-130` | Native | UT, UI |

### F.7 Events (search)

| ID | Item | Source | Mac approach | Verification |
|---|---|---|---|---|
| F-090 | Operator and up. Filters: cameras (checkboxes in `display.order`, at least one stays on, "Select all"), event types as chips (Motion, Line cross, Tamper, Video loss, Bookmark; `line` also queries `intrusion`; at least one stays on), range presets Today (recorder-local midnight), 24h (default), 7d, Custom (From/To pickers, "The end has to be after the start.", "Show events") | `web/js/events.js:18-29,77-141,203-232` | Native: sidebar filters | UT, UI |
| F-091 | Results: newest first, 200 per page, keyset paging with `before=<start_utc>,<id>`; infinite scroll plus "Load more"; footer "N shown · that's all" or "M of N loaded match"; results cached for the session | `events.js:234-292,366-377` | Native | UT, UI |
| F-092 | Card or list view with "Show thumbnails" switch (persisted L-008): thumbnail from `GET /api/timeline/events/{id}/thumbnail` (max 2 in flight), kind badge, duration, camera, when ("Today · 23:50:28", "Yesterday · …", "Oct 1 · …"), bookmark title, roll-off tag ("Footage overwritten" / "Overwritten <phrase>") | `events.js:306-364,418-433` | Native | UI, SS |
| F-093 | Search box filters the loaded rows (all words must match camera, kind, bookmark title/note/author, time); `/` focuses it; Esc clears it | `events.js:173-180,334` | Native: toolbar search field; also Cmd-F (K-018) | UI |
| F-094 | Per-row actions: Open in Playback (starts 3 s before; disabled with "This camera is not enabled"), Delete bookmark (confirm "Delete bookmark? This removes the bookmark and its marker from the timeline. This can't be undone."). The button is shown to every operator although the server only allows the author or an admin (see B-006) | `events.js:339-341,435-452` | Native: show Delete only when the account may use it | UI |
| F-095 | Event preview popup: plays the clip (event span padded 2 s, or 4 s either side of an instant) with Restart, "Download clip" (**plain** package export, click again to cancel), "Open in playback"; status text Connecting…, Waiting for a recorder session…, Playing, Paused, End of clip, Error | `web/js/eventPreview.js:13-135` | Native; note the quick download is `plain`, not signed (open question Q-6) | UI, MR |
| F-096 | Export CSV: every event matching the filters, newest first, up to 100 000 rows, recorder-local and UTC columns; toast "Exporting events as CSV — the download starts in a moment."; unknown clock: "The recorder's clock isn't known yet — try again shortly."; formula-injection guard on cells | `events.js:294-304`, `server.py:432-506` | Backend; Native save panel | UT (`tools/test_events_api.py`), UI |
| F-097 | Empty states: "No events — Nothing in this range for these cameras and types. Try a wider range, or turn more of them on." and, when a search text matches nothing, "No matches — Nothing loaded matches “<text>”."; "Searching…" while loading | `events.js:395-403` | Native: same copy | UI, SS |
| F-098 | Narrow window: filters become a sheet behind a "Filters" button with a count badge | `events.js:144-196` | Native: collapsible inspector | UI |

### F.8 Exports panel (global)

| ID | Item | Source | Mac approach | Verification |
|---|---|---|---|---|
| F-100 | Exports button appears when the server knows any job; badge shows number in progress; popover "Exports" lists newest first with camera names, range (recorder time), operator, state text, progress bar, Download (done and not expired), Cancel (queued or running); footer "Exports run one at a time and are kept for 2 hours."; empty: "No exports yet. Make one from Playback." | `web/js/exportsTray.js:23-136`, `web/js/exportjobs.js`, `tools/test_exportjobs.mjs` | Native: toolbar popover | UT (`exportjobs` wording), UI |
| F-101 | Poll cadence: 2 s while any job is queued or running, else 30 s, none while hidden; toast "Export ready — <what>" (click downloads) or "Export failed — <what>" when a seen active job finishes | `exportsTray.js:15,40-65` | Native | UT |
| F-102 | Cancel: `DELETE /api/export/{id}` releases the recorder session and removes partial files; 404 unknown, 409 "That export has already finished (<state>)" | `server.py:721-730` | Backend | UT |
| F-103 | Signing key shown (fingerprint in groups of 4, SHA-256 of the Ed25519 public key, Copy) in Settings → Status (admin) or This device (operator) | `settings.js:340-346,491-506`, `server.py:713-718` | Native | UT, UI |
| F-104 | Exports are stream copy plus signed manifest and `verify.html`; downloads kept 2 h; never change the manifest format without asking | AGENTS.md Security rules, `app/export.py`, `app/export_assets/verify.html` | Backend, unchanged | UT |

### F.9 Notifications (bell)

| ID | Item | Source | Mac approach | Verification |
|---|---|---|---|---|
| F-110 | Bell (operator and up): popover "Notifications" shows the 6 newest events from the last 24 h (kind, camera, "just now / N minutes ago"), each opens `#/playback/<cam>/<epoch>`; "See all in Events"; empty "Nothing in the last 24 hours."; error shows the message; dot lights when something is newer than the last time it was opened (L-004) | `bar.js:97-144` | Native | UI |
| F-111 | Viewers get no bell and no event data (the events API is operator-gated) | `bar.js:71`, `live.js:944` | Native: hide bell for viewers | UI |

### F.10 Settings (admin sees 7 tabs plus Account; others see "This device")

| ID | Item | Source | Mac approach | Verification |
|---|---|---|---|---|
| F-120 | Tabs for admins: Recorder connection, Cameras & channels, Display & layout, Channel-zero overview, Enhancement, Status, Security & sign-in, plus Account. Non-admins (viewer, operator, device): only "This device" (+ Account). Phone layout shows a section list first | `web/js/settings.js:13-23,36,105-109` | Native: Settings window with sidebar | UI, SS |
| F-121 | Save bar: edits are a draft; Save validates, shows field errors, PUTs the whole settings, toast "Settings saved." or "Settings saved. Streams are restarting…"; Security and Account tabs save immediately and have no save bar | `settings.js:58,71-100,139-141,646` | Native | UT (validation), UI |
| F-122 | Validation messages: host "Enter the IP address of the recorder or camera." / "Use just an address like 192.0.2.10 (no http://, port or path)."; ports "A port between 1 and 65535 (usually 554)" / "(usually 80)"; username "Enter the username."; fps "0.5–120 or empty for auto"; paths "No spaces" | `settings.js:72-98` | Native: same rules as the server (`settings.py` validators) | UT |
| F-123 | Recorder connection tab: Host, RTSP port (default 554), HTTP port (default 80), Username, Password ("•••••••• saved — type to replace"), Stream Encryption switch with verification code (max 16 chars, show/hide, "stored only on this computer"), "Test connection" with channel and SD/HD choice ("Not tested yet this session"; result shows codec, size, fps, encrypted), banner for the lockout breaker with "Try again" (F-063) | `settings.js:195-224,167-193` | Native: password and code fields back onto Keychain (M-008) | UT, UI, MR |
| F-124 | Cameras & channels tab: table (enabled switch, channel number, name max 60, SD fps, HD fps, move up/down, Test, More, remove), advanced paths (SD, HD, Recordings override, "Picture shape": Automatic, Widescreen 16:9, Standard 4:3, Exactly as sent), "Detect channels" (`POST /api/discover`: "Found N channel(s)", "Add N missing", "Use the recorder's names for N existing channels", "No channels responded. Check the connection settings first."), "Add channel", "Use measured fps"; empty "No channels yet — add one, or detect them from the recorder." | `settings.js:243-292` | Native | UT, UI, MR |
| F-125 | Display & layout tab: Theme, Picture (Fit/Fill), TV mode switch (this browser) and TV appearance, layout grid, "Auto-rotate pages" (Off, 10, 15, 30, 60 s), streaming quality and codec options, "Hide controls after" slider 1..10 s, "Snapshot quality" slider 0.5..1, Keyboard shortcuts "Show" | `settings.js:294-318` | Native; TV rows N/A (NA-012) | UI |
| F-126 | Channel-zero overview tab: switch, stream path (blank = `/Streaming/Channels/1`), "Test channel-zero" | `settings.js:227-240` | Native | UT, UI, MR |
| F-127 | Enhancement tab: Starting preset, Starting mode (Auto, Face priority, Plate & text, General), Starting fidelity slider 0..1 (0.5 recommended), AI models: pairing combos, Upscaler, Face restoration, Reading text lists with state (Ready, Downloading N%, Not installed with reason, Download button with size), Tesseract status; note about `data/models` and `tools/install_enhance_deps.sh` | `settings.js:348-417`, `server.py:811-836` | Native: **AI enhancer is native-backend only and not in Docker; the bundled app must either ship its Python dependencies or show the "Not installed" state** (open question Q-7) | UT, UI |
| F-128 | Status tab (polls `/api/status` every 3 s): Recorder rows (Connection, Recorder's clock `UTC±hh:mm`, Live events, Event history, Recording index, Oldest recording, Daily clean-up, per-camera clock calibration Accurate/Approximate/Failed/Not measured yet) and Video engine (running or "not responding", per-stream table Camera, Stream SD/HD/HD (H.264), State Streaming/Connected/"Idle (starts when watched)", Viewers); "Not set up — Add the recorder in Recorder connection first." | `settings.js:419-531` | Native | UT (formatting), UI |
| F-129 | This device tab (non-admin): TV mode switch, TV appearance, Keyboard shortcuts, and for operators the "Evidence signing key" card | `settings.js:330-338` | Native: only the signing key and shortcuts apply | UI |

### F.11 Security & sign-in sub-menus (Settings → Security & sign-in, admin only)

| ID | Item | Source | Mac approach | Verification |
|---|---|---|---|---|
| F-140 | Sign-in off: "Turn on sign-in" card (first admin: Username default `admin`, Password at least 10, Password again; confirm "Turn on sign-in? Every device will need to sign in (or be paired). You'll stay signed in here as <user>."). Creating the first account via `POST /api/auth/admin/users` while no accounts exist makes it an admin and signs the caller in (`bootstrap_admin`, atomic) | `web/js/security.js:53-76`, `auth_api.py:463-474` | Native: this is also how the Mac app turns sign-in on for LAN (M-006) | UT, UI |
| F-141 | Accounts: table (avatar, username, "you" badge, Role select, 2FA badge, Last active, Set password, Reset 2FA (confirm), Enable/Disable, Delete (confirm "They are signed out everywhere. Their bookmarks keep their name.")), "Add account" form (username, role, password at least 10) | `security.js:85-117,145-172` | Native | UT, UI |
| F-142 | Paired devices: table (name, role viewer/operator, last active, Rename, Remove (confirm "It stops showing the cameras right away and has to be paired again.")), "Approve a pairing code" link, "None yet." | `security.js:96-121,173-183` | Native: native pairing-approval screen (M-012) | UI |
| F-143 | Signed-in sessions: list (user or device label, browser name, "this device", IP, last active, "remembered"), per-row "Sign out" except current | `security.js:102-123,184` | Native: native session-management screen (M-013) | UI |
| F-144 | Sign-in rules: "Require two-factor for admins"; "Sign-in lasts (hours of inactivity)" 1..720 (default 12); ""Keep me signed in" lasts (days)" 1..365 (default 30) | `security.js:124-130`, `app/auth.py:724-731` | Native | UT, UI |
| F-145 | Network access: trusted networks (CIDRs, one per line; empty = everyone signs in), "They get" Viewer or Operator (never admin), Reverse proxies list, warning if a trusted network includes loopback (`config_warnings`); single "Save sign-in rules and network access" | `security.js:131-139`, `auth.py:703-747` | Native: see M-006 and Q-3 for how this interacts with LAN mode | UT, UI |
| F-146 | Activity log: last 100 events (kept 90 days): When, Who, What (label map), From. The label map lacks labels for `bookmark.update`, `events.export_csv`, `export.cancel` (shown as raw action ids; see B-007) | `security.js:11-21,106-107,140-141`, `auth.py:26,752-766` | Native: add the missing labels | UT, UI |
| F-147 | Dialog "New password for <user>" (admin sets another account's password; min 10; "They're signed out everywhere and use this from now on.") | `security.js:196-216` | Native | UI |

### F.12 AI enhancer (summary row set; details in F-082, F-127, R-027..R-033, S-029..S-034)

| ID | Item | Source | Mac approach | Verification |
|---|---|---|---|---|
| F-150 | Provenance (non-negotiable): output always carries the ENHANCED label; original frame always kept and downloadable | AGENTS.md Security rules, `enhancePopup.js:11,122,138` | Native: the same two guarantees, asserted by UI test | UI |
| F-151 | Jobs: `POST /api/enhance` returns `job_id`; poll `GET /api/enhance/{id}`; `result` and `source` PNGs; optional OCR; model download is admin only (`POST /api/enhance/models/download`); body limit 25 MB per frame, 11 frames max (413 beyond) | `server.py:753-897` | Backend | UT (`tools/test_enhance_ai.py`) |
| F-152 | Degradation: when dependencies are missing, show a clear message (503 "Reading text isn't available on this server (missing: X)…"); "Not installed" in model lists | `server.py:889-894`, AGENTS.md Gotchas | Native | UT, UI |

### F.13 Toasts, errors and empty states (cross-screen catalogue)

| ID | Item | Source | Mac approach | Verification |
|---|---|---|---|---|
| F-160 | API error mapping: 401 `auth_required` goes to sign-in; 403 `2fa_required` opens forced 2FA; otherwise the server's `detail` string (or validation messages `field: msg; …`) is shown | `web/js/api.js:31-46` | Native: one error type carrying status, `code`, detail | UT |
| F-161 | Recorder blocked (lockout breaker) 503 text from `recorder_guard.MESSAGE` for thumbnails, export, playback; "The recorder's clock isn't known yet — try again shortly" (503) for playback, export, thumbnails and CSV | `server.py:44,523-528,689-693` | Backend | UT |
| F-162 | Thumbnails fail gracefully (card marked `failed`) | `events.js:429-431` | Native | UI |
| F-163 | Playback/replay states: Connecting…, Waiting for a recorder session…, Playing, Paused, Error with message | `eventPreview.js:76`, `playback.js` pane states | Native | UI |

---

## R — HTTP routes (all 67)

Role = the **gate** role from `ROUTE_ROLES` / `PUBLIC` in `app/auth_api.py:78-104` (first match wins; an unmatched
`/api/` path fails closed to admin; non-API paths need viewer). Where the **handler is stricter** than the gate it is
written as "handler:". With no accounts every request is an admin principal (`via="none"`), so the gate never
refuses. Anonymous requests get 401 `{"detail":"Sign in first","code":"auth_required"}` on `/api/*` and a 302 to
`/login?next=…` elsewhere. Non-GET requests with a cross-site `Origin`/`Referer` get 403 `cross_site`
(`auth_api.py:107-123`); requests without those headers (URLSession) pass. Mac approach for every row is
`Backend` (the bundled server is reused unchanged and the app calls it over loopback) unless stated.

### R.1 `app/server.py` (R-001 to R-034)

| ID | Item | Source | Mac approach | Verification |
|---|---|---|---|---|
| R-001 | `GET /login` — sign-in page (`login.html`), `Cache-Control: no-cache`. Role: public | `server.py:153-156`, `auth_api.py:90` | Backend; LAN browsers only | UT (`tools/test_ws_routes.py` style route table) |
| R-002 | `GET /pair` — approve-a-device page (`pair.html`). Role: public (page); the approve call needs an admin | `server.py:154-156`, `auth_api.py:90` | Backend; LAN browsers only | UT |
| R-003 | `GET /api/settings` — settings with password and key blanked and `has_password`/`has_key` flags. Role: viewer; handler: non-admins get `connection` reduced to `{channel_zero, configured}` (no host, ports, username) | `server.py:224-230`, `settings.py:229-236`, `auth_api.py:79` | Backend; Native Settings reads it, Live reads it for everyone | UT |
| R-004 | `PUT /api/settings` — save whole settings; blank password/key keeps stored value; 422 "Enter the verification code, or turn stream encryption off"; changed connection clears the lockout breaker and reloads playback; changed connection or channels restarts go2rtc; audited with field names only. Role: admin | `server.py:233-261` | Backend | UT |
| R-005 | `POST /api/recorder/retry` — clear the lockout breaker and log in once more; returns `{ok, was_blocked}`. Role: admin | `server.py:264-273` | Backend | UT (`tools/test_recorder_guard.py`) |
| R-006 | `PUT /api/display` — layout, order, quality, fit, theme, rotate, sliders, enhancer defaults, without touching streams. Role: operator (shared layout: everyone's screens change) | `server.py:276-284`, `auth_api.py:80` | Backend | UT |
| R-007 | `POST /api/test` — probe one stream with the draft connection (merges stored secrets); 422 "Enter the recorder's IP address first". Role: admin. Contacts the recorder | `server.py:289-307` | Backend | UT with fake rig; MR |
| R-008 | `POST /api/discover` — list channels and names from the recorder (ISAPI); 400 on `RelayError`. Role: admin. Contacts the recorder | `server.py:310-316` | Backend | UT with fake rig; MR |
| R-009 | `GET /api/status` — go2rtc state, streams, hwaccel, `recorder_auth_failed`. Role: **public**; anonymous gets only `{go2rtc}`; viewer/operator get yes/no `recorder` health (no error strings, no address); admin gets full `recorder` and `playback` blocks | `server.py:319-344`, `auth_api.py:92` | Backend; also the supervisor health probe (M-003) | UT |
| R-010 | `GET /api/timeline/coverage?channel&from_day&to_day` — cached recorded spans per day (recorder-local `YYYY-MM-DD`); 422 on bad dates. Role: operator | `server.py:349-357` | Backend | UT |
| R-011 | `GET /api/timeline/events` — filters `channel[]`, `start_utc`, `end_utc`, `kind[]`, `limit` (1..5000, clamped), `before`/`after` cursor `<start_utc>,<id>`, `order=asc|desc`; bare JSON array, newest first by default. Role: operator | `server.py:360-429` | Backend | UT (`tools/test_events_api.py`) |
| R-012 | `GET /api/timeline/events.csv` — same filters, streamed, max 100 000 rows, recorder-local plus UTC columns; 503 until the recorder clock is known; audited `events.export_csv`. Role: operator | `server.py:432-506`, `auth_api.py:84` | Backend | UT |
| R-013 | `GET /api/timeline/events/{event_id}/thumbnail` — JPEG near the event midpoint, generated on demand and cached (`private, max-age=604800`); 404 unknown event; 503 when recorder blocked, clock unknown or generation fails. Role: operator. May use a recorder playback session | `server.py:509-536` | Backend | UT; MR |
| R-014 | `GET /api/timeline/calibration` — per-channel clock calibration rows. Role: operator. **No UI caller** (X-001) | `server.py:539-542` | Backend; server-only (Mac does not call it) | n/a |
| R-015 | `GET /api/timeline/retention` — per camera, oldest recording (UTC) and days back, or null when not certain. Role: operator | `server.py:545-552`, `auth_api.py:83` | Backend | UT |
| R-016 | `GET /api/playback/pool` — `{busy, limit, units, budget}` of the recorder's playback-session pool. Role: operator | `server.py:555-558` | Backend | UT |
| R-017 | `POST /api/bookmarks` — `{channels:[ourIds], time_utc, title≤200, note≤4000, severity info|warning|critical}`; 422 "No valid channel"; returns `{id, channels, author}`; audited. Role: operator | `server.py:561-596` | Backend | UT |
| R-018 | `GET /api/bookmarks?channel&start_utc&end_utc&limit` (1..1000). Role: operator | `server.py:624-628` | Backend | UT |
| R-019 | `PATCH /api/bookmarks/{id}` — partial edit of title/note/severity. Role: operator; handler: author (by account id) or admin only, else 403 "Only whoever made this bookmark, or an admin, can change it" | `server.py:599-651`, `auth_api.py:85` | Backend | UT |
| R-020 | `DELETE /api/bookmarks/{id}` — same ownership rule; audited. Role: operator; handler as R-019 | `server.py:654-659` | Backend | UT |
| R-021 | `POST /api/export` — `{channels, start_utc, end_utc, package signed|plain}`; 422 on no valid channel, bad times, end not after start, over 2 h; 503 when recorder blocked or clock unknown; 429 when the queue is full; returns `{job_id}`; audited. Role: operator. Contacts the recorder | `server.py:662-703` | Backend | UT (`tools/test_export.py`); MR |
| R-022 | `GET /api/export` — every known job, newest first, with queue position and progress. Role: operator | `server.py:706-710` | Backend | UT |
| R-023 | `GET /api/export/signing-key` — public key and fingerprint. Role: operator. Declared before `{job_id}` on purpose | `server.py:713-718` | Backend | UT |
| R-024 | `DELETE /api/export/{job_id}` — cancel queued or running; 404 unknown; 409 already finished. Role: operator | `server.py:721-730` | Backend | UT |
| R-025 | `GET /api/export/{job_id}` — one job (state, progress, error, `download`, `expires_utc`). Role: operator | `server.py:733-738` | Backend | UT |
| R-026 | `GET /api/export/{job_id}/download` — the finished package file (a `.zip` for signed packages; plain-package file type not verified); 404 not ready or expired; audited `export.download`. Role: operator | `server.py:741-750` | Backend; Native save panel | UT |
| R-027 | `POST /api/enhance` — start an AI enhance job from 1..11 base64 PNG frames (25 MB each), `mode`, `roi`, `weight` 0..1, `upscaler`, `face`; 413 over the body cap; 422 on bad counts; returns `{job_id}`. Role: operator. No recorder contact | `server.py:753-808` | Backend | UT (`tools/test_enhance_ai.py`) |
| R-028 | `GET /api/enhance/models` — every upscaler, face and plate model with state, plus combos and Tesseract. Role: operator | `server.py:811-815` | Backend | UT (`tools/test_enhance_models.py`) |
| R-029 | `POST /api/enhance/models/download` — `{kind, id}`; 404 unknown, 409 engine not ready; audited. Role: operator at the gate; **handler: admin** ("Only an admin can download models", 403). Downloads from GitHub releases, checksum pinned (the one permitted off-LAN call) | `server.py:818-836` | Backend; Native: show only to admins | UT |
| R-030 | `GET /api/enhance/{job_id}` — job state. Role: operator; 404 unknown | `server.py:839-844` | Backend | UT |
| R-031 | `GET /api/enhance/{job_id}/result` — PNG named `frame_<job>_ENHANCED.png`; 404 not ready. Role: operator | `server.py:847-852` | Backend | UT |
| R-032 | `GET /api/enhance/{job_id}/source` — original frame PNG `frame_<job>_source.png`. Role: operator | `server.py:855-860` | Backend | UT |
| R-033 | `POST /api/enhance/{job_id}/ocr` — `{which result|source, region{cx,cy,w,h,angle}, plate}`; returns `{lines, crop, engine}`; 404 / 503 missing dependency / 500. Role: operator | `server.py:863-897` | Backend | UT |
| R-034 | `GET /api/timeline/tz` — `{offset_minutes, ready}` (0 and false until known). Role: operator | `server.py:900-906` | Backend | UT |

### R.2 `app/auth_api.py` (R-035 to R-067), router prefix `/api/auth`

Gate = viewer (`/api/auth/.*`) unless a row says public or admin. Exactly 11 handlers also require a **person
session** (`_account`) and answer 400 "That needs a signed-in account" to bypass, device and no-accounts callers
(`auth_api.py:168-173`): R-039, R-040, R-041, R-043, R-044, R-045, R-046, R-047, R-048, R-049 and R-052. The
`admin/*` handlers (R-053 to R-067) use the plain principal and so work in no-accounts mode, which R-054's
first-admin bootstrap depends on. Because `PUBLIC` short-circuits the gate, a limited session can still reach the
public routes (`/api/status`, login, `pair/*`).

| ID | Item | Source | Mac approach | Verification |
|---|---|---|---|---|
| R-035 | `GET /api/auth/me` — `{auth_enabled, via, role, limited, session_id, user{id,username,kind,label,role,has_totp,avatar}}`. Role: **public** (anonymous gets `via:"anon"`) | `auth_api.py:176-202` | Backend; the Mac app's first call on launch | UT |
| R-036 | `POST /api/auth/login` `{username, password, remember}` — 409 "Sign-in is off" with no accounts; 401 "Wrong username or password"; 429 with `Retry-After`; returns either the session (sets `se_session`) or `{totp_required, challenge}`. Role: public | `auth_api.py:205-227` | Backend | UT (`tools/test_auth_http.py`) |
| R-037 | `POST /api/auth/login/totp` `{challenge, code}` — 6-digit TOTP or recovery code; challenge lasts 300 s; 401 "That sign-in took too long; start again" / "That code isn't right"; 429. Role: public | `auth_api.py:230-257` | Backend | UT |
| R-038 | `POST /api/auth/logout` — revokes the session, clears the cookie, closes its WebSockets. Role: public (works with or without a session) | `auth_api.py:260-268` | Backend | UT |
| R-039 | `POST /api/auth/password` `{current, new}` — min 10 chars (422), 400 "The current password isn't right", 429; signs other sessions out. Role: viewer (limited sessions allowed) | `auth_api.py:271-281`, `auth.py:195-196` | Backend | UT |
| R-040 | `PATCH /api/auth/profile` `{username, password}` — rename; username `[A-Za-z0-9._@-]{1,64}`; needs the password. Role: viewer | `auth_api.py:284-294`, `auth.py:19` | Backend | UT |
| R-041 | `PUT /api/auth/avatar` `{kind initial|preset|photo, color, id, photo(data URL)}` — 422 "That photo couldn't be read"; JPEG or PNG, max 400 000 bytes. Role: viewer | `auth_api.py:297-315`, `auth.py:324-346` | Backend | UT |
| R-042 | `GET /api/auth/avatar/{user_id}` — stored picture (`private, max-age=31536000`); 404 "No photo". Role: viewer (any signed-in principal) | `auth_api.py:318-326` | Backend; Native loads it with the session | UT |
| R-043 | `POST /api/auth/totp/begin` — `{secret, uri}` (`otpauth://` URI), pending 600 s. Role: viewer (limited allowed) | `auth_api.py:337-341` | Backend | UT |
| R-044 | `POST /api/auth/totp/confirm` `{code}` — returns `{recovery_codes}` once; lifts a limited session. Role: viewer (limited allowed) | `auth_api.py:344-350` | Backend | UT |
| R-045 | `POST /api/auth/totp/disable` `{password}` — 409 "Two-factor authentication is required for admins" when the rule is on. Role: viewer (limited allowed) | `auth_api.py:368-375` | Backend | UT |
| R-046 | `POST /api/auth/totp/recovery` `{password}` — new recovery codes; 409 "Turn on two-factor authentication first". Role: viewer (limited allowed) | `auth_api.py:378-385` | Backend | UT |
| R-047 | `GET /api/auth/sessions` — my sessions with `current` flag. Role: viewer | `auth_api.py:388-392` | Backend | UT |
| R-048 | `DELETE /api/auth/sessions/{sid}` — sign out one of my sessions; 404 "No such session". Role: viewer | `auth_api.py:395-402` | Backend | UT |
| R-049 | `POST /api/auth/sessions/revoke-others` — returns `{revoked: n}`. Role: viewer | `auth_api.py:405-409` | Backend | UT |
| R-050 | `POST /api/auth/pair/start` — `{device_code, user_code "XXXX-XXXX", expires_in 600}`; 409 when sign-in is off; 429 after 5 pending from one IP. Role: public | `auth_api.py:414-418`, `auth.py:638-652` | Backend; web TVs only | UT |
| R-051 | `POST /api/auth/pair/poll` `{device_code}` — `{status: pending|expired|approved}`; approved sets a 365-day device cookie. Role: public | `auth_api.py:425-434` | Backend; web TVs only | UT |
| R-052 | `POST /api/auth/pair/approve` `{code, role viewer|operator, label}` — 404 "That code is wrong or has expired; get a new one on the TV". Role: **admin** at the gate; handler also needs a person session | `auth_api.py:437-447`, `auth_api.py:87` | Backend; Native approval screen (M-012) | UT |
| R-053 | `GET /api/auth/admin/users` — person accounts with `last_seen_ts`, `sessions`. Role: admin | `auth_api.py:458-460` | Backend | UT |
| R-054 | `POST /api/auth/admin/users` `{username, password, role}` — **with no accounts it creates the first admin and signs the caller in** (audited `auth.enable`); otherwise creates an account. Role: admin (every request is admin while sign-in is off) | `auth_api.py:463-474`, `auth.py:252` | Backend; Native "Turn on sign-in" (M-006) | UT |
| R-055 | `PATCH /api/auth/admin/users/{id}` `{role, disabled, label}` — disabling signs the account out. Role: admin | `auth_api.py:477-486` | Backend | UT |
| R-056 | `DELETE /api/auth/admin/users/{id}`. Role: admin | `auth_api.py:489-492` | Backend | UT |
| R-057 | `POST /api/auth/admin/users/{id}/password` `{password}` — signs them out except this session. Role: admin | `auth_api.py:495-501` | Backend | UT |
| R-058 | `POST /api/auth/admin/users/{id}/reset-2fa`. Role: admin | `auth_api.py:504-507` | Backend | UT |
| R-059 | `POST /api/auth/admin/users/{id}/revoke-sessions` — returns `{revoked: n}`. Role: admin. **No UI caller** (X-002) | `auth_api.py:510-514`, `web/js/api.js:108` | Backend; Native session screen uses it (M-013) | UT, UI |
| R-060 | `GET /api/auth/admin/devices` — paired devices (`kind=device`). Role: admin | `auth_api.py:517-519` | Backend | UT |
| R-061 | `PATCH /api/auth/admin/devices/{id}` — rename or change role; 404 "No such device" for a person id. Role: admin | `auth_api.py:522-535` | Backend | UT |
| R-062 | `DELETE /api/auth/admin/devices/{id}` — remove a TV. Role: admin | `auth_api.py:538-541` | Backend | UT |
| R-063 | `GET /api/auth/admin/sessions` — every live session with `current`. Role: admin | `auth_api.py:544-547` | Backend | UT |
| R-064 | `DELETE /api/auth/admin/sessions/{sid}` — 404 "No such session". Role: admin | `auth_api.py:550-556` | Backend | UT |
| R-065 | `GET /api/auth/admin/config` — the 6 sign-in config keys plus `warnings`. Role: admin | `auth_api.py:559-562` | Backend | UT |
| R-066 | `PUT /api/auth/admin/config` — partial patch; 422 on unknown key or bad value (see S-037..S-042). Role: admin | `auth_api.py:565-568`, `auth.py:711-737` | Backend | UT |
| R-067 | `GET /api/auth/admin/audit?limit=` — `limit` clamped 1..1000; each row `{ts, actor, action, target, ip, detail}`; kept 90 days. Role: admin | `auth_api.py:571-573`, `auth.py:26,763-766` | Backend | UT |

---

## X — Route / UI-caller cross-check

Callers searched: `web/js/api.js` wrappers **and** direct `getJSON`, `<img src>`, `<a href>`, `location.assign`
and WebSocket URLs in every `web/js/*.js`. Result: every route has a UI caller except X-001 and X-002; **no frontend
call targets a route that does not exist**.

| ID | Item | Source | Mac approach (decision) | Verification |
|---|---|---|---|---|
| X-001 | `GET /api/timeline/calibration` (R-014): no UI caller; calibration is consumed server-side to label frames | `server.py:539`, grep of `web/js` (comments only) | **Server-only**: the Mac app does not call it; it trusts the labels the playback WebSocket sends | n/a |
| X-002 | `POST /api/auth/admin/users/{id}/revoke-sessions` (R-059): wrapper exists, never called | `api.js:108`, `security.js` | **Mac uses it**: per-user "Sign out all sessions" in the native session screen (disable/delete/password-reset already revoke implicitly) | UT, UI |
| X-003 | `GET /api/auth/avatar/{id}` (R-042) is loaded as an image URL, not via `api.js` | `web/js/avatar.js:38` | Mac uses it (authenticated image fetch) | UI |
| X-004 | `GET /api/timeline/events.csv` (R-012) is an anchor download | `events.js:298` | Mac uses it (URLSession download to save panel) | UI |
| X-005 | `GET /api/timeline/events/{id}/thumbnail` (R-013) is an image URL | `events.js:431` | Mac uses it, with the same 2-in-flight cap | UT |
| X-006 | `GET /api/export/{id}/download` (R-026) is an anchor or `click()` in 4 places | `exportsTray.js:86`, `eventPreview.js:123`, `playback.js:1491,1493,1509` | Mac uses it | UI |
| X-007 | `GET /api/enhance/{id}/result` and `/source` (R-031, R-032) are image and download URLs | `enhancePopup.js:580` | Mac uses both (the original must always be fetchable) | UI |
| X-008 | `GET /login`, `GET /pair` (R-001, R-002) are page navigations | `api.js:8`, `bar.js:155,161`, `account.js:354` | **N/A** for the Mac app (native sign-in and approval screens replace them); kept for LAN browsers | n/a |
| X-009 | Static web app: `app.mount("/", NoCacheStatic(web/, html=True))` serves `/`, `index.html`, `css/`, `js/`, `vendor/`, `icons/`, `manifest.json`, `sw.js`, `login.html`, `pair.html`. Role: viewer for non-public paths; `PUBLIC` allow-list: `/login`, `/pair`, `login.html`, `pair.html`, `manifest.json`, `sw.js`, `favicon.ico`, `css/app.css`, `js/(login|pair|ui|api|qr|tvnav|pwa).js`, `vendor/qrcode.js`, `icons/*`, `api/status`, and the 6 public auth calls | `server.py:1107`, `auth_api.py:90-92` | **Server-only** for LAN phones/TVs; the native app never loads it | UT |
| X-010 | Anonymous `GET /api/status` (`{go2rtc}` only) is the Docker health check | `server.py:323-324`, `compose.yaml:29-31`, `run.sh:54` | Mac uses it as the child-process liveness probe (M-003) | UT |
| X-011 | `GET /api/timeline/tz` is fetched only for operators and up, then cached (L-006) | `main.js:201`, `dvrtime.js:30` | Mac uses it | UT |
| X-012 | Frontend calls without a route: none. Checked: every `/api/...` string under `web/js` (grep of `'/api/` and template literals) maps to R-003..R-067 | `web/js/*.js` | n/a | n/a |

---

## W — WebSockets

Both handlers bypass the HTTP middleware and must call `_ws_admit(ws, role)`; the allowlist lives in
`tools/test_ws_routes.py`. `_ws_admit` **accepts and then closes** with **4401** (not signed in) or **4403** (limited
session, or role too low), so the client sees those codes (`server.py:185-194`). Refusals that call `close()`
**before** `accept()` (cross-site `Origin`, unknown channel, not calibrated, bad `/ws` source) become an HTTP 403 at
the handshake: browsers report close 1006 and URLSession a failed handshake, not the code in the source. Tests and
the Mac client must assert only what a client can observe (rows below). A missing Origin is allowed.

| ID | Item | Source | Mac approach | Verification |
|---|---|---|---|---|
| W-001 | `WS /api/playback/ws?channel=<ourId>&start=<ISO8601>&speed=<n>` — DVR playback feed. Admission: **operator**, or **viewer** when `start` is between 120 s in the past and 30 s in the future (instant replay). Observable outcomes: not signed in, accept then close **4401**; role too low or limited session, accept then close **4403**; bad time or speed, accept then close **1008** "Invalid start time"/"Invalid speed"; recorder blocked, accept, JSON `error`, then close. Server-side the code also closes 4404 (unknown or disabled channel), 4409 (not calibrated, clock unknown) and 1008 (cross-site origin) before accepting, which a client sees as a **handshake refusal (HTTP 403)**; treat a refusal before the first message as "not ready, retry" (the web client does this up to 30 times). Speeds only from `NICE_SPEEDS` | `server.py:926-960,962-980` | Backend; Native client decodes (see M-020 for the HEVC risk) | UT (`tools/test_ws_routes.py`, `test_playback_session.py`), MR |
| W-002 | Client to server (JSON text): `{"type":"seek","t":ISO,"scale"?}` (operator, or viewer when within the replay window), `{"type":"speed","scale":n}` (operator only), `{"type":"hold"}` and `{"type":"resume"}` (any role; back-pressure, never moves time). Invalid or non-object messages are ignored | `server.py:983-1017` | Native: same | UT |
| W-003 | Server to client (JSON text): `{"type":"queued","busy","limit"}` when waiting for a slot; `{"type":"playing"|"segment", codec hevc/h264, time_source calibration/anchor, approx, display_from, first_utc, bound_s}` (`playing` also carries `scale`); `{"type":"feed","scale","hold","refused"?}` answers speed/hold/resume; `{"type":"error","message"}` | `server.py:909-923,1019-1042` | Native | UT |
| W-004 | Server to client (binary): byte 0 = 1 keyframe / 0 delta; bytes 1-8 = recorded UTC epoch seconds, float64 big-endian; bytes 9+ = Annex-B NAL data with start codes, fed straight to the decoder | `server.py:911-915,1041-1042` | Native: AVFoundation/VideoToolbox sample buffers; hardware **decode** is a known risk (W-001, M-020) | UT (parser), MR |
| W-005 | `WS /ws?src=<streamName>` — authenticated proxy to go2rtc. Admission: **viewer**. `src` must match `[A-Za-z0-9_]+` and be one of `<channelId>_sub`, `<channelId>_main`, `<channelId>_main_h264` (and the `chan0_*` overview names); otherwise (and for a cross-site origin) the handshake is refused before accept (HTTP 403, no close code visible). Not signed in: accept then close 4401; role or limited session: 4403. Opaque relay both ways | `server.py:1060-1104`, `go2rtc.py:18,34-49` | Backend; Native client speaks the go2rtc protocol | UT |
| W-006 | go2rtc protocol messages the web client uses over W-005: client `{"type":"mse","value":codecs}`, `webrtc/offer` + `webrtc/candidate`, `mjpeg`, `hls`; server `mse`, `webrtc/answer`, `webrtc/candidate`, `error`, `hls`, `mp4`, `mjpeg` plus binary media. The Mac client must pick one mode (open question Q-1) | `web/vendor/video-rtc.js:387-655`, `web/js/player.js:45-46` | Native | MR |
| W-007 | Revoking a session (sign-out elsewhere, removed TV, disabled account) closes its open sockets with **4401** within about a second | `server.py:159-182`, `SECURITY.md` | Native: on 4401 go to sign-in | UT, UI |
| W-008 | Close-code handling in the client: 4401 sign in again; 4403 "Your account can't review recordings"; 4409 and, equivalently, 1006 or a failed handshake before the first segment (the real shape of 4404, 4409 and origin refusals, see the W preamble) retry up to 30 times then fail | `wcplayer.js:114-130`, `player.js:35` | Native: same state machine | UT |

---

## S — Settings fields

`settings.py` has **34 leaf fields** (Connection 9, Channel 10, Display 15), not 30. The four pydantic models also declare 3
container fields on `Settings` (`connection`, `channels`, `display`) that are not counted. S-035/S-036 are derived
(`public()`), S-037..S-042 are the sign-in config keys in `auth.py` (stored in `auth.db`, edited by admins only).
**Redaction:** `GET /api/settings` for non-admins replaces `connection` with `{channel_zero, configured}` only;
`channels` and `display` go to every role, including per-channel path overrides (see B-009). The password and key
are blanked for everyone (`has_password`, `has_key` instead). Settings are saved with mode 0600 in
`SENTINEL_DATA` (`settings.save`).

| ID | Item | Source | Mac approach | Verification |
|---|---|---|---|---|
| S-001 | `connection.host` — string, `[A-Za-z0-9._-]+` after trim, default empty. **Admin-only** (redacted for others) | `settings.py:17,39-45` | Native: Recorder connection tab | UT |
| S-002 | `connection.rtsp_port` — int 1..65535, default 554. Admin-only | `settings.py:18` | Native | UT |
| S-003 | `connection.http_port` — int 1..65535, default 80 (camera names via ISAPI). Admin-only | `settings.py:19` | Native | UT |
| S-004 | `connection.username` — default `admin`. Admin-only | `settings.py:20` | Native | UT |
| S-005 | `connection.password` — **secret**. Never returned; blank on save keeps the stored one. Admin-only | `settings.py:21,229-247` | Native: field; persisted via backend file (0600) or Keychain (M-008) | UT, MR |
| S-006 | `connection.encrypted` — bool, Stream Encryption on. Admin-only | `settings.py:22` | Native: switch | UT |
| S-007 | `connection.key` — **secret** verification code, max 16 bytes; required when `encrypted` (422 on save otherwise). Never returned | `settings.py:23,47-51`, `server.py:237-238` | Native; same storage as S-005 | UT |
| S-008 | `connection.channel_zero` — bool, enables the Overview stream. **Visible to all roles** (kept in the redacted view) | `settings.py:31`, `server.py:229` | Native | UT |
| S-009 | `connection.channel_zero_path` — RTSP path override, starts with `/`, no spaces/control chars; blank = `/Streaming/Channels/1`. Admin-only | `settings.py:32-37,55-63` | Native | UT |
| S-010 | `channels[].id` — `[A-Za-z0-9]{1,16}`, unique, generated `c`+6 hex | `settings.py:79,93-98,159-165` | Native: opaque id | UT |
| S-011 | `channels[].channel` — int 1..999 (recorder channel number) | `settings.py:80` | Native | UT |
| S-012 | `channels[].name` — string (UI max 60) | `settings.py:81`, `settings.js:252` | Native | UT |
| S-013 | `channels[].enabled` — bool; only enabled channels show in Live, Playback, Events | `settings.py:82` | Native | UT |
| S-014 | `channels[].sub_fps` — number 0.5..120 or `"auto"` | `settings.py:66-75,83` | Native | UT |
| S-015 | `channels[].main_fps` — same | `settings.py:84` | Native | UT |
| S-016 | `channels[].aspect` — `auto`, `16:9`, `4:3`, `native` | `settings.py:85` | Native | UT |
| S-017 | `channels[].sub_path` — optional RTSP path override | `settings.py:86,105-108` | Native: Advanced | UT |
| S-018 | `channels[].main_path` — optional override | `settings.py:87` | Native | UT |
| S-019 | `channels[].playback_path` — optional recordings-track override (`/Streaming/tracks/…`); used by playback, thumbnails and export, never the live path | `settings.py:91` | Native | UT |
| S-020 | `display.layout` — one of 9 layouts, default `3x3`. Writable by operator via `PUT /api/display` | `settings.py:11,112` | Native | UT |
| S-021 | `display.quality` — `sub`, `main`, `auto` (default `auto`) | `settings.py:113` | Native | UT |
| S-022 | `display.main_codec` — `h264` (server converts H.265; default) or `passthrough` | `settings.py:114` | Native; default stays `h264` (HEVC decode risk) | UT |
| S-023 | `display.fit` — `contain` or `cover` | `settings.py:115` | Native | UT |
| S-024 | `display.rotate_seconds` — int 0..600; 1..9 normalised to 10 | `settings.py:116,146-151` | Native | UT |
| S-025 | `display.theme` — `auto`, `dark`, `light` | `settings.py:117` | Native: maps to NSAppearance override | UT |
| S-026 | `display.order` — channel ids; normalised on every save (unknown dropped, new appended) | `settings.py:118,221-226` | Native | UT |
| S-027 | `display.controls_autohide_sec` — float 1.0..10.0, default 2.6 | `settings.py:121` | Native | UT |
| S-028 | `display.snapshot_quality` — float 0.5..1.0, default 0.92 | `settings.py:123` | Native | UT |
| S-029 | `display.enhance_default_preset` — `off night haze sharpen wdr retinex rainsnow` | `settings.py:126` | Native | UT |
| S-030 | `display.enhance_default_mode` — `auto face plate general` | `settings.py:129` | Native | UT |
| S-031 | `display.enhance_default_fidelity` — float 0..1, default 0.5 | `settings.py:130` | Native | UT |
| S-032 | `display.enhance_upscaler` — model id from `enhance_models.UPSCALERS`, unknown falls back to default `realesrgan` | `settings.py:133,137-144` | Native | UT |
| S-033 | `display.enhance_face_model` — id from `FACES`, default `gfpgan-1.4` | `settings.py:134` | Native | UT |
| S-034 | `display.enhance_plate_model` — id from `PLATES`, default `cct-s-v2-global-model` | `settings.py:135` | Native | UT |
| S-035 | Derived `connection.has_password` (bool) in `GET /api/settings` | `settings.py:232` | Native: "saved — type to replace" placeholder | UT |
| S-036 | Derived `connection.has_key` (bool) | `settings.py:233` | Native | UT |
| S-037 | Sign-in config `require_2fa_admin` — bool, default false | `auth.py:28`, `auth_api.py:559-568` | Native: Security → Sign-in rules | UT |
| S-038 | `bypass_cidrs` — list of networks (CIDR strings), default empty; warning when it overlaps loopback | `auth.py:28,689-700,740-747` | Native: see M-006 and Q-3 | UT |
| S-039 | `bypass_role` — `viewer` (default) or `operator`, never admin (422) | `auth.py:720-723` | Native | UT |
| S-040 | `trusted_proxies` — list of CIDRs | `auth.py:29` | Native | UT |
| S-041 | `session_hours` — int 1..720, default 12 | `auth.py:724-727` | Native | UT |
| S-042 | `remember_days` — int 1..365, default 30 | `auth.py:728-731` | Native | UT |

---

## P — Role permissions

Roles rank viewer < operator < admin (`auth.py:18`). "Mac must" lists what the native UI hides or disables; the
server enforces everything regardless (`SECURITY.md`: "the interface only hides what you can't use").

| ID | Item | Source | Mac approach | Verification |
|---|---|---|---|---|
| P-001 | **No accounts (sign-in off):** every request is an admin principal (`via="none"`). `POST /api/auth/login` and `pair/start` answer 409 "Sign-in is off"; `_account` routes answer 400. Author name on bookmarks/exports is "Operator". Mac must show everything, show the "Sign-in is off" state in the account menu, and offer "Turn on sign-in" | `auth_api.py:4,37-44,60-61,213-214,416-417` | Native | UT, UI |
| P-002 | **Signed out (accounts exist, no valid cookie):** only the `PUBLIC` set is reachable; `/api/*` gives 401 `auth_required`; WebSockets close 4401; `GET /api/status` returns `{go2rtc}` only. Mac must show only the sign-in screen | `auth_api.py:90-92,129-133` | Native | UT, UI |
| P-003 | **Viewer:** `GET /api/settings` (redacted), `/api/status` (yes/no recorder health), `/ws` live streams, `/api/playback/ws` only within 120 s of now (instant replay), `/api/auth/*` self-service (person accounts only). **Everything under `/api/timeline`, `/api/playback`, `/api/bookmarks`, `/api/export`, `/api/enhance` is operator**. Mac must: lock (disabled with explanation, not hidden) Playback and Events; hide bell, Exports button, bookmark buttons, "Open in Playback"; hide or disable layout/order persistence (R-006 is operator, B-008); hide Settings except "This device" and Account | `auth_api.py:78-89`, `bar.js:25-26,71`, `app.css:1772,2645`, `settings.js:36` | Native | UI |
| P-004 | **Operator:** viewer plus Playback, Events, event thumbnails and CSV, bookmarks (create; edit/delete own), exports (create, list, cancel, download, signing key), AI enhance jobs and OCR, `PUT /api/display`. Not: settings, test/discover, recorder retry, model download, admin routes, pair approval. Mac must hide Settings tabs other than "This device" and Account, and the model Download buttons | `auth_api.py:78-89` | Native | UI |
| P-005 | **Admin:** everything: `PUT /api/settings`, `test`, `discover`, `recorder/retry`, model download, all `/api/auth/admin/*`, `pair/approve`, edit/delete any bookmark. Admin sessions without 2FA while `require_2fa_admin` is on are **limited** (P-009) | `auth_api.py:81-87` | Native | UI |
| P-006 | **Paired device (TV) sessions** (`kind=device`, role viewer or operator): can use any route its role allows, but not `_account` routes (no password, 2FA, rename, avatar, sessions). Account page shows only "<label> — Paired screen · <Role>" | `auth_api.py:168-173`, `account.js:357-359` | Native: the Mac app is a person session; the device state only matters if the app lists or removes devices | UT |
| P-007 | **Trusted-network bypass** (`via="bypass"`): role `bypass_role` (viewer or operator), never admin, never for requests carrying any proxy header (`forwarded`, `x-forwarded-for`, `x-real-ip`, `cf-connecting-ip`, `true-client-ip`, `x-client-ip`). Author is "LAN (<role>)". `_account` routes answer 400. UI offers "Sign in" | `auth.py:27,863-873`, `auth_api.py:62-70`, `bar.js:153-155` | Native: M-006 and Q-3 decide whether loopback ever bypasses | UT |
| P-008 | **Limited session** (`limited:true`, admin must enrol 2FA): only `/api/auth/(me, logout, password, totp/*)` plus the `PUBLIC` routes (status, login, pair/start, pair/poll) are reachable; every other `/api/*` gives 403 `2fa_required`; WebSockets accept then close 4403. Mac must show the forced 2FA enrolment and nothing else until done | `auth_api.py:93,134-135`, `server.py:189-190` | Native | UT, UI |
| P-009 | **Bookmark ownership:** sign-in off or admin: any bookmark. Operator with a session: only bookmarks whose `author_user_id` equals theirs. Operator by bypass: only bookmarks with no user id and the same `LAN (role)` author. Older bookmarks without a user id: admin only. Viewer: none. Mac must only offer Edit/Delete when allowed (the web shows Delete to every operator, B-006) | `server.py:599-621`, `db.py:127-130` | Native | UT, UI |
| P-010 | **Status payload by role:** anonymous `{go2rtc}`; viewer/operator add `streams`, `hwaccel`, `recorder_auth_failed`, and `recorder{configured, reachable, live_events_connected}`; admin adds full recorder health (error strings, address-bearing text) and `playback`. Mac must never display recorder error strings to non-admins | `server.py:319-344` | Native | UT |
| P-011 | **Settings payload by role:** see S header (non-admin `connection` redacted). Mac must not cache or log the admin's full connection block to disk outside the secret store | `server.py:224-230` | Native | UT |
| P-012 | **Last-admin protection:** the server refuses (409 "That's the last admin: add another admin first") to demote, disable or delete the only remaining admin. Mac must surface the server's message and may pre-disable those controls on the last admin's row | `auth.py:277-286,364-367` | Native | UT, UI |
| P-013 | **Nav lock copy:** "Playback needs an Operator or Admin account — ask an admin to change your role." and "Your account can watch live only; ask an admin for more access" | `bar.js:88`, `main.js:140`, `live.js:764` | Native | UI |

---

## K — Keyboard shortcuts and gestures

Web keys are single unmodified keys, ignored while focus is in an `input`, `select` or `textarea`, while any
modal is open, and when Cmd/Ctrl/Alt is held (`live.js:1181-1182`, `playback.js:1054-1060`). The Mac app keeps those
keys **and** adds a menu bar command (with a macOS-style key equivalent) for each, so every action is discoverable
from the menus. The Cmd-based equivalents below are proposals for approval (Q-10).

| ID | Item | Source | Mac approach | Verification |
|---|---|---|---|---|
| K-001 | Live grid: `1`..`9` open the Nth camera of the current page; `←` `→` previous/next page; `E` arrange mode; `F` full screen; `Esc` leaves arrange mode | `live.js:1225-1230` | Native: same keys; menu View > Layout, Go > Previous/Next Page (Cmd-[ and Cmd-]), View > Arrange Cameras (Cmd-E), View > Enter Full Screen (Ctrl-Cmd-F) | UI |
| K-002 | Live focus: `←` `→` previous/next camera; `+`/`=` zoom in; `-`/`_` zoom out; `0` reset; `S` snapshot; `B` bookmark (all cameras on the Overview); `H` switch HD/SD (not on the Overview); `F` full screen; `Esc` reset zoom, then back to the grid (not while full screen) | `live.js:1201-1216` | Native: same keys; menu View > Zoom In (Cmd-+), Zoom Out (Cmd--), Actual Size (Cmd-0), File > Save Snapshot (Cmd-S), Camera > Bookmark Moment (Cmd-B), Camera > Switch HD/SD (Ctrl-Cmd-H; Cmd-H and Opt-Cmd-H are macOS Hide commands) | UI |
| K-003 | Instant replay: `Space` play/pause, `Home` start over, `Esc` back to live; double-click toggles fill | `live.js:1192-1200,1094` | Native: same | UI |
| K-004 | Playback: `Space` play/pause; `[` `]` previous/next event; `S` skip empty; `L` bookmarks list; `,` `.` one frame back/forward; `B` bookmark; `F` full screen | `playback.js:1061-1075` | Native: same keys plus menu Playback > Play/Pause, Previous/Next Event, Frame Back/Forward, Skip Empty, Bookmarks | UI |
| K-005 | Playback jumps: `Shift+1/2/3` back 5/10/30 s, `Shift+4/5/6` forward 5/10/30 s (documented in the shortcut overlay, README and button tooltips; broken on real layouts, B-001) | `playback.js:1068-1073`, `ui.js:363-364` | Native: bind to the **physical** number-row keys (key code), so Shift+1 works on every layout; menu Playback > Back 5/10/30 s, Forward 5/10/30 s | UT (key mapping), UI |
| K-006 | Playback timeline when focused: `←` `→` move the playhead (larger with Shift per README), `PageUp` `PageDown` half a span, `+`/`=` zoom in 1.8x, `-`/`_` zoom out | `timeline.js:262-280`, `README.md:240` | Native | UT, UI |
| K-007 | Export trim handles: `←` `→` nudge 1 s; `Esc` closes the export screen unless a popover is open | `playback.js:1426-1428,1464-1469` | Native | UI |
| K-008 | Events: `/` focuses the search field (not while typing, in a modal or when the sheet is inert); `Esc` in the field clears it; `Esc` closes the filter sheet | `events.js:176-190` | Native: `/` and Cmd-F | UI |
| K-009 | Global: `?` opens the shortcut overlay on any authenticated page (not in a text field or over a modal); `Esc` or `?` closes it | `main.js:22-28`, `ui.js:387` | Native: Help > Keyboard Shortcuts (Cmd-?) and `?` | UI |
| K-010 | Dialogs and popovers: `Esc` closes (innermost first), Tab is trapped inside, Enter submits the bookmark title field | `ui.js:101-107,283-326,456` | Native: system sheet behaviour | UI |
| K-011 | AI enhancer popup: frame strip `Space`/`Enter` toggles a frame, `←` `→` move between frames; region box `←↑→↓` move, `[` `]` rotate 1 degree (Shift 5), `0` reset rotation, `Enter` read text; before/after splitter `←` `→` 5 percent; `Esc` closes unless a popover is open | `enhancePopup.js:208-210,266-268,335-336,519-525,647` | Native | UI |
| K-012 | Zoom/pan gestures on pictures: mouse wheel zooms; trackpad pinch (wheel+ctrl in Chromium, `gesture*` in Safari); drag pans; double-click or double-tap toggles zoom; maximum 8x | `zoom.js:1-40,147` | Native: scroll wheel, trackpad magnify, drag, double-click | UT (transform), UI |
| K-013 | Arrange mode: drag a tile onto another to reorder | `live.js:620,652` | Native: drag and drop | UI |
| K-014 | Timeline gestures: wheel or pinch zoom anchored at the cursor, drag pans, click seeks | `timeline.js:195-216` | Native | UI |
| K-015 | Export trim bar: drag handles or the whole selection | `playback.js:1405-1415` | Native | UI |
| K-016 | Enhancer and Playback region-of-interest: drag a box, drag corners, drag outside to draw a new one | `enhancePopup.js:98`, `playback.js:598-601` | Native | UI |
| K-017 | Touch-only: long-press a tile for quick actions (480 ms), tap opens Focus, pinch with two fingers | `tile.js:93-114`, `zoom.js` | N/A on Mac (see NA-009); kept for phones | n/a |
| K-018 | TV remote keys: `Backspace`/`BrowserBack`/`GoBack`/`XF86Back`/keyCode 10009 = Back; `MediaPlayPause` and friends; arrows move focus spatially (`tvnav`) | `live.js:1185-1190`, `tvnav.js`, `viewer.js:123` | N/A on Mac (NA-012); kept for TVs | n/a |
| K-019 | Menu bar completeness (new): File (Save Snapshot, Export Events as CSV, Export Clip), View (Layout submenu with all 9 layouts, Theme, Fit/Fill, Overview/Grid, Full Screen), Go (Live, Playback, Events, Settings, Account), Camera (Bookmark, HD/SD), Playback (all of K-004 and K-005), Window, Help (Keyboard Shortcuts, Open Logs, Licences, About) | n/a (Mac-only) | Native | UI |
| K-020 | Menu items follow roles: Playback and Events commands are disabled with a tooltip for viewers; Settings admin tabs absent for non-admins | `bar.js:25-26`, P-003 | Native | UI |

---

## L — Persisted local preferences

All current storage is browser `localStorage` unless noted. Server-side preferences (layout, order, quality, theme,
sliders) are settings S-020..S-034, not local. Nothing here is a secret.

| ID | Item | Source | Mac approach | Verification |
|---|---|---|---|---|
| L-001 | `sentinel-eye-tv-mode` — "1" when TV mode is on, per browser | `main.js:48` | N/A (TV mode, NA-012) | n/a |
| L-002 | `sentinel-eye-tv-theme` — `dark` (default), `light`, `auto`; TV only | `main.js:56` | N/A (NA-012) | n/a |
| L-003 | `sentinel-eye-tv-quality` — `sub` (default), `main`, `auto`; TV only | `main.js:67` | N/A (NA-012) | n/a |
| L-004 | `sentinel-eye-bell-seen` — epoch ms the bell was last opened; lights the dot | `bar.js:66,103,119` | UserDefaults `bellSeen` (per account id) | UT |
| L-005 | `sentinel-eye-overview-on` — "1" when the Overview replaces the grid on this device | `main.js:92` | UserDefaults `overviewOn` | UT |
| L-006 | `sentinel-eye-dvr-tz` — last known recorder UTC offset in minutes, so Playback and Events never wait on it; **never a default** | `dvrtime.js:16-33` | UserDefaults `recorderUtcOffsetMinutes`; still refreshed from `GET /api/timeline/tz`; Mac must not guess when unknown | UT |
| L-007 | `sentinel-eye-tv-layout` — layout id; TV only | `main.js:76` | N/A (NA-012) | n/a |
| L-008 | `sentinel.eventsThumbs` — "0" hides thumbnails; default on | `events.js:52,184` | UserDefaults `eventsShowThumbnails` | UT |
| L-009 | `sentinel-eye-adjust-open` — which Picture-adjustment groups are expanded (JSON object) | `enhancePanel.js:25,52,105` | UserDefaults `adjustGroupsOpen` | UT |
| L-010 | `sentinel.customFilterPreset` — the user's "Custom" live-filter values (JSON) | `enhance.js:244-253` | UserDefaults `customFilterPreset` | UT |
| L-011 | `sentinel.skipEmpty` — Skip empty on/off | `playback.js:31,67,1112` | UserDefaults `skipEmpty` | UT |
| L-012 | `sentinel-eye-ocr-plate` — last "Number plate" choice in Read text | `enhancePopup.js:19,449,468` | UserDefaults `ocrPlateOnly` | UT |
| L-013 | `sentinel.hevcBroken` — set when the browser failed H.265, forces the H.264 path | `tile.js:13-22` | N/A as a flag; the Mac decode path decides (M-020). Equivalent: persisted "HEVC failed on this Mac" only if native HEVC is tried | UT |
| L-014 | `sessionStorage` `sentinel.recorderNotice` — which recorder notice was dismissed this session | `recorderNotice.js:8,21-22` | In-memory (per launch) | UT |
| L-015 | In-memory only (reset every visit): Fit override (`fitOverride`), pending TV full screen, last Events search, cached results | `live.js:44`, `playback.js:66`, `main.js:83`, `events.js:32` | In-memory; do not persist | UT |
| L-016 | Session cookie `se_session` (HttpOnly, SameSite=Strict, Secure only over HTTPS; 12 h or `remember_days`; devices 365 d) | `auth_api.py:17,145-148`, `auth.py:21-25` | Keychain item (device-local, after first unlock) holding the cookie value; never UserDefaults | UT, MR |
| L-017 | Window/UI state (new): last route, window frame, sidebar collapsed, Events filters | n/a | UserDefaults / `@SceneStorage` | UT |

---

## M — Mac-only requirements

| ID | Item | Source | Mac approach | Verification |
|---|---|---|---|---|
| M-001 | **Bundled-process lifecycle.** The app owns one `uvicorn --app-dir app server:app` child (Python from the bundle). The server's lifespan starts go2rtc and the playback service, and go2rtc starts `hikrelay.py`/ffmpeg children on demand. Start order: create data dir, spawn server, wait for `GET /api/status` to return `go2rtc: true`, then show UI. Stop order: ask the server to shut down (SIGTERM), wait, then SIGKILL stragglers | `server.py:74-89`, `go2rtc.py:91-130`, `run.sh:316-363` | Native supervisor (`Process`) | UT (supervisor with a fake server), UI |
| M-002 | **Data directory** `~/Library/Application Support/SentinelEye` passed as `SENTINEL_DATA` (also read by `recorder_guard`); holds `settings.json`, `auth.db`, `playback.db`, export signing key, `go2rtc.yaml`, `go2rtc.log`, `sentinel.log`, `models/`, exports, thumbnails. Never inside the app bundle, never under `~/Documents` or iCloud. A pre-existing `./data` of a web install is **not** read or migrated automatically (user choice, Q-11) | `settings.py:9`, `recorder_guard.py:62`, `go2rtc.py:13` | Native | UT, MR |
| M-003 | **Liveness probe:** poll anonymous `GET /api/status` (`{go2rtc}`); two consecutive failures or `go2rtc:false` for 30 s restart the server with exponential back-off, capped, with a visible "Restarting video engine" state. go2rtc's own watchdog is left alone | `server.py:319-324`, `go2rtc.py` (`_watchdog`) | Native | UT |
| M-004 | **Start-up failure UI:** if the server exits or a port is taken (default 8007 server, 1984 go2rtc API, 8554 RTSP, 8555 WebRTC; "native and Docker instances share ports, only one can run at a time"), show which port and, where possible, which process holds it, with Retry and Quit. Ports are overridable only through `SENTINEL_API_PORT`, `SENTINEL_RTSP_PORT`, `SENTINEL_WEBRTC_PORT` and the uvicorn `--port` flag | `go2rtc.py:8-10`, AGENTS.md Gotchas | Native | UT, MR |
| M-005 | **Loopback by default.** uvicorn is started with `--host 127.0.0.1` (the web default is `0.0.0.0`). **Acceptance test:** with LAN off, `lsof -nP -iTCP -sTCP:LISTEN -iUDP` for the app's process tree shows no listener on a non-loopback address. Known gap: go2rtc is configured with `webrtc: listen: ":8555"` (all interfaces), `go2rtc.py:57`; closing it needs an `app/` change (Q-4) or a WebRTC-free live path | `run.sh:15`, `go2rtc.py:52-60` | Native + Backend (needs approval to touch `app/`) | UT (socket audit), MR |
| M-006 | **Opt-in LAN access.** Setting "Let phones and TVs on my network open Sentinel Eye" is off by default and **disabled until at least one admin account exists and the app is signed in as an admin** (otherwise the screen offers "Create the first admin", which calls R-054 and signs in). Turning it on restarts the server bound to the LAN interface and shows the address(es) and a QR code; turning it off restarts on loopback. While on, sign-in is mandatory: Mac does not add `bypass_cidrs` for LAN. Phones and TVs get the existing web UI (login, pair, live) | `auth_api.py:463-474`, `auth.py:252,703-747` | Native + Backend | UT (precondition logic), UI, MR |
| M-007 | **Local Network permission (macOS).** Ship `NSLocalNetworkUsageDescription` (and `NSBonjourServices` if the address is advertised). The prompt appears on first connection to the recorder (a private LAN IP) and on first LAN listen. If denied, show a distinct "Local network access is off for Sentinel Eye — open System Settings" state instead of "recorder unreachable" (F-063) | Apple platform requirement; AGENTS.md "recorder on the LAN" | Native | MR |
| M-008 | **Secrets.** The app's own credentials (the session cookie from L-016; any local service account password) live in the **macOS Keychain**, device-local. The recorder password and Stream Encryption key remain in `settings.json` (mode 0600, written by the backend) because go2rtc and the relay read them there; no logging of either; no `.env`. Moving them into the Keychain would need backend support (Q-5) | `settings.py:211-218`, `go2rtc.py:21-31,100-101` | Native | UT, MR |
| M-009 | **Owner-only files.** The data directory is created `0700` by the app before the server starts (the server's own `mkdir` uses the default mode); `settings.json`, `auth.db`, `go2rtc.yaml`, the signing key and exports are not group/world readable. Test checks `stat` after first run, after a settings save and after an export | `settings.py:99,211-218`, `go2rtc.py:101`, `SECURITY.md` "Secrets at rest" | Native | UT |
| M-010 | **Existing web UI served to phones and TVs when LAN is on**, byte-for-byte from the bundled `web/` (`ROOT/web`): login, PWA pages, pairing, live. Bundle layout must keep `app/`, `web/` and `bin/go2rtc` siblings (`settings.ROOT`) | `server.py:1107`, `settings.py:8`, `go2rtc.py:12` | Backend | UT, MR (phone, TV) |
| M-011 | **The Mac app signs in to its own backend like any client.** First launch with no accounts runs as `via="none"` (admin) on loopback only. Once accounts exist, the app logs in over `POST /api/auth/login`, keeps `se_session` in the Keychain (L-016), refreshes `me` on launch and on every 401/4401. Recorder and enhance routes work only with a valid session. Open: how the app authenticates when the user never wants a password for the local app (Q-3) | `auth_api.py:58-71`, `auth.py:4` | Native | UT, UI |
| M-012 | **Native admin screen: TV pairing approval.** Fields: code (`XXXX-XXXX`, normalised case and dash), name (max 64), access (Watch live or Watch and review); calls R-052; shows 404 text for a wrong or expired code. No API lists pending pairings, so the code must be typed (or pasted from a QR scan). Lists paired devices with Rename (R-061) and Remove (R-062) | `auth_api.py:437-447,517-541`, `auth.py:655-684` | Native | UT, UI |
| M-013 | **Native admin screen: session management.** Lists every session (R-063: user or device label, client, IP, last active, remembered, current), Sign out one (R-064), Sign out all of a user (R-059), and for the current user "Sign out everywhere else" (R-049) | `auth_api.py:388-409,510-514,544-556`, `security.js:102-123` | Native | UT, UI |
| M-014 | **Native admin screens:** users (R-053..R-058), devices, sign-in rules (R-065, R-066; S-037..S-042) and activity (R-067) with the missing audit labels (B-007) | F-140..F-147 | Native | UT, UI |
| M-015 | **About and licences.** About window with version, build, bundled component versions (Python, go2rtc, ffmpeg) and links; Licences window listing the licences of bundled third-party code: go2rtc (MIT), ffmpeg (LGPL or GPL, depends on the build used), Python and every pinned package in `requirements.txt`, `web/vendor/qrcode.js` and `web/vendor/video-rtc.js`, plus fonts and models if shipped. ffmpeg's licence determines redistribution terms; confirm the build before shipping | `requirements.txt`, `web/vendor/` | Native | SS, MR |
| M-016 | **Logs access.** Help > Open Logs reveals the data directory's logs (`sentinel.log`, `go2rtc.log`, rotated at 10 MB with one old generation) in Finder or an in-app viewer; "Copy diagnostics" must never include the recorder address, passwords, tokens or `.env` | `go2rtc.py:78-88`, `tools/test_log_rotation.py`, AGENTS.md Security | Native | UT |
| M-017 | **Quit and crash cleanup.** Quit stops the server (and thus go2rtc, hikrelay, ffmpeg) before exiting; on next launch the app finds and kills orphans of its own children (matching the process path inside the bundle) and removes a stale pid file; a crashed app must not leave camera connections held open (the recorder allows few sessions). Optional "Keep running in the menu bar when the window closes" (Q-12) | `run.sh:347-363,426` (same logic for web installs) | Native | UT, MR |
| M-018 | **No network calls off the LAN:** no telemetry, analytics, crash reporting, update pings or remote fonts from the app. The only permitted egress is the pinned, checksum-verified model download (R-029) | AGENTS.md Security rules, `enhance_models.py` | Native | UT (egress audit), MR |
| M-019 | **Hardware decode stays off for H.265.** AGENTS.md: "VideoToolbox H.265 decode stalls on this DVR … only encoding is hardware-accelerated." Encoding may use VideoToolbox (`SENTINEL_HWACCEL`) | AGENTS.md Gotchas, `hwaccel.py` | Backend | UT (`tools/test_hwaccel.py`) |
| M-020 | **Native decode risk.** The native client must decode H.264 and H.265 Annex-B from W-004 and live from W-005. If VideoToolbox H.265 stalls as on the web notes, use software decode or the server's H.264 conversion (S-022) and verify on the real recorder | W-001, W-004, F-053 | Native | MR |
| M-021 | **Bundled binaries and paths.** Python interpreter in the bundle (also `sys.executable` for the relay), `bin/go2rtc`, and `ffmpeg` found on `PATH` (the relay calls the bare name), so the supervisor sets `PATH` to the bundle's `bin`. All binaries are code-signed and notarised | `go2rtc.py:12,25`, `hikrelay.py:460` | Native | MR |
| M-022 | **Signing and entitlements:** hardened runtime; entitlements for network client and network server; spawning bundled child processes; the AI enhancer dependencies are not in the default bundle (Q-7) | Apple distribution | Native | MR |
| M-023 | **Recorder time is never defaulted.** Playback, export, CSV and thumbnails wait on the server's 503 "The recorder's clock isn't known yet — try again shortly"; the native UI shows that state and retries | `server.py:44,496-498,692-693`, AGENTS.md | Native | UT |
| M-024 | **Sleep and wake.** On wake (`NSWorkspace.didWakeNotification`) or screen unlock, reconnect live tiles and playback sockets, replacing the browser `visibilitychange` resume | `main.js:225-227`, `tile.js` (resume) | Native | UI, MR |
| M-025 | **Single instance and coexistence.** A second launch focuses the first; if `run.sh` or Docker holds the ports, M-004 applies | AGENTS.md Gotchas | Native | UT |
| M-026 | **Test harness.** All automated Mac tests run against the fake camera rig (`tools/test_rig.sh`, scratch app on :8081) or synthetic data, with a scratch `SENTINEL_DATA`; the app has a hidden developer base-URL override for this. Never run the real-recorder scripts | AGENTS.md | Native | n/a |
| M-027 | **Mac-native equivalents of web file actions:** snapshot, recovery-code file, CSV, export package and enhancer PNGs go through the save panel (default Downloads); copy buttons use `NSPasteboard` | `account.js:28-39`, `events.js:297-302` | Native | UI |
| M-028 | **Keychain and session on the LAN web side are unaffected:** `se_session` for phones is created by the existing login flow; Mac only exposes the toggle | `auth_api.py:183-191` | Backend | MR |

---

## NA — Not applicable to the Mac app (PENDING USER APPROVAL)

Nothing here is removed from the web UI. These items are simply not rebuilt natively. Each needs the user's
approval before the Mac specs rely on it.

| ID | Item | Source | Mac approach (reason) | Verification |
|---|---|---|---|---|
| NA-001 | PWA install: `manifest.json`, apple-touch icons, `apple-mobile-web-app-*` meta tags | `web/index.html:11-23`, `web/manifest.json` | N/A: the Mac app is the installed app. Reason: PWA exists to emulate one | n/a |
| NA-002 | Service worker `sw.js` and its register call | `web/sw.js`, `main.js:204-206` | N/A: no browser, no shell cache | n/a |
| NA-003 | Shell revision (`adaptive-v36`) in `sw.js`, `app.css`, three HTML pages, `pwa.js`, README, `tools/test_shell_update.mjs` | AGENTS.md "Shell revision", B-004 | N/A: the Mac app has its own version number; the web shell is unchanged and its checks keep running | n/a |
| NA-004 | Offline app-shell cache (network-first, 2.5 s timeout) | `sw.js:40-59` | N/A: bundled code is the app | n/a |
| NA-005 | iOS PWA header and safe-area handling (`ios-pwa`, status bar, `SentinelPWA.diagnostics`) | `web/js/pwa.js` | N/A: iOS-only | n/a |
| NA-006 | Browser capability gating: WebCodecs, MSE, codec strings, HEVC flag | `web/js/codecs.js`, `wcplayer.js`, `tile.js:13-22` | N/A: replaced by native decode (M-020) | n/a |
| NA-007 | Vendored `video-rtc.js` MSE/WebRTC/HLS player | `web/vendor/video-rtc.js` | N/A: replaced by a native player over W-005 | n/a |
| NA-008 | Phone/tablet adaptive layout: tab bar, list-mode Settings, safe areas, `compactLayout` | `bar.js:174-181`, `settings.js:38-40` | N/A for the phone layouts; window resize behaviour still required (sidebar collapses) | n/a |
| NA-009 | Touch gestures: long-press quick actions, tap-to-show controls, two-finger pinch | `tile.js:93-114` | N/A: trackpad and mouse equivalents in K-012 | n/a |
| NA-010 | Browser security plumbing: CSP, `X-Frame-Options`, CSRF origin check, `safeNext` redirect | `server.py:96-148`, `auth_api.py:107-123`, `api.js:15-26` | N/A for the native client (no pages, no redirects); the server still sends and enforces all of it for LAN browsers | n/a |
| NA-011 | Web `/login` and `/pair` pages and their JS | `login.html`, `pair.html`, `login.js`, `pair.js` | N/A: replaced by native sign-in and approval (M-011, M-012); still served for LAN devices | n/a |
| NA-012 | TV mode: big-text remote UI, spatial focus, wake lock, TV back/play keys, TV theme/quality/layout, Overview as TV home | `main.js:43-94`, `live.js:1180-1300`, `tvnav.js` | N/A: the Mac is not a TV. A Mac used as a wall display would use full screen plus Overview | n/a |
| NA-013 | Browser Fullscreen API, `navigator.wakeLock`, `navigator.clipboard`, `navigator.vibrate` | `live.js`, `account.js:35-39` | N/A: AppKit full screen, `NSPasteboard`, power assertion (optional, see Q-12) | n/a |
| NA-014 | Docker, `run.sh` modes and Compose healthcheck | `run.sh`, `compose.yaml` | N/A: the app is the launcher; those paths keep working unchanged | n/a |
| NA-015 | CLI recovery tool `python app/auth.py …` as the lock-out remedy shown in the UI text | `auth.py:9-10`, `security.js:56` | N/A as shown; Mac recovery is a "Reset sign-in" action that runs the same CLI against the app's data dir (needs approval, Q-9) | n/a |

---

## B — Known web bugs and gaps (do not fix `web/`; what the Mac app does instead)

| ID | Item | Source | Mac approach (intended behaviour) | Verification |
|---|---|---|---|---|
| B-001 | Playback `Shift+1..6` compares `e.key` to `'1'..'6'`. With Shift held, `e.key` is `!@#$%^` on US and UK layouts, so the jumps never fire (they work only where Shift+digit yields the digit). Advertised in the overlay, README and tooltips | `playback.js:1068-1073`, `ui.js:363-364`, `README.md:232-233` | Bind to the physical number-row keys (`Digit1..Digit6` key codes) with Shift, on every layout; menu items show the same | UT (key-code table), UI |
| B-002 | `main.js` falls back to `{auth_enabled:false, via:"none", role:"admin"}` when `GET /api/auth/me` throws, so any network error or 5xx shows the full admin UI (UI-only: the server still enforces every role) | `main.js:194` | Fail closed: on any `me` error show the "Can't reach the server" state (F-008) with Retry; never assume a role; only treat the account as admin when the server said so (`auth_enabled:false` returned successfully) | UT, UI |
| B-003 | Shortcut overlay is incomplete and overclaims: omits `?` itself, Events `/`, the timeline keys, trim-handle nudges, enhancer keys, TV keys; says "Works on any Live or Playback screen" while `?` works on every authenticated page; Settings text says "Every shortcut, on every screen" | `ui.js:338-383`, `settings.js:318,336`, `events.js:178`, `timeline.js:275-280` | Generate the Help window from the same binding table the app uses so it cannot drift; list `?`, `/`, timeline, trim, enhancer keys | UT (table vs bindings), SS |
| B-004 | Shell revision consistency (checked, **no defect found**): `adaptive-v36` in `README.md:545`, `index.html:24`, `login.html:18`, `pair.html:18`, `pwa.js:10`, `app.css:73`; `sw.js:12` uses `sentinel-eye-shell-v36`; `tools/test_shell_update.mjs:18,78` expect v36. Stale docs only: `docs/adaptive-ui-matrix.json` and `docs/adaptive-ui-validation.md` say v33, `docs/adaptive-ui-plan.md` says "through adaptive-v27" | grep of `adaptive-v\d+` | None needed; Mac has its own version (NA-003). Do not edit those docs here | n/a |
| B-005 | `SECURITY.md` says "There's no full Content-Security-Policy yet" but `server.py` now sends a strict one (`default-src 'self'`, hashed inline bootstrap, no eval) | `SECURITY.md:123`, `server.py:103-148` | Mac About/Security text must not repeat the stale claim; doc fix belongs to the docs owner | n/a |
| B-006 | Events shows "Delete bookmark" to every operator, but the server allows only the author or an admin (403 "Only whoever made this bookmark, or an admin, can change it"), so non-owners get an error toast | `events.js:340`, `server.py:599-621` | Show Delete only when permitted (P-009); the Events list does not carry the author id, so the app needs `GET /api/bookmarks` (author data not verified) or tolerates the 403 with the server's message | UI |
| B-007 | Activity log shows raw action ids for `bookmark.update`, `events.export_csv`, `export.cancel` because `ACTION_LABEL` lacks them (emitted at `server.py:650,501,729`) | `security.js:11-21` | Add labels: "Edited a bookmark", "Exported events as CSV", "Cancelled an export" | UT |
| B-008 | A viewer can open the layout picker and arrange mode, but saving calls `PUT /api/display`, which needs operator, so the change fails with a toast "Your account can't do that" | `live.js:597,652`, `server.py:276`, `auth_api.py:80` | Disable layout persistence and arrange mode for viewers (or keep the viewer's layout local-only, Q-10); never show an error for an action the UI offered | UI |
| B-009 | **Backend observation, not a web-UI bug:** `GET /api/settings` redacts `connection` for non-admins but returns every channel unredacted, including `sub_path`, `main_path`, `playback_path` overrides. A path with a token in its query string would reach viewers | `server.py:224-230`, `settings.py:86-91` | Show path overrides only to admins in the UI; report to the backend owner (not changed here, `app/` is out of scope) | UT |
| B-010 | The "Turn on sign-in" card tells the user that lock-out recovery is `python app/auth.py reset-password <user>` on the server, which a Mac user cannot run from the app | `security.js:56` | Show a Mac "Reset sign-in" instruction or action (NA-015) | UI |

---

## Open questions for the user

| ID | Question |
|---|---|
| Q-1 | Is the Mac UI fully native SwiftUI (assumed throughout), or a hybrid that embeds the web UI in a `WKWebView` for some screens (Playback needs WebCodecs, which WKWebView on loopback allows)? This decides the cost of F.5-F.7 and the live protocol in W-006 |
| Q-2 | Branch base: this worktree's history looks `main`-based and `docs/mac/inventory/*` does not exist here. Please confirm `macapp` is the intended base, or supply the scout inventories |
| Q-3 | Local authentication: with LAN off and no accounts, any other user or process on this Mac can reach `127.0.0.1:8007` as admin. Should the app create a "local owner" admin automatically on first launch (password in the Keychain), or stay open until the user enables LAN? And should loopback ever use `bypass_cidrs` (it triggers a server warning)? |
| Q-4 | May `app/go2rtc.py` change? go2rtc's WebRTC listener is `:8555` (all interfaces) with no env var to narrow it. uvicorn's host needs no change (the supervisor passes `--host`). Without a change, M-005 cannot pass for WebRTC |
| Q-5 | Should the recorder password and encryption key move into the Keychain? Today the backend reads them from `settings.json` (0600) and writes them into `go2rtc.yaml` and ffmpeg arguments (visible to other local users through `ps` when encryption is off). Keychain storage needs backend support |
| Q-6 | Events "Download clip" creates a **plain** (unsigned) export. Keep that, or offer a signed package there? |
| Q-7 | AI enhancer: ship its Python dependencies and models in the bundle (large), install on demand, or show "Not installed"? It is native-only today and not in Docker |
| Q-8 | HTTPS for LAN: phones and TVs on plain HTTP cannot use Playback (WebCodecs). Should the Mac app offer HTTPS (self-signed or a local CA) when LAN is on? |
| Q-9 | Approval for the N/A list, and for a Mac "Reset sign-in" action that runs the auth CLI (NA-015); and macOS user notifications for new events (F-062) |
| Q-10 | Approval of the proposed Cmd-key equivalents in K, and whether a viewer's layout choice should be local-only (B-008) |
| Q-11 | Should a first launch offer to import an existing web install's `./data` (settings, accounts, signing key)? Importing the signing key changes which installation signs exports |
| Q-12 | Menu-bar-only mode after closing the window, and a "prevent sleep while watching" option |
| Q-13 | Counts: the brief said 30 setting fields; the code has 34 leaf fields (plus 2 derived and 6 sign-in config keys, all listed). Confirm all 42 rows belong to parity |
