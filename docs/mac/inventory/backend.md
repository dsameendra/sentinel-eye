# Backend surface inventory (from code)

Scope: `app/*.py` only, read from source at branch `macapp`. Nothing was run against a recorder and `data/`/`.env` were not read. Generated route rows come from `ROUTE_ROLES`/`PUBLIC` in `app/auth_api.py` via `required_role()`, so the role column reflects the real matching order (first match wins; `/api/` with no match = admin).

## Counts (for completeness checks)

| Item | Count | Where |
|---|---|---|
| HTTP route decorators | **67** | server.py 34 (incl. `/login`, `/pair` sharing one handler), auth_api.py 33 (prefix `/api/auth`) |
| Unique HTTP handler functions | 66 | `/login` and `/pair` share `auth_page` |
| WebSocket routes | **2** | `/api/playback/ws`, `/ws` |
| Mounted static app | 1 | `app.mount("/", NoCacheStatic(... web/), html=True)` at server.py:1107, catches every unmatched GET |
| `@app.middleware` | 1 | `security_headers` (server.py:137), plus `auth_api.gate` via `app.middleware("http")(auth_api.gate)` (server.py:98) |
| Settings fields (leaf) | see section 3 | app/settings.py |
| ROUTE_ROLES entries | 10 | auth_api.py:79-88 |

Role tally over the 67 HTTP routes: admin 20, operator 26, viewer 12, public 9. Sum 67.

## 1. HTTP routes

Role column: `public (PUBLIC)` = matched by the `PUBLIC` regex, no sign-in needed. Others are the role the gate requires. Every row matched an explicit `ROUTE_ROLES` rule; none fell through to the `unmatched→admin` fallback. `{param}` segments were matched as `1` (only matters for the `\d+` bookmark rule).

