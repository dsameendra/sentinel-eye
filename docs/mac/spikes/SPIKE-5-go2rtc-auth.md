# SPIKE-5: go2rtc v1.9.14 authentication (PLAN U-14)

Result: **STOP: escalate.** go2rtc v1.9.14 cannot enforce RTSP credentials for loopback clients (no switch exists) and
offers **Basic only** on both its RTSP and API listeners (no Digest at all). Both are the fail-closed conditions of
PLAN U-14 and SEC-b items 2 (ii)/(v) and 4. No argv leak was found. Per the unit's rule, no failing probe tests
(`tools/mac_it_go2rtc_auth_probe.py`) were written: they would encode requirements go2rtc cannot meet, and the design must
change first. **No Live unit (U-31 onward) may start.**

Method: scratch go2rtc `bin/go2rtc` (`go2rtc version 1.9.14 (b5948cf) darwin/arm64`), config in the session scratchpad,
ports 18984 (api), 18954 (rtsp), 18955 (webrtc), rig lock held (`tools/rig_lock.sh`), nothing touched in `data/`, no recorder.
Scratch passwords `APIPASS-xq7Zk2` and `RTSPPASS-m4Wd9` (not the derived ones). Streams: `t_exec` is an `exec:` ffmpeg
`testsrc` publishing to `{output}`; `t_ffm` is `ffmpeg:t_exec#video=h264`. Raw log: `scratchpad/logs/u14.log`.

## Answers

| Question | Answer | Evidence |
|---|---|---|
| (i) key names | `api: username`, `api: password`, `api: local_auth` (bool); `rtsp: username`, `rtsp: password`. RTSP has **no** `local_auth`. | Go struct tags in the binary (`strings bin/go2rtc`): `api` = `Listen, Username, Password, LocalAuth "local_auth", BasePath, StaticDir, Origin, TLSListen, TLSCert, TLSKey, UnixListen, AllowPaths`; `rtsp` = `Listen, Username, Password, DefaultQuery, PacketSize` |
| (ii) API enforced on loopback | **NO** with username/password alone; **YES** only with the extra switch `api.local_auth: true` | below, A1 and A2 |
| (ii) RTSP enforced on loopback | **NO, and no switch exists.** Non-loopback clients are enforced. Loopback DESCRIBE/ANNOUNCE succeed with no credentials and with wrong credentials | R1..R5 |
| (iii) `{output}` / `ffmpeg:` URLs carry credentials | **NO** (go2rtc uses `rtsp://127.0.0.1:18954/<random hex>` and `rtsp://127.0.0.1:18954/t_exec?video&source=...`), but only because loopback RTSP is unauthenticated | P1 |
| (iv) argv scan | **Clean**: 0 occurrences of either scratch password in `ps -ww -axo pid,args` for go2rtc, the `exec:` ffmpeg and the go2rtc-spawned ffmpeg. The DVR password and the second-uid scan were not measured (see Not measured) | P1 |
| (v) listeners with auth on | api TCP 127.0.0.1:18984, rtsp TCP 127.0.0.1:18954, webrtc TCP+UDP 127.0.0.1:18955 (all as configured, loopback) | L1 |
| (vi) schemes | **Basic only** on RTSP (`Www-Authenticate: Basic realm="go2rtc"`) and on API. Digest is never offered; Digest to the API gets 401. RTSP accepts correct Basic from a non-loopback client. go2rtc's own publisher and chained ffmpeg clients send no credentials (loopback, none needed) | R2..R4, A3 |
| WebSocket `/api/ws` | enforced like the HTTP API: 401 without credentials, 101 with correct Basic, 401 with wrong, **only when `local_auth: true`** | W1..W3 |

## Evidence (raw)

A1. username/password set, `local_auth` unset: API ignores credentials on loopback.
```
$ curl -si http://127.0.0.1:18984/api/streams | head -2        -> HTTP/1.1 200 OK  (stream list, incl. exec: source text)
$ curl -s -u sentinel:bad http://127.0.0.1:18984/api -o /dev/null -w '%{http_code}'   -> 200
$ printf 'DESCRIBE rtsp://127.0.0.1:18954/t_exec RTSP/1.0\r\nCSeq: 1\r\n\r\n' | nc -w 2 127.0.0.1 18954  -> RTSP/1.0 200 OK (SDP)
```
A2. `api.local_auth: true` added:
```
no creds           HTTP/1.1 401 Unauthorized   Www-Authenticate: Basic realm="go2rtc"
wrong pw (digest)  401
correct, --basic   200
correct, --digest  401        <- Digest is not supported
GET / (UI)         401
```
A3. Same: only `Basic` is offered by the API.

