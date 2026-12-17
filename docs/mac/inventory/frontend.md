# Frontend inventory (web/)

Raw inventory of the user-visible frontend, built from code only (`web/index.html`, `login.html`,
`pair.html`, `sw.js`, `manifest.json`, `js/*.js`, `css/app.css`). README and docs were not used.
Line numbers come from the grep output and file reads at the time of writing; where a row cites a
function, the line is the function's first line. Root: `/Users/dsameendra/Documents/Code/sentinel-eye/web/`.

Roles: `viewer` (rank 0), `operator` (1), `admin` (2). Gate helper: `can(role)` in `js/main.js:16`.
`SECTION_ROLE` (`js/main.js:18`) gates playback, events and search at operator.

## Counts

| Item | Count | Where |
|---|---|---|
| Hash-router sections | 6 known (`live`, `playback`, `events`, `search` alias of events, `settings`, `account`) plus unknown-hash fallback to Live | `js/main.js:136-189` |
| Standalone HTML entry pages | 3 (`index.html`, `login.html`, `pair.html`) | `web/*.html` |
| Settings tabs | 7 for admin (`js/settings.js:13-21`) plus 1 `device` tab for non-admins (`js/settings.js:23`) = 8 ids | `js/settings.js` |
| Keyboard shortcut rows shown in the dialog | 24 (5 grid, 7 focus, 3 instant replay, 9 playback) | `js/ui.js:338-361` |
| Keyboard key-comparison lines in code (`e.key` / `key ===` / `keyCode`) |       69 grep hits across       16 files (approximate; the shortcut table in section 2 lists the behaviours) | see grep below |
| `api` object methods | 21 (`js/api.js:58-81`) | |
| `authApi` object methods | 32 (`js/api.js:84-117`) | |
| Direct `getJSON` GET paths (not in `api`) | 7 distinct paths | section 3 |
| Direct URL paths (`href`/`src`/WebSocket) | 7 | section 3 |
| localStorage keys | 13 | section 7 |
| sessionStorage keys | 1 | section 7 |
| Cache Storage names | 1 (`sentinel-eye-shell-v36`) | `web/sw.js:12` |
| Toast strings (`toast(`) | about 90 call sites | `grep -n "toast(" js/*.js` |

Unused wrappers (defined, no caller): `api.retention` (`js/api.js:69`, callers use `getJSON`
in `js/retention.js:15`), `api.exports` (`js/api.js:72`, callers use `getJSON` in
`js/exportsTray.js:46`), `authApi.revokeUserSessions` (`js/api.js:108`, no caller).

## 1. Views, routes and screens

### 1a. Route table (`js/main.js`)

| Hash | Screen | Min role | Class / file:line |
|---|---|---|---|
| `#/live`, `#/live/<camId>` | Live grid, focus view, overview | viewer | `LiveView`, `js/live.js:34`; route `js/live.js:660` |
| `#/playback[/<camId>[/<epoch>]]` | Playback | operator | `PlaybackView`, `js/playback.js:41` |
| `#/events`, `#/search` | Events search | operator | `EventsView`, `js/events.js:37` |
| `#/settings[/<tab>]` | Settings | viewer sees "This device" only; admin sees all tabs | `SettingsView`, `js/settings.js:31` |
| `#/account` | Account page | any signed-in | `AccountView`, `js/account.js:195` (modal form: `openAccount`, `js/account.js:41`) |
| anything else | falls through to Live | viewer | `js/main.js:179-184` |
| `/login.html`, `/login?next=` | Sign-in | none | `js/login.js` |
| `/pair.html`, `/pair?code=` | Approve a TV/screen | admin (person) | `js/pair.js` |

A viewer hitting a locked section gets toast "Your account can watch live only; ask an admin for more access" and a redirect to `#/live` (`js/main.js:139-142`).
The shell sets `html.role-viewer` for non-operators, which hides review-only buttons (`js/main.js:197`, `css/app.css:1772` bookmark buttons, `css/app.css:2645` clip add).

Boot states (`js/main.js:191-225`):
- `/api/auth/me` fails: falls back to a local admin object with sign-in off (`js/main.js:194`). See oddities.
- `auth_enabled && via === 'anon'`: `signInAgain()` redirect (`js/main.js:195`).
- `me.limited`: forced 2FA account dialog (`js/main.js:200`).
- Settings fetch fails: full-page card "Can't reach the server" with Retry (`js/main.js:204-211`).
- Service worker registered at `js/main.js:205`.

### 1b. Live (`js/live.js`, 1328 lines)

Header and bar (`renderBar` `js/live.js:244`, TV bar `_renderTvBar` `:275`):
- Camera count pill, health notice (`_healthHTML` `:315`, `_attachNotice` `:83`, recorder poll in `js/recorderNotice.js`).
- Pager: Prev page / Next page (`js/live.js:340-342`), page indicator (`_renderPager` `:333`).
- Auto-rotate pages toggle, only when `display.rotate_seconds > 0` (`js/live.js:343`; timer `:69`, `rotate()` `:623`).
- Camera layout menu, `aria-label="Camera layout: …"` (`js/live.js:254`; `_openViewMenu` `:351`).
- View menu (`_openViewMenu` `js/live.js:351-392`): Quality Auto/SD/HD (`:357-358`), Picture Fit/Fill (`:359-360`), Arrange cameras (`:361`).
- Arrange mode (edit): `E` toggles, `Esc` leaves, "Done" button (`js/live.js:255`), drag a tile onto another to reorder (`bindDrag` `:637`, `reorder` `:646`, toast `:620`).
- Full screen button (`js/live.js:282`).
- Overview toggle "Channel zero" / "Overview" (`js/live.js:571`); state in localStorage (see section 7); TV mode always shows it.
- Empty / unconfigured state card (`js/live.js:127-151`): admin gets "Add recorder" / "Open settings" / "Manage channels" and an onboarding dialog (`onboardingDialog`, `js/live.js:133`); viewers see an explanation.

Grid layouts (`js/layouts.js:20-30`): `1x1`, `2x2`, `3x2`, `3x3`, `4x3`, `4x4`, `1+5` (3x3 with one 2x2 big cell), `1+7` (4x4 with one 3x3 big cell), `2+8` (4x4 with two 2x2 big cells). Layouts are listed in Settings > Display and persisted in synced settings. Cells flagged `big` get HD in Auto (`qualityFor`, `js/live.js:394`).

Tile (`js/tile.js`, 480 lines):
- Video element is `player.js` `<cam-player>` (go2rtc VideoRTC, mode `webrtc,mse`, `js/player.js:8`). Offline badge and "retrying" tooltip (`js/tile.js:66`, `:310-311`).
- Quality per tile: Auto / SD (`sub`) / HD (`main`). HD uses `_main_h264` when H.265 is unusable (`js/tile.js:26`); `hevcUsable()` checks MSE `hvc1` support (`js/tile.js:15-19`).
- Toast when a browser cannot play H.265 and falls back to H.264 (`js/live.js:461`, `:560`, `:700`). Toast when a stream cannot be started (`js/live.js:462`, `:561`, `:701`).
- Tile buttons (`js/tile.js:70-82`): Zoom out, Zoom in, SD/HD switch (`data-a=quality`), Save snapshot (`data-a=snap`), Instant replay last 15 s (`data-a=replay`), Live enhancement (`data-a=enhance`), More camera controls (`data-a=moreactions`), Bookmark (`data-a=bookmark`, removed for viewers at `js/live.js:577`), Open large view (`data-a=focus`).
- Touch long-press (480 ms, touch only, `js/tile.js:96-109`) shows the tile action row; `navigator.vibrate(10)` on Android.
- Tile action menu (`js/tile.js` `moreactions`) is a popover; the original buttons are made inert.
- Zoom on picture: wheel, pinch, double-click/tap, pan (section 4).