| # | Method | Path | Handler (file:line) | Role |
|---|---|---|---|---|
| 1 | GET | `/login` | `auth_page` (app/server.py:153) | public (PUBLIC) |
| 2 | GET | `/pair` | `auth_page` (app/server.py:154) | public (PUBLIC) |
| 3 | GET | `/api/settings` | `get_settings` (app/server.py:224) | viewer |
| 4 | PUT | `/api/settings` | `put_settings` (app/server.py:233) | admin |
| 5 | POST | `/api/recorder/retry` | `recorder_retry` (app/server.py:264) | admin |
| 6 | PUT | `/api/display` | `put_display` (app/server.py:276) | operator |
| 7 | POST | `/api/test` | `test_connection` (app/server.py:303) | admin |
| 8 | POST | `/api/discover` | `discover` (app/server.py:310) | admin |
| 9 | GET | `/api/status` | `status` (app/server.py:319) | public (PUBLIC) |
| 10 | GET | `/api/timeline/coverage` | `timeline_coverage` (app/server.py:349) | operator |
| 11 | GET | `/api/timeline/events` | `timeline_events` (app/server.py:408) | operator |
| 12 | GET | `/api/timeline/events.csv` | `timeline_events_csv` (app/server.py:490) | operator |
| 13 | GET | `/api/timeline/events/{event_id}/thumbnail` | `event_thumbnail` (app/server.py:509) | operator |
| 14 | GET | `/api/timeline/calibration` | `timeline_calibration` (app/server.py:539) | operator |
| 15 | GET | `/api/timeline/retention` | `timeline_retention` (app/server.py:545) | operator |
| 16 | GET | `/api/playback/pool` | `playback_pool` (app/server.py:555) | operator |
| 17 | POST | `/api/bookmarks` | `create_bookmark` (app/server.py:581) | operator |
| 18 | GET | `/api/bookmarks` | `get_bookmarks` (app/server.py:624) | operator |
| 19 | PATCH | `/api/bookmarks/{bookmark_id}` | `update_bookmark` (app/server.py:638) | operator |
| 20 | DELETE | `/api/bookmarks/{bookmark_id}` | `remove_bookmark` (app/server.py:654) | operator |
| 21 | POST | `/api/export` | `create_export` (app/server.py:669) | operator |
| 22 | GET | `/api/export` | `export_list` (app/server.py:706) | operator |
| 23 | GET | `/api/export/signing-key` | `export_signing_key` (app/server.py:713) | operator |
| 24 | DELETE | `/api/export/{job_id}` | `export_cancel` (app/server.py:721) | operator |
| 25 | GET | `/api/export/{job_id}` | `export_status` (app/server.py:733) | operator |
| 26 | GET | `/api/export/{job_id}/download` | `export_download` (app/server.py:741) | operator |
| 27 | POST | `/api/enhance` | `create_enhance` (app/server.py:785) | operator |
| 28 | GET | `/api/enhance/models` | `enhance_models_status` (app/server.py:811) | operator |
| 29 | POST | `/api/enhance/models/download` | `enhance_models_download` (app/server.py:823) | operator |
| 30 | GET | `/api/enhance/{job_id}` | `enhance_status` (app/server.py:839) | operator |
| 31 | GET | `/api/enhance/{job_id}/result` | `enhance_result` (app/server.py:847) | operator |
| 32 | GET | `/api/enhance/{job_id}/source` | `enhance_source` (app/server.py:855) | operator |
| 33 | POST | `/api/enhance/{job_id}/ocr` | `enhance_ocr` (app/server.py:879) | operator |
| 34 | GET | `/api/timeline/tz` | `timeline_tz` (app/server.py:900) | operator |
| 35 | GET | `/api/auth/me` | `me` (app/auth_api.py:200) | public (PUBLIC) |
| 36 | POST | `/api/auth/login` | `login` (app/auth_api.py:211) | public (PUBLIC) |
| 37 | POST | `/api/auth/login/totp` | `login_totp` (app/auth_api.py:235) | public (PUBLIC) |
| 38 | POST | `/api/auth/logout` | `logout` (app/auth_api.py:260) | public (PUBLIC) |
| 39 | POST | `/api/auth/password` | `change_password` (app/auth_api.py:276) | viewer |
| 40 | PATCH | `/api/auth/profile` | `update_profile` (app/auth_api.py:289) | viewer |
| 41 | PUT | `/api/auth/avatar` | `update_avatar` (app/auth_api.py:304) | viewer |
| 42 | GET | `/api/auth/avatar/{user_id}` | `avatar_photo` (app/auth_api.py:318) | viewer |
| 43 | POST | `/api/auth/totp/begin` | `totp_begin` (app/auth_api.py:337) | viewer |
| 44 | POST | `/api/auth/totp/confirm` | `totp_confirm` (app/auth_api.py:344) | viewer |
| 45 | POST | `/api/auth/totp/disable` | `totp_disable` (app/auth_api.py:368) | viewer |
| 46 | POST | `/api/auth/totp/recovery` | `totp_recovery` (app/auth_api.py:378) | viewer |
| 47 | GET | `/api/auth/sessions` | `my_sessions` (app/auth_api.py:388) | viewer |
| 48 | DELETE | `/api/auth/sessions/{sid}` | `revoke_my_session` (app/auth_api.py:395) | viewer |
| 49 | POST | `/api/auth/sessions/revoke-others` | `revoke_my_other_sessions` (app/auth_api.py:405) | viewer |
| 50 | POST | `/api/auth/pair/start` | `pair_start` (app/auth_api.py:414) | public (PUBLIC) |
| 51 | POST | `/api/auth/pair/poll` | `pair_poll` (app/auth_api.py:425) | public (PUBLIC) |
| 52 | POST | `/api/auth/pair/approve` | `pair_approve` (app/auth_api.py:443) | admin |
| 53 | GET | `/api/auth/admin/users` | `admin_users` (app/auth_api.py:458) | admin |
| 54 | POST | `/api/auth/admin/users` | `admin_create_user` (app/auth_api.py:463) | admin |
| 55 | PATCH | `/api/auth/admin/users/{user_id}` | `admin_update_user` (app/auth_api.py:483) | admin |
| 56 | DELETE | `/api/auth/admin/users/{user_id}` | `admin_delete_user` (app/auth_api.py:489) | admin |
| 57 | POST | `/api/auth/admin/users/{user_id}/password` | `admin_set_password` (app/auth_api.py:495) | admin |
| 58 | POST | `/api/auth/admin/users/{user_id}/reset-2fa` | `admin_reset_2fa` (app/auth_api.py:504) | admin |
| 59 | POST | `/api/auth/admin/users/{user_id}/revoke-sessions` | `admin_revoke_user` (app/auth_api.py:510) | admin |
| 60 | GET | `/api/auth/admin/devices` | `admin_devices` (app/auth_api.py:517) | admin |
| 61 | PATCH | `/api/auth/admin/devices/{user_id}` | `admin_update_device` (app/auth_api.py:532) | admin |
| 62 | DELETE | `/api/auth/admin/devices/{user_id}` | `admin_delete_device` (app/auth_api.py:538) | admin |
| 63 | GET | `/api/auth/admin/sessions` | `admin_sessions` (app/auth_api.py:544) | admin |
| 64 | DELETE | `/api/auth/admin/sessions/{sid}` | `admin_revoke_session` (app/auth_api.py:550) | admin |
| 65 | GET | `/api/auth/admin/config` | `admin_config` (app/auth_api.py:559) | admin |
| 66 | PUT | `/api/auth/admin/config` | `admin_set_config` (app/auth_api.py:565) | admin |
| 67 | GET | `/api/auth/admin/audit` | `admin_audit` (app/auth_api.py:571) | admin |

