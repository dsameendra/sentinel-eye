# SPIKE-8: shrinking go2rtc's local exposure (go2rtc 1.9.14)

Follows SPIKE-5 (go2rtc cannot require RTSP credentials on loopback) and SPIKE-7 (app live video goes through the
backend's `/ws` proxy). Goal: leave go2rtc as little reachable surface as possible.

Method: `bin/go2rtc` `go2rtc version 1.9.14 (b5948cf) darwin/arm64`, scratch configs/logs under the session scratchpad
`spike8/` (not committed), loopback ports 196xx only, fake sources (`ffmpeg testsrc`, plus a second go2rtc acting as
the camera RTSP server on 19610). No recorder, no `data/`. Raw run log: `scratchpad/logs/spike8.log`. Only exception to
"scratch under scratchpad": the unix-socket dirs were made under `/tmp` (short path); removed afterwards.

## Summary

| # | Result |
|---|---|
| E1 | `rtsp: listen: ""` works and the process starts, but **`exec:... {output}` and every `ffmpeg:` source then fail with `exec: rtsp module disabled`**. Plain `rtsp://` camera sources and `exec:` **pipe mode** (`-f mpegts -`, `-f hevc -`) work. |
| E2 | Names are not enumerable over RTSP (404 everywhere, no echo). **But anyone local who knows a name can ANNOUNCE/RECORD into it** (added as a second producer); unknown names cannot be created. |
| E3 | `api.unix_listen` + `api.listen: ""` works: no TCP API port, `local_auth` enforced on the socket, `/api/ws` MSE works over it. Socket mode follows umask (needs a 0700 dir, or umask 077); path > 103 bytes fails to bind **and go2rtc keeps running without an API**. |
| E4 | Same RTSP port rebinds in ~15-25 ms. A squatter that grabs the port in the gap does **not** receive the exec publish: go2rtc logs the bind error, keeps running, and exec then refuses (`rtsp module disabled`). |
| E5 | v1.9.15, v1.10.0, v1.11.0 exist. **v1.11.0 still exempts loopback from RTSP auth** (no switch). 1.11 makes `ffmpeg:` use NUT pipes by default (no RTSP needed there); `{output}` still needs the RTSP module. |
| E6 | `webrtc: listen: ""` does **not** disable WebRTC. `/api/webrtc` and a `webrtc/offer` message inside `/api/ws` still work and open wildcard UDP sockets. Default config contacts STUN off-LAN (measured). `ice_servers: []` stops that (measured: 0 bytes out). `allow_paths` blocks `/api/webrtc` but **not** the WebRTC offer carried over `/api/ws`. |
| E7 | MSE over `/api/ws` works with WebRTC unlistened, `ice_servers: []` and `allow_paths: [/api/ws]`. |

## Recommended go2rtc config (Mac app)

```yaml
api:
  listen: ""                       # no TCP API
  unix_listen: "<0700 dir>/g.sock" # dir created by the app, abs path <= 100 bytes, start with umask 077
  username: sentinel
  password: <derived>
  local_auth: true
  allow_paths: ["/api/ws"]         # (HTTP paths only; see E6) add "/api/streams" if the backend needs it
rtsp:
  listen: ""                       # only if every source is pipe-mode (below); else keep 127.0.0.1:<port>
webrtc:
  listen: ""                       # not a disable switch (E6), but no media port
  ice_servers: []                  # no STUN/off-LAN contact
streams:
  <name>: "exec:... -f mpegts -"   # pipe mode instead of {output}
```
Backend `ws_proxy` must forward only `{"type":"mse"...}` client messages, and drop `webrtc/*` (E6). If RTSP must stay
(encrypted-recorder relay as it is today: `exec:...hikrelay... --out {output}`), keep it on 127.0.0.1, use `<32 hex>_..`
names (E2), and treat local publish-into-known-name as an accepted local risk or move hikrelay to pipe mode.
Changing hikrelay to write `-f mpegts -` to stdout (instead of `-f rtsp {output}`) is the way to drop RTSP entirely;
the `{output}` replacement is untested against real H.265/timing (`tools/NOTES.md` pitfalls) and needs its own unit.
LAN mode (browsers need WebRTC): `webrtc: {listen: ":<port>", ice_servers: [], candidates: ["<lan ip>:<port>"]}`.

## E1 RTSP listener disabled

Config `rtsp: listen: ""`; log shows no `[rtsp] listen` line; lsof lists only the API and webrtc sockets.
Each source was pulled with `curl /api/stream.mp4?src=<name>` (bytes received; a working stream gives >100 KB, errors
give a few dozen bytes). Camera = second go2rtc (RTSP on 19610) serving an H.264 and an H.265 test stream.
```
cam_rtsp (rtsp://127.0.0.1:19610/cam)                  bytes=160403   WORKS
ex_out   (exec: ffmpeg ... -f rtsp {output})            bytes=36       streams: exec: rtsp module disabled
ex_pipe_ts  (exec: ffmpeg ... -f mpegts -)              bytes=157440   WORKS
ex_pipe_ts2 (exec: ... -f mpegts -#video=h264)          bytes=157440   WORKS
ex_pipe_h264 (exec: ... -f h264 -)                      bytes=157440   WORKS
ex_h265_pipe (exec: libx265 -f mpegts -)                bytes=148564   WORKS
ex_h265_copy_pipe (exec: libx265 -f hevc -)             bytes=45728    WORKS
ex_transc_pipe (exec: ffmpeg -i rtsp://cam265 -c:v libx264 -f mpegts -)  bytes=102518  WORKS (transcode done inside exec)
ex_pipe_mjpeg (exec: -f mjpeg -)                        codecs not matched: video:JPEG => video:H264, video:H265, audio:AAC
ffm_cam  (ffmpeg:cam_rtsp#video=h264)                   streams: exec: rtsp module disabled
ffm_ex   (ffmpeg:ex_pipe_ts#video=h264)                 streams: exec: rtsp module disabled
```
Mapping to `app/go2rtc.py`: `rtsp://` camera source works; `exec:... {output}` (hikrelay, encrypted recorders) and
`ffmpeg:...#video=h264` (the `_main_h264` stream) do not. Pipe mode (`-f mpegts -`, no `{output}`) works for H.264 and
H.265 and replaces both; the `_main_h264` transcode can be an exec with ffmpeg doing `-c:v libx264 ... -f mpegts -`.

## E2 RTSP with unguessable names (`0123456789abcdef0123456789abcdef_c1_main`, listener 127.0.0.1)
```
OPTIONS *                       RTSP/1.0 200 OK  Public: OPTIONS, SETUP, TEARDOWN, DESCRIBE, PLAY, PAUSE, ANNOUNCE, RECORD
OPTIONS /                       200 (same)
DESCRIBE /  | * | /api/streams | /nonexistent | /<8 hex> | /<16 hex>_c1_ | /ffff..ff_c1_main   -> RTSP/1.0 404 Not Found (Cseq only; no name echoed)
GET_PARAMETER /                 connection closed, log: unsupported method: GET_PARAMETER
DESCRIBE /<correct name>        200 OK + SDP     (control)
```
No listing/enumeration method exists on the RTSP port (`/api/streams`-style paths are 404). Publishing (`ffmpeg -f rtsp -rtsp_transport tcp`):
```
A. new name /evilnew            ffmpeg "Broken pipe"; /api/streams never listed evilnew  (new names are NOT created)
B. into the active real name    producers: [exec(none)->'', 127.0.0.1:56269 Lavf63.1.102] + attacker [127.0.0.1:56272 Lavf63.1.102]  -> HIJACK JOINS
C. into an idle existing name   producers: [exec..., 127.0.0.1:56278 Lavf63.1.102]                                                 -> accepted
```
Which producer feeds the consumers was not measured (the attacker is attached as a producer). Conclusion: random names
stop guessing/enumeration, not an attacker who already knows a name (e.g. from a process listing or the API).

## E3 `api.unix_listen`
```
api: {listen: "", unix_listen: /tmp/s8u.cldm/g.sock, username: sentinel, password: APIPASS-s8, local_auth: true}
$ ls -ld dir; ls -l dir   drwx------ /tmp/s8u.cldm  /  srwxr-xr-x g.sock       (mode from default umask 022)
lsof -i on go2rtc         only the webrtc 127.0.0.1:19603 TCP/UDP; no API TCP port;   log: [api] listen addr=/tmp/s8u.cldm/g.sock
no creds -> 401   wrong -> 401   correct (-u, --unix-socket) -> 200
/api/ws over the socket (websockets.unix_connect, Origin header set): none 401, wrong 401, correct -> 101 and MSE init + fragments
  MSE ... {"type":"mse","value":"video/mp4; codecs=\"avc1.640029\""} <bin 675> <bin 8380> ... bytes 12815
umask 077, dir 0755 -> srwx------ g.sock
path 124 bytes: ERR [api] listen error="listen unix .../g.sock: bind: invalid argument"   (process keeps running, no API)
tempfile.gettempdir() = /var/folders/.../T (49 chars) + "/<dir>/g.sock" leaves room; limit is 103 bytes + NUL on macOS
```
`api: listen: ""` with only `unix_listen` is accepted (v1.11.0 source: error only if listen, unix_listen and tls_listen are all empty).

## E4 Restart squat
```
kill -9 go2rtc (RTSP 19621): port closed after ~1-2 ms; new go2rtc listening again after 14 / 24 / 16 ms (3 trials, immediate restart; cold start-to-listening 18-24 ms)
Squatter (python listener) bound during the gap, then go2rtc restarted with the same config:
  ERR [rtsp] listen error="listen tcp 127.0.0.1:19621: bind: address already in use"
  [api] listen addr=127.0.0.1:19620     (go2rtc keeps running)
  curl /api/stream.mp4?src=ex_out  ->  streams: exec: rtsp module disabled   (the squatter received 0 connections)
```
The exec publish is never aimed at the squatter. The remaining gap is only the supervisor's own restart delay; the real
risk of a squatter is a silent outage plus (if RTSP stays) it can answer RTSP clients on that port. With
`rtsp.listen: ""` there is no port to squat.

## E5 Newer go2rtc (not installed)
```
gh release list -R AlexxIT/go2rtc --limit 15 -> v1.11.0 (2026-12-16, Latest), v1.10.0 (2026-11-29), v1.9.15 (2026-10-25), v1.9.14 (2026-01-19) ...
v1.9.14 internal/rtsp/rtsp.go:73:  if conf.Mod.Username != "" && !conn.RemoteAddr().(*net.TCPAddr).IP.IsLoopback() { c.Auth(...) }
v1.11.0 internal/rtsp/rtsp.go:77:  // skip check auth for localhost
v1.11.0 internal/rtsp/rtsp.go:78:  if conf.Mod.Username != "" && !conn.RemoteAddr().(*net.TCPAddr).IP.IsLoopback() { c.Auth(...) }
```
No switch to enforce RTSP auth on loopback in v1.11.0. Release notes: v1.10.0 "constant-time comparison for API and RTSP
authentication"; v1.11.0 "FFmpeg now uses NUT over pipes by default ... `#input=rtsp`/`#output=rtsp` select the previous RTSP
transport", "Decouple FFmpeg from RTSP", added SECURITY.md (API "intended for trusted users"). In v1.11.0 `exec.go` still has
`isRTSP := strings.Contains(command, "{output}")` -> `streams.NewPublisher("rtsp")`. v1.9.15 fixes `ice_servers` parsing for a list of URLs.
So upgrading would remove the `ffmpeg:` dependence on RTSP but not the loopback exemption or the `{output}` need.

## E6 WebRTC exposure
Offer reproducer: `rt-u05/offer.py` (one SDP offer to `/api/webrtc`). Sockets by `lsof -i`, outbound traffic by
`nettop -p <pid> -m udp -L` (tcpdump needs root: `/dev/bpf0` root-only, `sudo` needs a password).

(a) Disable WebRTC entirely:
```
webrtc: {listen: ""}, rtsp "" -> startup lsof: only TCP 127.0.0.1:19640 (API).   POST /api/webrtc offer -> 200, SDP answer!
after the offer: UDP *:5353 (v4+v6 mDNS), *:59896, *:56043 and ~25 per-interface UDP sockets (incl. 100.x tailscale, IPv6 GUAs)
```
`listen: ""` only drops the fixed media port; the module cannot be removed by config. `api.allow_paths: ["/api/ws"]`:
```
/api/ws 400(no upgrade)  /api/webrtc?src=.. 404  /api/streams 404  /api 404  /api/stream.mp4 404  /api/config 404  /api/exit 404  / 404
POST /api/webrtc offer -> 404
BUT over the allowed websocket: send {"type":"webrtc/offer","value":<sdp>} -> reply {"type":"webrtc/answer"...} + webrtc/candidate (v6 GUAs), 24 UDP sockets open
```
So blocking WebRTC requires the backend proxy to drop `webrtc/*` messages (forward only `mse`; the Mac app's first message
is `mse`). Also unix_listen is not exposed to other uids when the dir is 0700.

(b) LAN mode, no STUN, no mDNS:
```
default config (no ice_servers), 1 offer, nettop for the go2rtc pid:
  go2rtc  bytes_in 152  bytes_out 80   <- four *:ephemeral sockets on en0 each: out 20 B (a STUN binding request), in 32/44 B (reply)  => off-LAN STUN contact (stun.l.google.com / stun.cloudflare.com baked into the binary)
ice_servers: []  (v1):   go2rtc bytes_in 299 (mDNS from neighbours on *:5353)  bytes_out 0   all sockets out 0    answer candidates: [] (listen 127.0.0.1)
ice_servers: [] + candidates ["192.168.1.159:19651"] + filters {networks:[udp4,tcp4], interfaces:[lo0]} (v2):
  bytes_out 0 everywhere; sockets *:5353 (v4), *:61432 (v4), *.60991 (v6) still opened; answer: only host candidates 192.168.1.159:19651 udp and tcp-passive
same with filters {candidates:[ip], networks:[udp4], ips:[127.0.0.1]} (v3): same sockets, bytes_out 0, only the configured candidates
```
Result: `ice_servers: []` eliminates STUN (0 bytes out on every socket after an offer); `candidates`+`filters` limit what is
advertised to the configured LAN host candidates. The `*:5353` and wildcard ephemeral UDP sockets are still bound while a peer
connection exists (not removable by config) but sent nothing. Note `strings bin/go2rtc` also shows stun servers inside the embedded
web UI (browser side; unreachable once `allow_paths` hides `/`), and the Go default `stun:stun.l.google.com:19302`.

## E7 MSE without WebRTC
`api: {listen: 127.0.0.1:19650, allow_paths: ["/api/ws"]}`, `webrtc: {listen: "", ice_servers: []}`, `rtsp: ""`:
```
MSE OK: ['{"type":"mse","value":"video/mp4; codecs=\"avc1.640029\""}', '<bin 675>', '<bin 8380>', '<bin 784>', '<bin 1101>', '<bin 1816>'] bytes 12815
lsof after: TCP 127.0.0.1:19650 only (no UDP at all)
```
MSE works with no WebRTC, no RTSP and a path allow-list; LAN browsers can use the same MSE path.
(Note: ws handshake requires an `Origin` matching the host, else 403; the first attempt failed with 403 for that reason.)

## Decision inputs
1. Put the API on a private unix socket with `local_auth` and `allow_paths`; no TCP API.
2. Move sources to pipe mode (hikrelay `--out -` with `-f mpegts -`; `_main_h264` as an exec transcode) and set `rtsp: listen: ""`;
   fallback is the loopback RTSP listener with random names and a restart guard (the listener is the only remaining unauthenticated surface).
3. `ice_servers: []` always; in Mac mode, backend ws proxy forwards only `mse`.
4. No upgrade needed for any of this; 1.11.0 does not fix the loopback exemption.