Focus view (`openFocus` `js/live.js:670`, `_focusFly` `:805`, `closeFocus` `:890`):
- Top bar: Back to all cameras (Esc), "Live filters active" indicator, Video quality, Bookmark (B), More (`_openFocusMore` `:859`), Instant replay, Picture adjustments, Save snapshot (S), Full screen (F), Previous/next camera (`stepFocus` `:882`).
- Zoom HUD (`js/zoomhud.js`, mini map with pan drag, reset to 100%).
- Snapshot with no frame: toast "No picture to save yet." (`js/live.js:761`). Snapshot file name `<camera>_<date>_<time>.jpg` (`js/tile.js:446`).
- Playback opening from focus requires operator; viewers get toast (`js/live.js:764`).

Instant replay (`openReplay(cam, seconds = 15)` `js/live.js:1041`; `replayToggle` `:1099`; `replayJump` `:1109`; `closeReplay` `:1149`):
- Overlay with Start over (`:1055`), Pause/Play (`Space`), Close (`:1046-1047`). Double-click toggles fill (`js/live.js:1094`). Viewer-safe (uses live WebSocket).
- Unsupported browser message: "Instant replay unavailable: …" (`js/live.js:1082`); error toast (`:1070`).

Overlay and status items:
- Live event poll every 4 s (`js/live.js:71`, `pollEvents` `:939`), new-event toasts (`_toastNewEvents` `:962`), bell dot update (`markBell`).
- Clock refresh every 15 s (`js/live.js:300`).
- Bookmark toasts: "Bookmark saved.", "Bookmark saved on every camera.", "Your account can't add bookmarks" (`js/live.js:986-1011`).
- TV mode: Overview is the resting state; Back returns to Overview; wake lock (`_tvWakeLock` `js/live.js:1287`); remote keys (section 2).

Not present in Live (grep-verified): PTZ controls, audio/listen, two-way talk, motion/line-cross overlays beyond event badges (`setBadges` `js/tile.js:392`).

### 1c. Playback (`js/playback.js`, 1611 lines)

Constructor and init: `js/playback.js:41`, `_init` `:85`, `build` `:123`. Route: `#/playback/<cam>/<epoch>`; the view writes its own position into the hash (`ctx.replace`).

Bar and context:
- Day stepper: previous and next day (`data-a=dayprev` `:139`, `daynext` `:141`), date button opens calendar (`data-a=cal` `:140`, `_openCalendar` `:371`, `js/datepicker.js` with coverage from `/api/timeline/coverage`, `js/datepicker.js:104`).
- Camera picker: `_openCamPicker` `:330`; "Change cameras" or "Add cameras (up to 4 at once)" `:326`; selection changes clear pending clips (toast `:518`).
- "Now" button `data-a=now` `:155` (jump to live recorded edge).
- Speed control `aria-label="Speed"` (`:144`, `:442`): segmented 0.5 / 1 / 4 / 16 on the bar; full list `SPEEDS` = 0.125, 0.25, 0.5, 1, 2, 4, 8, 16 (`js/playback.js:23`). Speeds above the recorder budget are disabled, `maxSpeedFor(n)` `:27`, title "With N cameras the recorder plays up to Mx" (`:431`). Auto-capping toast "Playing at Mx — the recorder can't go faster with N cameras." (`:414`).
- Playback budget warning title "The recorder's shared playback-session budget is full" (`:143`).
- Full screen (`data-a=pbfs` `:172`), More menu (`data-a=pbmore` `:173`).
- Back to Live (`data-a=leaveview` `:192`).

Transport and timeline:
- Previous event / Next event (`prevev` `:158`, `nextev` `:164`); keys `[` `]`; toasts "No earlier/later events on the selected cameras." (`:1093`), "No later recorded events yet." (`:1095`), event info toast (`:1099`), lookup error (`:1104`).
- Frame step back / forward (`stepback` `:159`, `stepfwd` `:163`); keys `,` `.` (`stepFrame` `:841`).
- Back 10 s / Forward 10 s (`back10` `:160`, `fwd10` `:162`).
- Play / pause (`playpause` `:161`; `paintPlayIcon` `:1044`).
- Timeline (`js/timeline.js`, 583 lines): lanes per camera, event kinds drawn (legend `data-k` `:180`, video-loss included), retention shading (`setRetention` `js/timeline.js:103`, `js/retention.js`), clip ranges overlay (`setClips` `:96`), zoom in/out (`tlzin` `:186`, `tlzout` `:185`), hover tooltip (`_updateTip` `:511`), scrub drag (`:201-240`).
- Skip empty toggle (`skipempty` `:182`; keys `S`; `toggleSkipEmpty` `js/playback.js:1110`; persisted; toast "Skipped N with no events." `:1177`).
- Bookmarks button (`bookmark` `:168`; `bookmarkHere` `:1258`; toast "Bookmark saved." `:1271`) and bookmark list (`bookmarks` `:183`, keys `L`; `js/bookmarks.js` sheet with search, filter Which/Severity, jump, edit, delete; toasts `js/bookmarks.js:166-180`).
- Empty and loading states: "No decoded frame available to enhance yet." (`:663`); pane veil states buffering / gap / ok / paused (`_paneVeil` `:917`, `_syncStatus` `:933`); pane error toast `:562`.
- Retention roll-off message via `rollOffAt` `:1202`.

Panes (multi-camera, frame-locked):
- One pane per camera (`_makePane` `:535`), up to 4 (`:326`), layout `_layoutPanes` `:741`.
- Master clock, decode-ahead, gap jump, feed hold/resume (`js/masterclock.js`, `js/wcplayer.js`).
- Per-pane "inspect" (`data-a=inspect` `:539`, `inspectPane` `:297`, details panel `toggleDetails` `:289`).
- Per-pane "Digital flashlight" and region selection (ROI): `_wireRoiAndFlashlight` `:588`.
- Picture Fit / Fill (`toggleFit` `:110`, More menu `data-f`).

More menu (`_openMoreMenu` `js/playback.js:437-480`): speed row (when hidden in bar), Skip −30s / −5s / +5s / +30s, Fit / Fill, Previous event, Next event, Previous frame, Next frame, Bookmark this moment, Picture adjustments, AI frame enhancer, Now, Select a range to export (when hidden), Full screen (when hidden), Skip empty (S), Bookmarks (L), Keyboard shortcuts (?).

Export and clips (`_openExport` `js/playback.js:1288-1539`, full-screen "Export board"):
- Packages: "Signed evidence package" (default, `value="signed"`, `:1335`) and "Plain" (`value="plain"`, `:1339`).
- Single range or clip list (`mode = clips | single`, `:1301`). Trim bar with handles (drag and arrow keys nudge 1 s, `:1321-1331`, `:1409-1426`).
- "Add" to pending clips (`data-x=add` `:1347`, `_addClip` `:1539`, toast "Added to clips (N pending)." `:1543`), "Clear", "Remove" per clip.
- Go: runs one `/api/export` job per clip, serially (`_runExportOne` `:1557`, `_pollExport` `:1570`). Cancel. Toasts: "Export continues in the background…" (`:1463`), "Export ready — download started." (`:1492`), "N/M clips exported" (`:1519`).
- Download link "Download again" and "open verify.html inside to check it" for signed packages (`:1493`, `:1509`).
- Select range mode from More menu (`_setSelectRangeMode` `:770`).

Enhancer (see section 6): "Picture adjustments" (`_toggleEnhanceMenu` `:675`) and "AI frame enhancer" (`_openFrameEnhancer` `:659`).

Viewer role: playback is locked for viewers (`SECTION_ROLE`, `js/main.js:18`; bar lock toast `js/bar.js:89`).

WebCodecs requirement: `if (!('VideoDecoder' in window))` branch at `js/playback.js:203` shows a secure-context message (HTTPS or localhost required, per AGENTS.md).

### 1d. Events (`js/events.js`, 461 lines)