Oddities on the HTTP side: `/api/status` is public, but anonymous callers get only `{"go2rtc": up}` (server.py:319-330). The default FastAPI `/docs`, `/redoc` and `/openapi.json` are not disabled (`FastAPI(title=...)` at server.py:92), so they exist and fall through to the non-`/api/` viewer fallback. Not checked at runtime.

## 2. WebSocket routes

| Path | Handler (file:line) | `_ws_admit` role | Client to server | Server to client |
|---|---|---|---|---|
| `/api/playback/ws` | `playback_ws` (app/server.py:941) | `viewer` if `start` is inside the replay window, else `operator` (server.py:943) | JSON `seek{t,scale}`; `speed{scale}` (operator+ only); `hold`; `resume`. Other text ignored | JSON `queued`, `error`, `feed`, `playing`, `segment`; binary frames `[1-byte keyframe flag][8-byte BE float t][payload]` |
| `/ws` | `ws_proxy` (app/server.py:1060) | `viewer` (server.py:1062) | Browser text/binary relayed unchanged to go2rtc `ws://127.0.0.1:API_PORT/api/ws?src=` | go2rtc text/binary relayed unchanged |

Both run the Origin-vs-Host check after the admit (close 1008 on mismatch). `_ws_admit` closes with 4401 (not signed in) or 4403 (forbidden or limited). Revoked sessions are closed with 4401 through `_close_revoked`.

## 3. Settings fields (app/settings.py)

Persisted at `data/settings.json` (0600, written via tmp file then `os.replace`). On first run `_migrate_env()` seeds from `ROOT/.env` (DVR_HOST, DVR_USER, DVR_PASS, DVR_KEY) and creates 8 channels.