R1. RTSP listener on `127.0.0.1`, loopback client, no credentials: `RTSP/1.0 200 OK` with SDP (A1 above).
R2. RTSP listener rebound to `:18954`, client connecting to the host LAN address (non-loopback peer), no credentials:
```
RTSP/1.0 401 Unauthorized
Www-Authenticate: Basic realm="go2rtc"
```
R3. LAN peer, `Authorization: Basic` wrong password: `401`; correct password: `RTSP/1.0 200 OK`.
R4. LAN peer, `Authorization: Digest username=..., response="00"`: `401`, again `Www-Authenticate: Basic realm="go2rtc"` only.
R5. Loopback peer, **wrong** Basic credentials: `RTSP/1.0 200 OK` (credentials are not even evaluated). Loopback
`ANNOUNCE rtsp://127.0.0.1:18954/pubtest` with auth on and no credentials: `RTSP/1.0 200 OK` (anyone local can also publish).

W1..W3. WebSocket upgrade to `/api/ws?src=t_exec` with `Origin` matching, `local_auth: true`: no credentials `401`,
correct Basic `101 Switching Protocols`, wrong Basic `401`.

P1. argv scan with both streams running (a client pulled `t_ffm` for 8 s):
```
86758     1 bin/go2rtc -config g2.yaml
87458 86758 ffmpeg -hide_banner -v error -fflags nobuffer -flags low_delay -timeout 5000000 -user_agent go2rtc/ffmpeg -rtsp_flags prefer_tcp -i rtsp://127.0.0.1:18954/t_exec?video&source=ffmpeg:t_exec%23video%3Dh264 -c:v libx264 ... -f rtsp rtsp://127.0.0.1:18954/909e40b3711f8107d73626dca5930c0c
87459 86758 /opt/homebrew/bin/ffmpeg -re -f lavfi -i testsrc=... -f rtsp rtsp://127.0.0.1:18954/2b7ccbddd375e50da02b2425a39898d9
$ ps -ww -axo pid,args | awk '/APIPASS-xq7Zk[2]|RTSPPASS-m4Wd[9]/' | wc -l   -> leaks: 0
```
L1. `lsof` on go2rtc: `TCP 127.0.0.1:18984`, `TCP 127.0.0.1:18954`, `TCP 127.0.0.1:18955`, `UDP 127.0.0.1:18955`.

## Consequences for the design (decision for the orchestrator)

1. SEC-b item 2/4 as written cannot hold: the app's RTSP video path is unauthenticated for every local process, whatever
   credentials are configured, and any local process may publish into streams (R5). Setting `rtsp.username/password` adds
   nothing on a loopback-bound listener (and a LAN-bound one would accept only Basic).
2. The Swift client's "Digest only, never Basic" rule (AC-022) can never be exercised: go2rtc never offers Digest.
3. The API side is workable but Basic only: `api.username/password` plus `api.local_auth: true` gives 401/200 on loopback
   TCP, on the WebSocket, and on `api.unix_listen` (a socket file; the mode shown was `srwxr-xr-x`, so it is not private by
   itself: it needs a `0700` directory; no peer check). Basic over loopback sends the derived API password in a header
   (not in argv).
4. No argv leak was observed because go2rtc embeds no credentials anywhere; that is not evidence the design is safe, only
   that credentials were never needed.
5. Candidates to evaluate in a follow-up (unverified, not tried here): do not use go2rtc's RTSP listener for the app's
   video at all (serve video via the authenticated API `api/ws`/`stream.mp4`, or via the backend, which is already behind
   the app secret); keep the RTSP listener only for go2rtc's own `{output}` publish and bind it so other uids cannot
   reach it (not possible on a TCP loopback port; would need an isolation mechanism, not found yet); or re-scope SEC-b
   item 4 and AC-022 (a design decision, not for this unit).

## Not measured

- The DVR password and the real derived passwords in argv (the scratch passwords stand in; with auth never reaching
  loopback clients, go2rtc had nothing to embed).
- `sudo -u _nobody ps`: sudo here refused (`sudo: unknown user _nobody`, `sudo: error initializing audit plugin
  sudoers_audit`), so whether macOS shows other users' argv is unrecorded (LO/MR).
- Chained-ffmpeg and `hikrelay.py` argv with a real recorder source (needs the fake camera rig; moot until the design changes).