- Time range presets: Today, 24h (default), 7d, Custom (`PRESETS` `js/events.js:29`, segmented `ev-range` `:145`, `_openCustom` `:204` popover with date/time fields, `js/datepicker.js`).
- Search field `aria-label="Search events"` `:148`; `/` focuses it (`:178`); Escape clears the query (`:176`).
- Filters button (`data-a=filters` `:149`) opens a side sheet on narrow screens (`data-a=closefilters` `:152`, Escape closes `:190`).
- Type chips (kinds from `KIND_LABEL`, default all on). Refusal toast "At least one type stays selected" (`:97`).
- Camera chips, "All cameras" (`data-a=allcams` `:154`); refusal toast "At least one camera stays selected" (`:85`).
- Search results: paged, newest first, `Load more` (`data-a=more` `:406`, `loadMore` `:267`). Failure toasts "Search failed" (`:260`), "Couldn't load more events" (`:287`). Stale-result cache (`lastSearch`, `:239`).
- Row: time, kind, camera, retention tooltip (`title="${r.ret.tip}"` `:338`), thumbnail (lazy, `:418-434`, `/api/timeline/events/<id>/thumbnail` `:431`); Thumbnails on/off switch (`showThumbs`, `:50-52`, `:184`). Row keyboard activation Enter/Space opens preview (`:360`).
- Row actions: `open` (Open in Playback, `data-a=open` `:341`, `openInPlayback` `:447`), `delbm` (delete bookmark rows, `data-a=delbm` `:340`, `deleteBookmark` `:435`, toasts `:440`, `:443`).
- Event preview dialog (`js/eventPreview.js`): Close, Restart, Export (creates a one-event export, polls status, cancels), Open in Playback (`data-x` `:34-41`). Toasts: "Preview: …" (`:78`), "Export cancelled." / "Export failed" (`:129`).
- CSV export (`data-a=csv` `:159`, `exportCsv` `:295`): refuses with "The recorder's clock isn't known yet — try again shortly." (`:296`), success "Exporting events as CSV — the download starts in a moment." (`:303`). Endpoint `/api/timeline/events.csv` (`:298`).
- Empty state text: not located by name in the grep (search results area renders `r.ret.tip` etc.; no dedicated "No events" string found by this scout). Treat as unverified.

### 1e. Settings (`js/settings.js`, 780 lines; Security is `js/security.js`)

Tabs (`js/settings.js:13-23`, nav `aria-label="Settings sections"` `:106`):
- `connection` Recorder connection (`connectionTab` `:195`): Host, RTSP port, HTTP port, Username, Password, Stream encryption key (show/hide `:213`), "Test connection" (`api.test` `:722`), channel to test, stream select; recorder retry button `data-a=rec-retry` (`:172`, `checkRecorder` `:176`), recorder-blocked notice (`recorderBlockedHTML` `:169`, admin only).
- `channels` Cameras & channels (`channelsTab` `:243`): per camera enable, channel number, name, sub and main fps, sub/main/playback paths, picture shape; "Use measured fps" (`:268`); move up / down (`:256-257`); Advanced; Remove channel (`:260`); add channel and "Detect" from recorder (`detect` `:758`, `api.discover` `:760`); found list (`foundHtml` `:281`, `addFound` `:693`, `useNames` `:698`); Per-row test (`runRowTest` `:748`).
- `display` Display & layout (`displayTab` `:294`): Theme Auto / Dark / Light (`:300`); Picture Fit / Fill (`:301`); TV appearance Dark / Light / Auto, only in TV mode (`:303`); Layout (grid picker); Rotate seconds (`display.rotate_seconds` `:309`); Hide controls after (`:315`); Snapshot quality (`:316`); Streaming codec note (H.265 vs H.264, `:312`); Interaction keys button `data-a=keys` (`:318`); TV mode toggle (`_onTvModeToggle` `:656`).
- `overview` Channel-zero overview (`overviewTab` `:227`): overview stream path, "Check the stream" / "Test channel-zero" (`runConnTest`-style, `:743`).
- `enhancement` Enhancement (`enhancementTab` `:348`): live filters default preset (`display.enhance_default_preset` `:353`), frame enhancer default mode (Auto, Face priority, Plate & text, General; `ENHANCE_MODES` `:24`), starting fidelity slider (`:358`), AI models (`modelsHTML` `:367`, status Ready / Needs a model / Custom; download via `api.downloadModel` `:583`; `loadModels` `:408`).
- `status` Status (`statusTab` `:419`): Recorder health (`recorderHealthHTML` `:429`), Video engine (go2rtc state, `:525`), Evidence signing key with SHA-256 fingerprint and Copy (`signingKeyHTML` `:342`, `loadSigningKey` `:492`, `api.signingKey` `:496`), refreshes via `startStatus` `:508`.
- `security` Security & sign-in: `SecurityPanel` (`js/security.js:23`, mounted at `js/settings.js:139`, saves as it goes, no draft).
- `device` This device (non-admin only, `deviceTab` `:331`): per-browser settings (TV mode etc.), signing key for operators (`js/settings.js:145`, `:337`).

Save bar (Save and Discard, `save` `:637`, `discard` `:630`): toast "Settings saved. Streams are restarting…" when streams restart (`:646`), "Settings saved." (`:646`), error toasts (`:647`, `:675`). Leaving with unsaved edits asks first (`beforeLeave` `:766`, router `js/main.js:145`).
Channel-zero prompt on save (`needsChannelZero`, `js/settings.js:658`, admin only).

Recorder breaker notice: "Trying the recorder again…" (`:187`), `api.retryRecorder` (`js/recorderNotice.js:70`).

### 1f. Security & sign-in panel (`js/security.js`, 217 lines)

- Enable sign-in (`paintOff` `:53-79`): create first admin, username, password (min 10 chars, `:67-68`, `:154`, `:211`); toast "Turn on sign-in" flow.
- Users table: role select per user (`data-role-of` `:82`, `:147`), Set a new password (`:91`), Delete (`:94`), Rename (`:99`), Sign out (`revokeUserSessions`-style, `:104`, see unused wrapper).
- New account form: username, role, password (`:113-115`).
- Devices table: Device, Role, Last active, rename (`:177`), remove.
- Sessions list (`sess-list` `:123`).
- Pair a TV or screen button (`:120`, opens `/pair`).
- Config: "Require two-factor for admins" (`:127`), Trusted networks and "They get" (`:134-135`), Reverse proxies (`:136`), Save (`save-config` `:139`, `authApi.saveConfig` `:187`).
- Audit log table (`:106-107`, `ACTION_LABEL` mapping), limit 100 (`authApi.audit(100)` `:36`).
- Toast "Renamed" (`:177`), generic action success/failure (`:49`).

### 1g. Account (`js/account.js`, 480 lines)

- Modal (`openAccount` `:41`, also forced 2FA with `force2fa` from `js/main.js:196`) and page (`AccountView` `:195`).
- Profile: Username rename (requires password, `:333-334`), Save (`:258`), avatar: designed avatar grid `aria-label="Designed avatars"` (`:270`), colour swatches (`:266-267`), photo upload compressed to 256 px (`js/avatar.js:48`), "Profile updated" / "Nothing to change" toasts (`:340`).
- Password change: Current, New, New again; min 10 chars (`:120-122`, `:430-434`); toast "Password changed; your other devices were signed out".
- Two-factor (`twofa` `:376`): Turn on (`:388`) with QR and code confirm (`totpConfirm` `:129`, `:444`), recovery codes with Copy (`:31`, `codesBlock` `:28`, Save-your-codes card `:379`), Generate new codes (`new-codes` `:393`), Disable (`totpDisable` `:144`, toast "Two-factor authentication is off").
- Sessions: "Where you're signed in" list, Sign out per session (`revokeSession` `:151`), "Sign out other sessions" (`revoke-others` `:94`, `:154`), toast "Signed out N other session(s)".
- Devices (admin): Remove screen (`:471`, toast "Screen removed.").
- Sign out (`logout` `:102`, `:220`).
- Sign-in-off card for admins: "Turn on sign-in" (`:350`); "Trusted network" card (`:353`) and "Sign in" (`:354`) for bypass.
- Copy failure toast (`:37`).

### 1h. Sign-in and pairing pages (`login.html`, `js/login.js`, `pair.html`, `js/pair.js`)

Sign-in (`js/login.js`):
- Password step: Username, Password, "Keep me signed in on this device" (`:39`), "Sign in" (`:41`), "Pair this device instead" (`:43`), empty-field error "Enter your username and password." (`:49`).
- Two-factor step (`codeStep` `:67-100`): numeric code, Verify (`:76`), "Lost your phone? Use a recovery code" (`:78`), "Start over" (`:79`); expired challenge returns to password step (`:87`).
- Recovery code step: `xxxx-xxxx` placeholder (`:74`).
- Device pairing (`js/login.js:100-140`): QR code plus 8-char pairing code, polls, "Sign in with a password instead" (`:120`). Expired state "That code expired / Codes last 10 minutes." with "Get a new code" (`:142-143`). Start failure card (`:108`).
- Redirect back via `safeNext` (`js/api.js:15-26`).