| Model.field | Type | Default | Notes / visibility |
|---|---|---|---|
| `connection.host` | str (regex `[A-Za-z0-9._-]+`) | `""` | Admin only. Non-admin GET gets only `configured` |
| `connection.rtsp_port` | int 1-65535 | 554 | Admin only |
| `connection.http_port` | int 1-65535 | 80 | Admin only (ISAPI camera names) |
| `connection.username` | str | `"admin"` | Admin only |
| `connection.password` | str | `""` | **Secret.** Never sent: `public()` blanks it; admin gets `has_password` only |
| `connection.encrypted` | bool | False | Admin only |
| `connection.key` | str (max 16 bytes) | `""` | **Secret** (Hikvision verification code). `public()` blanks it; admin gets `has_key` only |
| `connection.channel_zero` | bool | False | Visible to all (the only connection field a viewer gets) |
| `connection.channel_zero_path` | str (RTSP path) | `""` | Admin only |
| `channels[].id` | str `[A-Za-z0-9]{1,16}` | `"c"+random hex` | Visible to all |
| `channels[].channel` | int 1-999 | 1 | Visible to all |
| `channels[].name` | str | `""` | Visible to all |
| `channels[].enabled` | bool | True | Visible to all |
| `channels[].sub_fps` / `main_fps` | float 0.5-120 or `"auto"` | `"auto"` | Visible to all |
| `channels[].aspect` | `auto`/`16:9`/`4:3`/`native` | `"auto"` | Visible to all |
| `channels[].sub_path` / `main_path` / `playback_path` | str (RTSP path, starts with `/`, no spaces) | `""` | Visible to all (paths, not credentials) |
| `display.layout` | `1x1`…`2+8` | `"3x3"` | PUT `/api/display` is operator |
| `display.quality` | `sub`/`main`/`auto` | `"auto"` | as above |
| `display.main_codec` | `passthrough`/`h264` | `"h264"` | as above |
| `display.fit` | `contain`/`cover` | `"contain"` | as above |
| `display.rotate_seconds` | int 0-600 (0 < v < 10 becomes 10) | 0 | as above |
| `display.theme` | `auto`/`dark`/`light` | `"auto"` | as above |
| `display.order` | list[str] | `[]` | as above |
| `display.controls_autohide_sec` | float 1.0-10.0 | 2.6 | as above |
| `display.snapshot_quality` | float 0.5-1.0 | 0.92 | as above |
| `display.enhance_default_preset` | `off`/`night`/`haze`/`sharpen`/`wdr`/`retinex`/`rainsnow` | `"off"` | as above |
| `display.enhance_default_mode` | `auto`/`face`/`plate`/`general` | `"auto"` | as above |
| `display.enhance_default_fidelity` | float 0.0-1.0 | 0.5 | as above |
| `display.enhance_upscaler` | str (model id; unknown falls back to default) | `"realesrgan"` | as above |
| `display.enhance_face_model` | str | `"gfpgan-1.4"` | as above |
| `display.enhance_plate_model` | str | `"cct-s-v2-global-model"` | as above |

Who can write settings: `PUT /api/settings` is admin (ROUTE_ROLES `*` `/api/(settings|test|discover)`). `GET /api/settings` for a non-admin returns `connection` reduced to `{channel_zero, configured}` (server.py:224-231). `/api/test` and `/api/discover` are admin.

## 4. Role model and sign-in

- **Roles:** `ROLES = ("viewer", "operator", "admin")` (auth.py:18). `Principal.can(role)` compares ranks.
- **viewer:** live view, the Settings GET for a redacted connection, the playback WebSocket only inside the replay window, `/ws` live relay, own account routes under `/api/auth` (password, profile, avatar, own TOTP, own sessions), `/api/status`.
- **operator:** timeline, events, thumbnails, calibration/retention, playback pool, bookmarks (PATCH/DELETE also check ownership), export (create, list, status, download, signing key, cancel), enhancer (create, models, result, source, OCR, download models), `PUT /api/display`, `/api/timeline/tz`, playback `seek`/`speed` over the WebSocket.
- **admin:** Settings PUT, recorder retry, test and discover, all `/api/auth/admin/*` routes, `/api/auth/pair/approve`.
- **Device (TV) users:** `kind="device"`, cannot be admin (auth.py update_user returns 422). Device sessions last `DEVICE_TTL = 365 days` (auth.py:23).
- **Limited sessions:** an admin with `require_2fa_admin` who has not enrolled TOTP gets 403 `2fa_required` on everything except `LIMITED_OK` (`/api/auth/me`, `logout`, `password`, `totp/*`).
- **LAN bypass:** `bypass_cidrs` gives `viewer` or `operator` (never admin), only when no proxy headers are present (auth.py:863).
- **Sign-in off:** when there are no accounts (`auth.enabled()` is false), `principal_for` returns role **admin** for every request (auth_api.py:58-61). The first admin comes from `SENTINEL_ADMIN_USER`/`SENTINEL_ADMIN_PASSWORD` (auth.py:393), and only while no user exists.
- **Password hashing:** scrypt (`n=2**15, r=8, p=1`, auth.py:30). An unknown user still runs the same scrypt work to avoid revealing usernames.
- **TOTP:** RFC 6238 implemented in `auth.py` (`totp_at`, around line 408), pending secret held in memory for 600 s, 10 recovery codes stored as hashes. Login then uses a challenge (`CHALLENGE_TTL = 300`).
- **Cookie:** `se_session`, HttpOnly, SameSite=Strict, Secure when the request is HTTPS (auth_api.py:17, 148). Persistent when "remember" is set (30 days), otherwise `session_hours` (default 12). Sliding expiry, refreshed at most once a minute (auth.py:520-543). Only the SHA-256 of the token is stored.
- **Login rate limit:** `RateLimiter` (auth.py:771) allows 5 free failures, then backoff doubling to a 900 s cap; failure memory forgotten after 3600 s.
- **TV pairing:** `pair/start` returns a device code and an 8-character user code (no 0/O, 1/I/L), TTL 600 s, max 5 pending per IP. An admin approves with `pair/approve`; the TV polls `pair/poll`, which hands back a session once.
- **Revocation:** `auth.on_revoke` closes any open WebSocket for that session (4401).
- **Audit:** `auth.audit()` log, kept 90 days (`AUDIT_DAYS`), readable at `/api/auth/admin/audit`.
- **Recovery CLI:** `python3 app/auth.py {list-users, reset-password USER, disable-2fa USER, revoke-sessions USER, disable-auth}`.

**Recorder lockout breaker** (`app/recorder_guard.py`): a marker file `data/recorder_auth_failed.json` (0600) holds a scrypt fingerprint of the rejected credentials. It is set on the first recorder rejection of credentials that were actually sent. `tripped()`/`check()` make every automatic login fail fast with `MESSAGE`. `login_lock()` serialises logins across processes using `data/recorder_login.lock`. Cleared when a changed connection is saved in Settings, or by `POST /api/recorder/retry`. `/api/test` and `/api/discover` never check or trip it. Recorder error strings are trimmed for non-admins in `/api/status`.

## 5. Background loops, child processes, env, CLI, data files

**Startup order** (`lifespan`, server.py:75-89): `hwaccel.current()` (threadpool, encoder choice) → `Go2rtc.start()` → `PlaybackService.start()` → `exportmod.load_jobs()` → `exportmod._sweep_old_jobs()` → `enhance_ai._sweep_old_jobs()`. Shutdown: `g.stop()`, `p.stop()`. `auth.bootstrap_from_env()` runs at import time (server.py:30), before the app starts.

**Long-lived threads:**
- `Go2rtc._watchdog` (go2rtc.py:121, polls every 3 s, respawns go2rtc).
- `PlaybackService` loops (playback_service.py, `_spawn` at line 109): TZ read every 3600 s (`TZ_PERIOD_S`), calibration every 60 s, backfill every 3600 s, coverage every 1800 s, prune every 86400 s (first pass waits 600 s). Also the alertStream `AlertStreamSubscriber` (events.py:253, started on each `reload`, playback_service.py:188). Backfill spaces DVR requests 0.3 s apart (`RATE_DELAY`).
- `hikrelay` `watch_parent` thread (hikrelay.py:529), so the relay exits when its parent dies.

**On-demand threads:** export worker (export.py:290, `JOB_TTL` 2 h), enhancer job (enhance_ai.py:83), model download (enhance_models.py:288), playback reader per WebSocket (playback_session.py:209), plus per-request asyncio tasks in the WS handlers.

**Child processes:**
- `bin/go2rtc -config data/go2rtc.yaml` (go2rtc.py:104). stdout and stderr go to `data/go2rtc.log`, which rotates.
- go2rtc spawns `sys.executable app/hikrelay.py stream --settings data/settings.json ...` per stream as `exec:` sources (go2rtc.py:25). The relay is the RTSP/ISAPI client with Hikvision decryption.
- `ffmpeg` and `ffprobe` from hikrelay.py (lines 460, 546, 577, 580), timebase.py:70 (OSD read), thumbnails.py:135, export.py:420, hwaccel.py:51 (test encode).
- `git -C ROOT describe` (export.py:151), used to stamp the export version.

**Env vars read:**
- `SENTINEL_DATA`: data dir (settings.py:9, recorder_guard.py:62). Used by tests.
- `SENTINEL_API_PORT` (1984), `SENTINEL_RTSP_PORT` (8554), `SENTINEL_WEBRTC_PORT` (8555): go2rtc (go2rtc.py:8-10).
- `SENTINEL_ADMIN_USER`, `SENTINEL_ADMIN_PASSWORD`: first admin (auth.py:394).
- `SENTINEL_HWACCEL` (hwaccel.py:4): forced encoder choice. `SENTINEL_HWACCEL_RESOLVED` is written by `hwaccel.export()` (hwaccel.py:13).
- `HIKRELAY_FFLOG` (default `error`): ffmpeg log level for the relay (hikrelay.py:460).
- `SSL_CERT_FILE` is set by enhance_ai.py:481 to certifi's bundle.
- `ROOT/.env` is read (not env vars) only by `_migrate_env` on first run (settings.py:189).