Pair (`js/pair.js`, admin only):
- States: "Sign-in is off" with link to Settings (`:58-59`); "Ask an admin / Only an admin can pair a new device." (`:64-65`); form (`:13-26`).
- Form: Code (XXXX-XXXX, prefilled from `?code=`), Name it (64 chars), It can: "Watch live" (viewer, default) or "Watch and review" (operator), Approve, Back to Sentinel Eye. Errors via `.auth-err` (`:36`, `:42`).
- Success card "<name> is paired" with "Pair another" (`:48-53`).

### 1i. Notifications bell (`js/bar.js:91-144`)

- Bell button `data-g=bell` (operator and up, `js/bar.js:71`), with unread dot `.bell-dot` (`markBell` `:99-106`).
- Popover "Notifications": last 24 h events, up to 6, newest first (`:124-126`); row click jumps to `#/playback/<cam>/<t>` (`:137-140`); "See all in Events" link (`:117`); empty "Nothing in the last 24 hours." (`:128`); error text (`:142`).
- Unread state stored in localStorage (`sentinel-eye-bell-seen`).
- No Web Notifications API or push used (grep).

### 1j. Account menu (`js/bar.js:146-172`)

- Button `data-g=me` (avatar; `avatarInner` `:75`).
- Sign-in off: explanation; admin sees "Turn on sign-in" to `#/settings/security` (`:150-152`).
- Local-network bypass: explanation and "Sign in" link (`:153-155`).
- Signed-in person: name and role, "· 2FA on" badge, "Your account" (`#/account`), admin-only "Pair a TV or screen" (`/pair`) and "Users & security" (`#/settings/security`), "Sign out" (`authApi.logout` then `/login`, `:168-171`).
- Device session: "Sign out this device" only.

### 1k. Exports tray (`js/exportsTray.js`, 136 lines)

- Button `data-g=exports` in the global cluster, operator and up (`js/bar.js:71`, `exportsButtonHTML` `:23`).
- Poll every 2 s while any export is queued or running, 30 s otherwise, none while hidden (`js/exportsTray.js:7-8`, `announce` `:55`).
- Toasts on job completion: "Export ready — <what>" (click to download, `:60`), "Export failed — <what>" (`:61`).
- Tray: list of jobs, progress (`aria-label="Export progress"` `:124`), Cancel (`:129`, `api.cancelExport` `:110`; toast "Couldn't cancel that export" on failure).
- Download link `/api/export/<id>/download` (`:86`).

### 1l. Onboarding (`js/onboarding.js`, 133 lines)

- First-run dialog (`onboardingDialog` `:11`, aria "First-run setup"): Welcome (`:32`), Connect your recorder (host or IP, port, username, password, `:40-47`), Connect (`data-x=connect` `:50`, calls `api.discover` `:88`), Finish (`data-x=finish` `:74`, `ctx.saveAll`). Esc closes unless a test is running (`:17`).
- Opened from Live empty state, admin only (`js/live.js:133`).

### 1m. Shortcuts dialog and guide (`js/ui.js:338-392`)

- Opened by `?` anywhere except inputs (global listener `js/main.js:22-28`), from the More menus (`js/playback.js:459`, `js/live.js:869`). Shows 4 groups, 24 rows; footer note that B bookmarks every camera on the Overview. Esc or `?` closes.

### 1n. Event and dialog primitives (`js/ui.js`)

- Toast container `#toasts` (`index.html:30`), `toast(msg, kind = 'ok', ms = 4200, opts)` at `js/ui.js:213`. Kinds `ok` / `bad`.
- Modal root `#modal-root` (`index.html:31`), `trapTab` `js/ui.js:260`, generic confirm (`js/ui.js:283`), prompt with bookmark title field (`js/ui.js:311-326`, Enter submits).
- `openPopover` `js/ui.js:401` (anchored menu appended to body, Esc and outside click close).
- Bookmark sheet and event preview (section 1d, 1c).

### 1o. TV mode (`js/main.js:43-85`, `js/tvnav.js`, `js/live.js:1183-1192`)

- Per-browser flag `sentinel-eye-tv-mode`; TV theme, TV quality (default SD), TV layout (default 1x1) are also per browser (section 7).
- Arrow keys move spatial focus (`js/tvnav.js:9`, `:59-80`). Edge press turns the Live page (`tvnav-edge`).
- Remote keys: Back (`Backspace`, `BrowserBack`, `GoBack`, `XF86Back`, keyCode 10009) and Play/Pause (`MediaPlayPause`, `MediaPlay`, `MediaPause`, `MediaStop`, keyCodes 10252, 415, 19, 413) (`js/live.js:1185-1186`).
- Entering TV mode can auto-request full screen once (`armTvFullscreen` / `consumeTvFullscreen`, `js/main.js:83-108`).
- Bottom-of-screen nav is the phone tab bar `tabbar` (`js/bar.js:177-181`), shown at ≤640 px (CSS).
- Hidden in TV mode for non-operators: Playback and Events destinations (`js/bar.js:25`).

### 1p. Phone-only chrome

- Glass bottom tab bar Live / Playback / Events / Settings (`js/bar.js:177-181`). Playback and Events show as locked for viewers (`locked` class).
- Destinations rail at top on wide screens (`destinationHTML` `js/bar.js:23-27`, `aria-label="Main"`).

## 2. Keyboard shortcuts

Grep: `grep -nE "keydown|keyup|keypress|e\.key\b|\.key ===|e\.code|event\.key|key ===" js/*.js` plus `grep -rn "Digit\|e\.code\|keyCode" js/*.js`.

Declared in the dialog (`js/ui.js:338-361`) and in code:

| Key | Action | Scope | File:line |
|---|---|---|---|
| `?` | Open shortcuts dialog (any screen, not in inputs or while a modal is open) | global capture | `js/main.js:22-28` |
| `?` / `Esc` | Close shortcuts dialog | dialog | `js/ui.js:387` |
| `1`–`9` | Open that camera (focus) | Live grid | `js/live.js:1230` (`/^[1-9]$/` branch) |
| `←` `→` | Previous / next page | Live grid | `js/live.js:1226-1227` (`goPage`) |
| `←` `→` | Previous / next camera | Live focus | `js/live.js:1210-1211` (`stepFocus`) |
| `E` | Arrange mode on / off | Live grid | `js/live.js:1228` (`toggleEdit`) |
| `F` | Full screen (grid or focus) | Live grid and focus | `js/live.js:1229`, `:1212` |
| `Esc` | Leave arrange mode | Live grid | `js/live.js:1225` |
| `Esc` | Reset zoom, then back to grid | Live focus | `js/live.js:1206` |
| `+` `=` / `-` `_` / `0` | Zoom in / out / reset | Live focus | `js/live.js:1207-1209` |
| `S` | Snapshot | Live focus | `js/live.js:1213` |
| `H` | Switch HD / SD (not on Overview) | Live focus | `js/live.js:1214` |
| `B` | Bookmark (on Overview: all cameras) | Live focus | `js/live.js:1215` |
| `Space` | Play / pause replay (not on replay buttons) | Instant replay | `js/live.js:1197` |
| `Home` | Start over | Instant replay | `js/live.js:1198` |
| `Esc` | Close replay | Instant replay | `js/live.js:1196` |
| `Esc` | Back to Live (Esc in Focus when not fullscreen) | Focus | `js/live.js:1206` |
| `Space` | Play / pause | Playback | `js/playback.js:1061` |
| `[` / `]` | Previous / next event | Playback | `js/playback.js:1062-1063` |
| `S` | Skip empty on / off | Playback | `js/playback.js:1064` |
| `L` | Bookmarks list | Playback | `js/playback.js:1065` |
| `.` / `,` | One frame forward / back | Playback | `js/playback.js:1066-1067` |
| `Shift`+`1`/`2`/`3` | Back 5 / 10 / 30 s | Playback | `js/playback.js:1068-1070` (BUG, see oddities) |
| `Shift`+`4`/`5`/`6` | Forward 5 / 10 / 30 s | Playback | `js/playback.js:1071-1073` (BUG) |
| `B` | Bookmark this moment | Playback | `js/playback.js:1074` |
| `F` | Full screen | Playback | `js/playback.js:1075` |
| `Esc` | Close Esc-able popovers and dialogs | many | `js/playback.js:1468`, `js/viewer.js:120`, `js/bookmarks.js:56`, etc. |
| `←` `→` / `↑` `↓` | Timeline playhead; `PageUp` / `PageDown` jump half a span; `+`/`=` `-`/`_` zoom | Timeline | `js/timeline.js:270-280` |
| `←` `→` | Nudge a trim handle 1 s | Export board | `js/playback.js:1426-1427` |
| `←` `→` `↑` `↓` `[` `]` `0` `Enter` | Move region, rotate, reset angle, read text | AI enhancer | `js/enhancePopup.js:266-268`, `:335-336`, `:519-525` |
| `Space` / `Enter` | Toggle frame in strip | AI enhancer frames | `js/enhancePopup.js:209` |
| `/` | Focus Events search | Events | `js/events.js:178` |
| `Esc` | Clear Events search | Events | `js/events.js:176` |
| `Enter` / `Space` | Open event preview | Events row | `js/events.js:360` |
| `Esc` | Close filter sheet | Events | `js/events.js:190` |
| `Esc` | Close preview / dialog | eventPreview, account, security, onboarding (blocked during test), bookmarks, datepicker (`Enter` commits) | `js/eventPreview.js:57`, `js/account.js:53`, `js/security.js:203`, `js/onboarding.js:17`, `js/bookmarks.js:56`, `js/datepicker.js:92` |
| `Tab` | Focus trap in dialogs and menus | any dialog or menu | `js/ui.js:102`, `:260`, `:285`, `:456` |
| `Enter` | Submit bookmark title | prompt dialog | `js/ui.js:323` |
| Arrows, `Enter`, `Backspace`, media keys | TV remote navigation | TV mode | `js/tvnav.js:9`, `js/viewer.js:123`, `js/live.js:1185-1186` |

Note: Escape is handled in capture phase on `document` by many dialogs (`stopPropagation`); the order of registration decides which one wins.

## 3. API calls

Grep used: `grep -noE "\b(api|authApi)\.[a-zA-Z0-9]+" js/*.js`, `grep -nE "fetch\(|new WebSocket|getJSON\(|\/api\/" js/*.js`.

### 3a. `api` object (`js/api.js:58-81`)

| Method | HTTP | Path | Used by (file:line) |
|---|---|---|---|
| settings | GET | `/api/settings` | `js/main.js:204` |
| saveSettings | PUT | `/api/settings` | `js/main.js:122` (`saveAll`), `js/settings.js:637` |
| saveDisplay | PUT | `/api/display` | `js/main.js:120` (`saveDisplay`) |
| test | POST | `/api/test` | `js/settings.js:722`, `:743`, `:751` |
| discover | POST | `/api/discover` | `js/settings.js:760`, `js/onboarding.js:88` |
| status | GET | `/api/status` | `js/recorderNotice.js:43`, `js/settings.js:177`, `:514` |
| retryRecorder | POST | `/api/recorder/retry` | `js/recorderNotice.js:70`, `js/settings.js:187` |
| createBookmark | POST | `/api/bookmarks` | `js/live.js:990`, `:1008` |
| updateBookmark | PATCH | `/api/bookmarks/<id>` | `js/bookmarks.js:165` |
| deleteBookmark | DELETE | `/api/bookmarks/<id>` | `js/bookmarks.js:176`, `js/events.js:439` |
| retention | GET | `/api/timeline/retention` | UNUSED wrapper (`js/retention.js:15` calls `getJSON` directly) |
| createExport | POST | `/api/export` | `js/playback.js` (export board), `js/eventPreview.js:102` |
| exports | GET | `/api/export` | UNUSED wrapper (`js/exportsTray.js:46` calls `getJSON`) |
| exportStatus | GET | `/api/export/<jobId>` | `js/eventPreview.js:115` (plus playback `_pollExport`) |
| cancelExport | DELETE | `/api/export/<jobId>` | `js/eventPreview.js:95`, `:109`, `js/exportsTray.js:110` |
| signingKey | GET | `/api/export/signing-key` | `js/settings.js:496` |
| createEnhance | POST | `/api/enhance` | `js/enhancePopup.js:573` |
| enhanceStatus | GET | `/api/enhance/<jobId>` | `js/enhancePopup.js:614` |
| enhanceModels | GET | `/api/enhance/models` | `js/settings.js:409` |
| downloadModel | POST | `/api/enhance/models/download` | `js/settings.js:583` |
| enhanceOcr | POST | `/api/enhance/<jobId>/ocr` | `js/enhancePopup.js:450` |

### 3b. `authApi` object (`js/api.js:84-117`)

| Method | HTTP | Path | Used by |
|---|---|---|---|
| me | GET | `/api/auth/me` | `js/main.js:101`, `:194`; `js/bar.js`; `js/pair.js:56`; `js/login.js:153` |
| login | POST | `/api/auth/login` | `js/login.js:52` |
| loginTotp | POST | `/api/auth/login/totp` | `js/login.js:86` |
| logout | POST | `/api/auth/logout` | `js/bar.js:170`, `js/account.js:116`, `:421` |
| changePassword | POST | `/api/auth/password` | `js/account.js:122`, `:433` |
| rename | PATCH | `/api/auth/profile` | `js/account.js:336` |
| setAvatar | PUT | `/api/auth/avatar` | `js/account.js:337` |
| totpBegin | POST | `/api/auth/totp/begin` | `js/account.js:124`, `:439` |
| totpConfirm | POST | `/api/auth/totp/confirm` | `js/account.js:129`, `:444` |
| totpDisable | POST | `/api/auth/totp/disable` | `js/account.js:144`, `:459` |
| totpRecovery | POST | `/api/auth/totp/recovery` | `js/account.js:148`, `:454` |
| sessions | GET | `/api/auth/sessions` | `js/account.js:122`, `:151`, `:154`, `:169`, `:211`, `:435`, `:466`, `:474` |
| revokeSession | DELETE | `/api/auth/sessions/<id>` | `js/account.js:151`, `:466` |
| revokeOtherSessions | POST | `/api/auth/sessions/revoke-others` | `js/account.js:154`, `:474` |
| pairStart | POST | `/api/auth/pair/start` | `js/login.js:107` |
| pairPoll | POST | `/api/auth/pair/poll` | `js/login.js:131` |
| pairApprove | POST | `/api/auth/pair/approve` | `js/pair.js:40` |
| users | GET | `/api/auth/admin/users` | not located by grep (security uses `allSessions`, `config`, `audit`) |
| createUser | POST | `/api/auth/admin/users` | `js/security.js` (new account) |
| updateUser | PATCH | `/api/auth/admin/users/<id>` | `js/security.js:148` |
| deleteUser | DELETE | `/api/auth/admin/users/<id>` | `js/security.js` (Delete) |
| setUserPassword | POST | `/api/auth/admin/users/<id>/password` | `js/security.js` (Set a new password) |
| resetUser2fa | POST | `/api/auth/admin/users/<id>/reset-2fa` | `js/security.js` |
| revokeUserSessions | POST | `/api/auth/admin/users/<id>/revoke-sessions` | UNUSED |
| devices | GET | `/api/auth/admin/devices` | `js/account.js:211`, `js/security.js` |
| updateDevice | PATCH | `/api/auth/admin/devices/<id>` | `js/security.js:148`, `:177` |
| deleteDevice | DELETE | `/api/auth/admin/devices/<id>` | `js/account.js:471`, `js/security.js` |
| allSessions | GET | `/api/auth/admin/sessions` | `js/security.js:36` |
| revokeAnySession | DELETE | `/api/auth/admin/sessions/<id>` | `js/security.js` (Sign out) |
| config | GET | `/api/auth/admin/config` | `js/security.js:36` |
| saveConfig | PUT | `/api/auth/admin/config` | `js/security.js:187` |
| audit | GET | `/api/auth/admin/audit?limit=N` | `js/security.js:36` (limit 100) |

### 3c. Direct GET via `getJSON` (`js/api.js:54`)

| Path | Used by |
|---|---|
| `/api/timeline/events?…` (with `start_utc`, `limit`, `order`, channel filters) | `js/bar.js:125`, `js/live.js:945`, `js/events.js:247`, `:277`, `js/playback.js:1092`, `:1136`, `js/timeline.js:136` |
| `/api/timeline/tz` | `js/dvrtime.js:30` (recorder UTC offset, remembered) |
| `/api/timeline/coverage?channel&from_day&to_day` | `js/timeline.js:135`, `js/datepicker.js:104` |
| `/api/timeline/retention` | `js/retention.js:15` |
| `/api/bookmarks?…` | `js/bookmarks.js:112` |
| `/api/export` (list) | `js/exportsTray.js:46` |
| `/api/playback/pool` | `js/playback.js:1006` (shared session budget) |

### 3d. Direct URLs (not fetch; href, src or WebSocket)

| Path | Kind | Used by |
|---|---|---|
| `/api/export/<id>/download` | link, `href` and `click` | `js/exportsTray.js:86`, `js/eventPreview.js:123`, `js/playback.js:1491`, `:1493`, `:1509` |
| `/api/timeline/events.csv?…` | link | `js/events.js:298` |
| `/api/timeline/events/<id>/thumbnail` | `img.src` | `js/events.js:431` |
| `/api/auth/avatar/<userId>?v=N` | `img src` | `js/avatar.js:38` |
| `/api/enhance/<id>/source`, `/api/enhance/<id>/result` | `img src` | `js/enhancePopup.js:580`, `:584` |
| `/ws?src=<stream>` | WebSocket (go2rtc relay) | `js/player.js:83`, `:87` |
| `/api/playback/ws?channel&start&speed` | WebSocket (playback, WebCodecs) | `js/wcplayer.js:32`, `:114` |
| `/login?next=…` | location | `js/api.js:8`, `js/bar.js:155` |
| `sw.js` | service worker register | `js/main.js:205` |

Other network: none found (grep for `EventSource`, `sendBeacon`, `XMLHttpRequest`, `new Image` returned only `sw.js` fetch and the listed paths). No third-party hosts (CSP per AGENTS.md).

### 3e. Polling cadence

- Live event poll 4 s (`js/live.js:71`); visibility resume also polls (`js/live.js:65`).
- Live page rotation 1 s tick (`js/live.js:69`), rotate only when `rotate_seconds > 0`.
- Recorder status poll 15 s, visible tabs only (`js/recorderNotice.js:37`).
- Exports tray poll 2 s active / 30 s idle, hidden tab off (`js/exportsTray.js:7-8`).
- Enhancer job status poll (`js/enhancePopup.js:614`).
- Settings status poll on Status tab (`startStatus` `js/settings.js:508`).

## 4. Gestures and pointer behaviour

| Gesture | Where | Effect | File:line |
|---|---|---|---|
| Mouse wheel over picture | Live tile, playback pane, zoom stage | Zoom at pointer; prevents page scroll | `js/zoom.js:147-157` |
| Trackpad pinch (WebKit gesture events) | Zoom stage; timeline | Zoom | `js/zoom.js:158` (`gChange`); `js/timeline.js:263-264` (`gesturestart`, `gesturechange`) |
| Touch pinch | Zoom stage | Zoom around midpoint | `js/zoom.js:173` (`pinchState`) |
| Drag while zoomed | Zoom stage | Pan (pointer move with clamp) | `js/zoom.js:164-194` (`down`, `move`, `up`) |
| Tap | Zoom stage | Toggle controls (`viewer-tap` after `TAP_MS`) | `js/zoom.js:215` |
| Double-click / double-tap | Zoom stage (tile) | Toggle zoom 2.5× at point | `js/zoom.js:139-146` (`toggleAt`), `js/tile.js:175` (`enableZoom`, `dbl` option) |
| Drag on mini-map | Zoom HUD | Pan | `js/zoomhud.js:33-39` |
| Click on zoom HUD | Zoom HUD | Move to point | `js/zoomhud.js:19`, `:44` (`_panTo`) |
| Long-press (touch only, 480 ms) | Live tile | Show tile action row; vibrate | `js/tile.js:96-109` |
| Right-click on video | Player | Suppressed | `js/player.js:27`; tile `contextmenu` `js/tile.js:109` |
| Click | Tile | Focus camera (opens focus view) | `js/tile.js` `onFocus` |
| Drag tile onto tile | Live arrange mode | Reorder | `js/live.js:637-646` (`dragstart`, `dragover`, `dragleave`, `dragend`) |
| Double-click | Live replay overlay | Toggle fill | `js/live.js:1094` |
| Pointer tap on picture | Focus / immersive viewer | Show or hide chrome | `js/viewer.js:60`, `:110`, `:117-134` |
| Hover / pointer leave | Viewer chrome | Show, schedule hide | `js/viewer.js:110` |
| Scrub drag | Playback timeline | Move playhead (pointer down, move, up, cancel) | `js/timeline.js:201-240` |
| Wheel on timeline | Playback timeline | Zoom or pan | `js/timeline.js:195`, `:300` (`_wheel`) |
| Drag handles / move selection | Export trim bar | Change clip range | `js/playback.js:1409-1424` |
| Drag and double-click reset | Enhancement sliders | Slider value; double-click label resets | `js/enhancePanel.js:64`, `:94` |
| Drag | AI enhancer region / divider / ROI | Move or resize region; drag before/after divider | `js/enhancePopup.js:242-264`, `:328-333`, `:484-517` |
| Drag | Playback flashlight / ROI | Digital flashlight and region | `js/playback.js:598-610` |
| Scroll | Events list | Native scroll and load more | `js/events.js:406` |
| Native ESC | Immersive view | Exit immersive | `js/viewer.js:120` |

Gesture events on the picture dispatch `viewer-gesture` and `viewer-tap` custom events (`js/zoom.js:149`, `:157`, `:201`, `:209`, `:215`).

## 5. Fullscreen behaviour

Requests: `requestFullscreen` at `js/viewer.js:39` (wrapped in `bindViewerToggle` for immersive fallback at `js/viewer.js:14-48`); `js/live.js:758` (restore focus fullscreen after rebuild); `js/enhancePopup.js:639`.

| Surface | Trigger | Behaviour | File:line |
|---|---|---|---|
| Live grid | `F` key or button | Full screen of wall; chrome auto-hides, Esc exits when not native fullscreen | `js/live.js:1229`, `:282`, `:191` (`_bindWallFsAutoHide`), `:226` (`_syncFsControls`) |
| Live focus | `F` or button | Fullscreen the focus element; Esc resets zoom then back to grid | `js/live.js:1206`, `:1212`, `:1063`, `:1176` |
| Live fullscreen + layout change | rebuild | Re-requests fullscreen | `js/live.js:676`, `:758` |
| Instant replay | overlay | Full area overlay; Esc closes | `js/live.js:1041-1047` |
| Playback | `F` key, `pbfs` button, More menu | Immersive playback; bar floats over video in fullscreen | `js/playback.js:172`, `:243`, `:1075`, `:446-447`; `js/bar.js:1-5` comment |
| Playback immersive chrome | timer | Hides after `display.controls_autohide_sec` (min 8 s on touch) | `js/settings.js:315` (hint), `js/viewer.js` |
| AI enhancer | `fullscreen` button | Fullscreen viewer; Esc exits | `js/enhancePopup.js:127`, `:639`, `:649-653` |
| TV mode | Settings confirm flow | One-time auto full screen when LiveView builds | `js/main.js:83-85`, `js/live.js` |
| Wake lock (TV) | Live in TV mode | Screen wake lock; released on destroy | `js/live.js:1287-1289`, `:1324` |
| Element focus with fullscreen | toasts and popovers | Appended to fullscreen element so they remain visible | `js/ui.js:121`, `:234`, `:413` |
| Viewer class fallback | no Fullscreen API | `immersive` class with CSS | `js/viewer.js:14` |