**CLI args:**
- `app/auth.py`: the recovery commands listed in section 4.
- `app/hikrelay.py`: subcommands `stream` and `probe`, each with `--settings`, `--channel-id`, `--kind main|sub`, and `--out` / `--transcode` for probe.
- `app/timebase.py`: optional channel numbers as argv (timebase.py:259).
- Server itself: uvicorn `--app-dir app server:app` (from run.sh, outside `app/`).

**Files written under `data/`** (`data/` is never committed):

| Path | Writer | Notes |
|---|---|---|
| `settings.json` | settings.py `save()` | 0600, atomic replace; holds the recorder password |
| `auth.db` | auth.py | SQLite: users, sessions (hashed), recovery codes, pairings, audit, config |
| `avatars/` | auth.py `set_avatar` | user photos |
| `playback.db` | db.py | SQLite cache (events, coverage, calibrations, bookmarks, thumbnail rows); safe to delete |
| `thumbnails/` | thumbnails.py | cached JPEG thumbnails |
| `go2rtc.yaml` | go2rtc.py | regenerated each start |
| `go2rtc.log` | go2rtc.py | rotated (`rotate_log`) |
| `exports/` | export.py | per job dir, `clip_*.mp4`, `manifest.json`, `signature.json`, zip, `jobs.json` |
| `export_signing_key.pem` | export.py | Ed25519 private key, 0600 |
| `enhance/` | enhance_ai.py | per-job dirs (swept after TTL) |
| `models/` | enhance_models.py | downloaded, pinned and checksum-verified |
| `recorder_auth_failed.json` | recorder_guard.py | lockout marker, 0600 |
| `recorder_login.lock` | recorder_guard.py | cross-process login lock |

Read-only: `ROOT/.env` (first-run migration only).

## 6. External binaries and resolution

| Binary | Invoked from | How resolved |
|---|---|---|
| `go2rtc` | go2rtc.py:12, 104 | Hard path `ROOT/bin/go2rtc` (fetched by `run.sh setup`). No PATH lookup and no env override |
| `ffmpeg` | hikrelay.py, timebase.py, thumbnails.py, hwaccel.py, export/ffprobe paths | Plain name, so found on PATH. No override env var (only `HIKRELAY_FFLOG` sets log level) |
| `ffprobe` | hikrelay.py:577, export.py:420 | PATH |
| `git` | export.py:151 | PATH; errors are caught (version stamp falls back) |
| `python` (`sys.executable`) | go2rtc.py:25 | the interpreter running the server, to start hikrelay.py |
| Python libs (basicsr, GFPGAN, etc.) | enhance_ai.py | in-process, optional. Only from `tools/install_enhance_deps.sh`; the server degrades when they are missing |

## Oddities and things to check

1. **Sign-in off is full admin for everyone.** When there are no accounts, `principal_for` returns admin for any request (auth_api.py:58). That is fine on a trusted LAN, but any device that can reach port 8007 gets Settings and the recorder password writes.
2. **Default FastAPI docs** (`/docs`, `/redoc`, `/openapi.json`) are not disabled. They are not under `/api/`, so the gate treats them as viewer-level. Confirm at runtime.
3. **Static mount at `/`** serves any unmatched path (viewer fallback), so there is no separate 404 role.
4. **Operator-level signing key:** `GET /api/export/signing-key` is operator and returns the public key and fingerprint only (signing_key_info). Confirm the private key never leaves `export_signing_key.pem`.
5. **Connection channel-zero and channel path fields** are visible to viewers (paths, not credentials). Recorder host and ports are not.
6. **Binary resolution is inconsistent:** go2rtc is pinned to `ROOT/bin`, but ffmpeg, ffprobe and git come from PATH, so a different ffmpeg on PATH changes behaviour silently.
7. **`/api/timeline/tz`** is not in the explicit list of `ROUTE_ROLES` lines, but the `/api/(timeline|...)` operator rule covers it.
8. **`auth.py` TOTP** is hand-rolled (not pyotp). Worth a test vector check in `test_auth_core.py`.