Fullscreen and `fullscreenchange` handlers: `js/viewer.js:132-136`, `js/live.js:1175`, `js/pwa.js:81` (header metrics re-measured on fullscreen change).

## 6. AI enhancer (`js/enhance.js`, `js/enhancePanel.js`, `js/enhancePopup.js`)

Entry points:
- Live tile: "Live enhancement (brightness/contrast/sharpen)" button `data-a=enhance` (`js/tile.js:76`); menu presets and per-parameter sliders (`js/tile.js:331-386`). Applies a WebGL filter pass (`js/enhance.js:265-506`, `LiveEnhancer`-style class; shaders `_initGL` `:280`, blur pass `:380`, flashlight `:410`).
- Playback: "Picture adjustments" (`_toggleEnhanceMenu` `js/playback.js:675`) and "AI frame enhancer" (`_openFrameEnhancer` `js/playback.js:659`, `openEnhancePopup` `js/enhancePopup.js:28`).
- Settings > Enhancement: default modes and fidelity (`js/settings.js:348-365`).

Picture adjustments panel (`js/enhancePanel.js`): groups with expandable state (localStorage `sentinel-eye-adjust-open`), presets (Presets `aria-label` `:56`), reset (`data-x=reset` `:55`), Live filters, Region select (`data-x=roi` `:72`), Digital flashlight (`data-x=flashlight` `:73`, title "Lifts shadows locally around your cursor, like a torch.").

Frame enhancer popup (`js/enhancePopup.js`, 662 lines):
- Title "AI Frame Enhancer" (`:77`), Back (`:79`), Mode select (`aria-label="Mode"` `:82`), Frame strip "Frames, oldest to newest" with paused frame marker (`:87-92`).
- Region: Select a region (`:98`), Edit region (`:93`), Clear (`:92`), Go (`:94`), Crop whole frame (`:101`), Cancel (`:102`), arrow keys move region, Shift for bigger steps (`:100`), rotate box for slanted text ("Turn the box to follow slanted text" `:111`).
- Results: Before / After divider (`:114-115`), "ENHANCED" badge with explanation (`:122`), Fidelity control (`:124-126`), Fullscreen (`:127`), Reset zoom (`:116`).
- Progress: "Decoding frames" (`:395`), "Done" (`:398`), Progress card (`:131`).
- OCR: Read text (`ocr-plate` `:119`, Number plate checkbox remembered in `sentinel-eye-ocr-plate`), Cancel (`:120`), Detected card (`:132`), Read text card (`:133`), Mark / Whole frame (`ocr-mark`, `ocr-whole` `:427-437`).
- Actions: Discard (`:135`), Save result (`:136`, downloads `frame_ENHANCED_<job>.png` at `js/enhancePopup.js:551`), Save source (`:138`, downloads the original).
- Provenance: result always shows ENHANCED badge and the original is kept alongside (AGENTS.md rule; `js/enhancePopup.js:11`).
- Errors: toast "No decoded frame available to enhance yet." (`js/playback.js:663`); job failure shown in panel.

Models: `GET /api/enhance/models`, download via `POST /api/enhance/models/download` (settings, `js/settings.js:367-418`). Status labels Ready, "Needs a model that isn’t installed", "Custom" (`js/settings.js:381-403`).

Custom filter preset persisted as `sentinel.customFilterPreset` (`js/enhance.js:244-258`).

## 7. Persisted client state

### 7a. localStorage (13 keys)

| Key | Value | Default | Set by | Purpose |
|---|---|---|---|---|
| `sentinel-eye-tv-mode` | `'1'` / `'0'` | off | `js/main.js:48-51` | TV mode, per browser; also read by `index.html:10`, `login.html:17`, `pair.html:17` before first paint |
| `sentinel-eye-tv-theme` | `dark` / `light` / `auto` | `dark` | `js/main.js:56-61` | TV appearance |
| `sentinel-eye-tv-quality` | `sub` / `main` / `auto` | `sub` (SD) | `js/main.js:67-69` | TV quality (independent of synced settings) |
| `sentinel-eye-tv-layout` | a layout id | `1x1` | `js/main.js:76-78` | TV grid layout |
| `sentinel-eye-overview-on` | `'1'` / `'0'` | off | `js/main.js:92-94` | Channel-zero overview on this browser |
| `sentinel-eye-bell-seen` | epoch ms | 0 | `js/bar.js:66`, `:103`, `:119` | Notifications unread dot |
| `sentinel.eventsThumbs` | `'1'` / `'0'` | on | `js/events.js:52`, `:184` | Events thumbnails switch |
| `sentinel.hevcBroken` | `'1'` | absent | `js/tile.js:13`, `:17`, `:22` | Set when H.265 fails here; forces H.264 fallback |
| `sentinel.skipEmpty` | `'1'` / `'0'` | off | `js/playback.js:31`, `:67`, `:1112` | Skip empty on Playback |
| `sentinel-eye-dvr-tz` | minutes offset | none (from recorder) | `js/dvrtime.js:16`, `:18`, `:33` | Remembered recorder UTC offset |
| `sentinel-eye-adjust-open` | JSON map of group → bool | `{}` | `js/enhancePanel.js:25`, `:52`, `:105-107` | Expanded groups in Adjust picture |
| `sentinel-eye-ocr-plate` | `'1'` / `'0'` | unset | `js/enhancePopup.js:19`, `:449`, `:468` | "Number plate" checkbox in Read text |
| `sentinel.customFilterPreset` | JSON params | none | `js/enhance.js:244-258` | User's saved custom filter preset |

Note: the two naming styles coexist (`sentinel-eye-*` and `sentinel.*`).

### 7b. sessionStorage (1 key)

| Key | Value | Set by | Purpose |
|---|---|---|---|
| `sentinel.recorderNotice` | dismissed marker | `js/recorderNotice.js:8`, `:21-22` | Dismissed recorder notice for this tab only |

### 7c. Cache Storage and globals

- Cache `sentinel-eye-shell-v36` (`web/sw.js:12`); network-first for shell files (`.js .css .png .svg .json .ico .webmanifest` and `/`, `/index.html`); never caches `/api/`, `/login`, `/pair`, `/js/login.js`, `/js/pair.js`, or cross-origin (`web/sw.js:27-38`); `networkFirst` 2.5 s timeout (`web/sw.js:44-59`).
- `window.SentinelPWA` (`web/js/pwa.js:19-40`): `syncTheme()` and `diagnostics()` for device checks.

### 7d. Cookies

Session cookie set by the server (`js/security.js:73` comment "cookie now set"); no JS cookie access found (`grep -n cookie` only matched that comment).

## 8. PWA, service worker, install and offline

- `web/manifest.json`: `display: standalone`, `display_override` standalone and minimal-ui, icons 192 and 512 (any and maskable), `theme_color` and `background_color` `#09090b`.
- `index.html:7-24`: favicons, apple-touch icon, `apple-mobile-web-app-capable`, `black-translucent` status bar, `<meta name="sentinel-shell" content="adaptive-v36">`.
- `web/js/pwa.js`: detects installed mode (`navigator.standalone` or iOS standalone), toggles `ios-pwa` and `apple-touch-device` classes, pads sticky headers with `.pwa-header-space` (`:42-85`), syncs `theme-color` (`:13-16`).
- `web/sw.js`: installs with `skipWaiting` (`:15-17`), clears old caches on activate (`:19-25`), network-first shell (`:27-59`). No precache list, no offline page.
- Registration: `js/main.js:205` (`navigator.serviceWorker.register('sw.js')`).
- Install prompt: no `beforeinstallprompt` handler (grep returned nothing). Install relies on browser UI.
- Offline: no offline page. When the server is unreachable the app shows "Can't reach the server" (`js/main.js:204-211`). Cached shell only.
- Push, Web Notifications API, Share API, WakeLock (TV only), Clipboard (copy buttons): Wake lock `js/live.js:1288`; Clipboard `js/account.js:36`; Vibration `js/tile.js` (long-press). No push or notifications API.
- Shell revision `adaptive-v36`: `web/sw.js:12` (cache name `sentinel-eye-shell-v36`), `web/css/app.css:73`, `web/index.html:24`, `web/js/pwa.js:10`. `login.html`, `pair.html` and `README.md` were not checked by this scout.

## 9. Error, empty and loading states (catalogue)

| State | Text or behaviour | File:line |
|---|---|---|
| Server unreachable on boot | "Can't reach the server" + Retry | `js/main.js:204-211` |
| Not signed in | redirect to `/login?next=` | `js/main.js:195`, `js/api.js:5-9` |
| Session expired on API (401 `auth_required`) | redirect | `js/api.js:35` |
| Needs 2FA (403 `2fa_required`) | force 2FA account dialog | `js/api.js:36`, `js/main.js:196` |
| Viewer hits Playback/Events | toast and redirect to Live | `js/main.js:139-142` |
| Live: no cameras, admin | "Add recorder" / "Open settings" / "Manage channels" | `js/live.js:127-151` |
| Live: no cameras, viewer | explanation text | `js/live.js:141` (approx) |
| Camera offline | "Offline" badge, tooltip "The camera is not responding — retrying" | `js/tile.js:66`, `:310-311` |
| Stream codec failure | "This browser can't play this camera's video format" | `js/tile.js:34` |
| Stream could not be started | toast | `js/live.js:462`, `:561`, `:701` |
| Instant replay unsupported | toast with reason | `js/live.js:1082` |
| Recorder unreachable or rejected | health notice with Retry and Settings link | `js/recorderNotice.js:51-75`, `js/live.js:132` |
| Recorder breaker (lockout) | notice text and Settings link | `js/settings.js:169` |
| Playback no WebCodecs | message about HTTPS or localhost | `js/playback.js:203` |
| Playback budget full | title tooltip on Playback button | `js/playback.js:143` |
| Playback pane buffering / gap / ok | veil labels | `js/playback.js:917-933` |
| Playback no later or earlier events | toast | `js/playback.js:1093-1095` |
| Events search error | toast "Search failed" | `js/events.js:260` |
| Events CSV before clock known | toast | `js/events.js:296` |
| Export job error | toast "Export failed — <what>" | `js/exportsTray.js:61`, `js/playback.js:1519` |
| Export cancelled | toast "Export cancelled." | `js/eventPreview.js:129` |
| Bell empty | "Nothing in the last 24 hours." | `js/bar.js:128` |
| Enhancer no frame | toast | `js/playback.js:663` |
| Enhancer models missing | "Couldn't check the models." / "Needs a model that isn’t installed" | `js/settings.js:370`, `:394` |
| Login errors | inline `.auth-err`, "Enter your username and password." | `js/login.js:20-24`, `:49` |
| Pairing code expired | "That code expired" card | `js/login.js:142-143` |
| Pair: sign-in off | card linking to Settings | `js/pair.js:58-59` |
| Pair: not admin | "Ask an admin" card | `js/pair.js:64-65` |
| Settings save failed | toast with message | `js/settings.js:647` |

## 10. Oddities and risks (frontend only)

1. Playback Shift-digit shortcuts never fire on US or UK layouts. `js/playback.js:1068-1073` compare `e.key` to `'1'`…`'6'` with `e.shiftKey`, but Shift+digit yields `!`…`^`. There is no `e.code` / `Digit` handling anywhere (grep). The dialog still advertises them (`js/ui.js:361-362`). Verify in a browser before filing.
2. Fail-open UI role on `/api/auth/me` failure. `js/main.js:194` sets a local admin object (`auth_enabled: false, role: 'admin'`) if the call throws. UI gating then shows admin tabs and skips `role-viewer`. The server still enforces, so this is a UI-only issue, but it is the opposite of the fail-closed stance.
3. Shortcut dialog omits `?` itself and Events' `/` (`js/events.js:178`) and Esc behaviours. Keys exist in code but not in the dialog.
4. Two naming schemes for storage keys: `sentinel-eye-*` and `sentinel.*`. Harmless but makes grep for prefixes unreliable.
5. Dead wrappers in `api.js`: `api.retention`, `api.exports`, `authApi.revokeUserSessions` have no caller.
6. Duplicate inline bootstrap script in `index.html:10`, `login.html:17`, `pair.html:17` (same TV-mode code). Each is a separate CSP hash.
7. No PTZ, audio or talk controls in `web/` (grep for `ptz|talk|intercom|microphone|getUserMedia` found nothing).
8. No install prompt handler and no offline page; installability relies on the SW fetch handler and manifest only.
9. Escape handling is split across many capture-phase document listeners. Several dialogs call `stopPropagation`; a missed `stopPropagation` in any new dialog would also close Live focus or Playback.
10. Live `pollEvents` runs every 4 s while Live is open (`js/live.js:71`), and the bell also fetches 24 h of events on open (`js/bar.js:125`). Not a bug, but two independent pollers over the same endpoint.
11. Viewers see the Bookmark button removed only via CSS `html.role-viewer [data-a=bookmark] { display: none !important }` (`css/app.css:1772`) plus JS removal in `js/live.js:577`. Two mechanisms.

## Grep commands used (all run from `/Users/dsameendra/Documents/Code/sentinel-eye/web`)

- `wc -l js/*.js *.html sw.js css/app.css` (file sizes, total 14021 lines including CSS)
- `cat -n js/main.js` (router), `cat -n js/api.js` (wrappers)
- `grep -nE "fetch\(|new WebSocket|EventSource|sendBeacon|getJSON\(|\/api\/|\/ws|/go2rtc|/api2|new Image|src=" js/*.js sw.js *.html` (direct network use)
- `grep -nE "keydown|keyup|keypress|e\.key\b|\.key ===|e\.code|event\.key|key ===|case '[A-Za-z?+=\-]+':" js/*.js` (keyboard)
- `grep -rn "Digit\|e\.code\|\.code ===\|keyCode" js/*.js` (no Digit handling; keyCode only in TV keys)
- `grep -nE "localStorage|sessionStorage|indexedDB|caches\.|cookie" js/*.js sw.js *.html` (storage)
- `grep -nE "addEventListener\('(wheel|pointerdown|touchstart|…)'|ondblclick|touches\.length|dispatchEvent" js/*.js` (gestures)
- `grep -nE "requestFullscreen|exitFullscreen|fullscreenElement|requestPictureInPicture|wakeLock|screen\.orientation|Notification\b|pushManager|beforeinstallprompt" js/*.js` (fullscreen, PWA)
- `grep -noE "(title|aria-label)=\"[^\"]{2,80}\"" js/live.js js/tile.js js/viewer.js js/zoom.js js/zoomhud.js js/layouts.js js/wcplayer.js js/player.js` (control labels)
- `grep -noE "(title|aria-label|data-(a|b|x|g|k|m|act|tab))=\"…\"" js/playback.js js/events.js` and similar for settings, security, account, onboarding, exportsTray, enhance*, bookmarks, eventPreview, timeline, zoomhud, datepicker (control labels)
- `grep -n "toast(" js/*.js` (toast strings)
- `grep -n "^  [a-zA-Z_]*(.*) {$\|^  async …\|^export …" js/*.js` (method lists)
- `grep -noE "\b(api|authApi)\.[a-zA-Z0-9]+" js/*.js` and `grep -ohE … | sort -u` (API usage), plus the unused check `grep -nE "revokeUserSessions|api\.retention|api\.exports\b|…" js/*.js`
- `grep -nE "(_KEY|KEY) = ['\"]" js/*.js` (storage key values)
- `grep -niE "ptz|talk|intercom|microphone|getUserMedia" -r .` (absent features)
- `grep -nE "webrtc|RTCPeer|MediaSource|mse|go2rtc|VideoDecoder|hevc|avc1" js/*.js` (stream tech)
- `grep -nE "beforeinstallprompt|Notification\.|PushManager|offline\.html|navigator\.share" -r . --exclude-dir=vendor` (none found)
- `grep -n "shell-revision" css/app.css` and the `sentinel-shell` meta check (adaptive-v36 consistent)

Not verified by this scout: empty-state strings for Events search results; full sub-menus of Security and Account beyond the labels above; `login.html` and `pair.html` shell revision.
