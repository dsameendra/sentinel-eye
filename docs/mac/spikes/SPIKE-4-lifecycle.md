# SPIKE 4: supervising the backend without orphans, and Local Network permission

Status: proven for process lifecycle; Local Network prompt and denial only partly observable headless (see below).
Code: `mac/spikes/lifecycle/` (SwiftUI app, `guardian.py`, `lan_probe.py`, `test_lifecycle.sh`). No change to `app/`.

## Decision

1. The app supervises exactly one process: a **guardian** (`guardian.py`) that it `posix_spawn`s as the leader of a
   new process group (`POSIX_SPAWN_SETPGROUP`, pgid == guardian pid) with stdin = read end of a pipe whose only
   write end the app holds (`POSIX_SPAWN_CLOEXEC_DEFAULT`, so nothing leaks into the tree).
2. The guardian runs uvicorn as its child (same group, so go2rtc, its `exec:` relays and every ffmpeg inherit it)
   and waits on one kqueue for: pipe EOF, `NOTE_EXIT` of the app pid, TERM/INT/HUP, `NOTE_EXIT` of uvicorn.
   Any of them means "tear the group down": `killpg(TERM)`, grace (8 s), then `killpg(KILL)` (which also ends the
   guardian). It re-checks `getppid() == app pid` after arming kqueue to close the spawn-vs-attach race.
3. The app's `ProcessSupervisor` watches the guardian (`DispatchSourceProcess`), reaps it, always `killpg(KILL)`s
   the old group before respawning, and restarts with backoff 1,2,4..30 s (reset after 30 s healthy). Health =
   `GET /api/status` (public route) every second.
4. Quit paths (each asserted by the test to use its intended mechanism, see Evidence): Cmd-Q goes through
   `applicationShouldTerminate` returning `.terminateLater`; the app SIGTERMs the guardian, which TERMs the group
   (8 s grace, then KILL), and replies when the group is gone, so the main thread never blocks. SIGTERM/INT/HUP on
   the app are routed into the same path by a DispatchSource signal handler. SIGKILL/crash cannot run code: the pipe
   EOF and the kqueue app-exit event in the guardian cover it.

Why not "Python backend exits when stdin closes" (option ii): it cannot help when uvicorn itself is SIGKILLed
(go2rtc is reparented to launchd and survives; scenario 4 asserts it is gone only because the guardian sweeps the group), it needs an `app/` change, and a
hung interpreter would not notice. The guardian is separate, tiny and does not depend on backend health. A
Python-side stdin watcher stays a possible later defence in depth (opt-in env var, default off); not needed now.

Two independent triggers (pipe EOF and app-pid kqueue) are deliberate: EOF is the primary signal (no polling, no pid reuse); the pid event covers a write end leaked into some other process; neither depends on pid reuse
timing because kqueue holds the original process.

## Process tree (what the backend spawns today)

```
app (Swift)
└─ guardian.py            pgid leader          <- the only thing the app tracks
   └─ python -m uvicorn   (server.py)
      ├─ bin/go2rtc       Popen in go2rtc.py, no new session, own watchdog respawns it every 3 s;
      │  │                _kill() = terminate, wait 5 s, kill; called from lifespan shutdown (g.stop())
      │  └─ python hikrelay.py stream ...   go2rtc `exec:` source, one per viewed encrypted stream
      │     └─ ffmpeg     per relay; hikrelay has watch_parent (getppid change, 2 s poll) and SIGTERM handler
      └─ ffmpeg / ffprobe  per export, thumbnail, playback probe (subprocess.run, short-lived, same group)
```

Today's termination: a clean uvicorn stop kills go2rtc (lifespan), go2rtc kills relays, relays kill ffmpeg. If
uvicorn is SIGKILLed nothing kills go2rtc (observed design hazard: the orphan keeps ports 1984/8554/8555 and the
next start fails to bind). The relay's `watch_parent` only covers go2rtc dying. Group kill fixes all of these
without touching `app/`. Caveat: any descendant that calls `setsid`/`setpgid` escapes; none of the above does.

## Evidence

Script: `mac/spikes/lifecycle/test_lifecycle.sh` (builds with xcodegen + xcodebuild, ad-hoc signed, bundle id
`com.sentineleye.spike.lifecycle`, launched with `open -n -g`; scratch data dir
`/private/tmp/claude-501/lifecycle-spike/data`, port 8092, go2rtc on 19084/18654/18655). Per scenario it records
all descendant pids, acts, waits 5 s, and asserts every pid is dead, ports 8092 and 19084 are free and the app is
gone. Scenario 4 asserts fresh healthy uvicorn+go2rtc pids, old pids dead, then Cmd-Q and re-asserts all gone.
The test also asserts the mechanism, not just the outcome: scenarios 1 and 2 must show guardian reason `signal`
and `applicationShouldTerminate` in `supervisor.log` (scenario 2 also `signal 15 -> terminate`), scenario 3
`pipe-eof` or `app-exit`, scenario 4 `backend-exit` first. The graceful scenarios wait (up to 30 s) for the app to
exit before the 5 s survivor check, because `.terminateLater` keeps the app alive until the group is gone.
Two consecutive runs: all PASS (output in the task report).

Bugs this caught while building it (both fixed, both would have been silent without the mechanism assertions):
(1) the supervisor was reachable only through a SwiftUI `.onAppear`, so `applicationShouldTerminate` saw nothing
and returned `.terminateNow`; the tests still passed because pipe EOF cleaned up. The supervisor now lives on the
app delegate. (2) `NSApp.terminate` called inside the SIGTERM DispatchSource block deadlocks with `.terminateLater`
(nested run loop inside a main-queue block, so the later main-queue reply never runs; the app survived forever
with the group already dead). The handler now schedules terminate via a run-loop timer. The backend had no recorder connection and 0 non-loopback
sockets (`lsof`), so nothing touched any device.

## Findings that change the plan

- **TCC / iCloud on `~/Documents`.** A backend started by the app from the source tree under `~/Documents`
  hung in `fopen` of `.venv/pyvenv.cfg` (`sample` stack: `getpath_readlines -> fopen`), never reaching the server,
  and the guardian sat there with no child until I killed it with SIGKILL. This is consistent
  with Documents/Desktop protection prompting on behalf of the responsible app (and iCloud placeholder syncing was
  active); bulk reads from there were also very slow. I did not prove which of the two caused it. The product
  must run Python, backend, go2rtc and ffmpeg from inside the `.app` bundle and keep data in
  `~/Library/Application Support`, never from a user folder. The test therefore stages a copy
  (`.venv` site-packages subset, `app/`, `web/`, `bin/go2rtc`) under `/private/tmp`.
- The supervisor needs a **start timeout**: "spawned but never healthy within N s" must kill the group and show an
  error, otherwise a wedged start looks like "starting" forever. (Stubbed: health loop exists, timeout not added.)
- The guardian dying by external KILL leaves the backend orphaned (nothing watches the guardian). Accepted: it is
  tiny, and the app kills the group on the guardian's exit. Risk row below.

## Local Network permission (child of the app)

Setup: `NSLocalNetworkUsageDescription` and `NSBonjourServices` (`_sentinel-spike._tcp`) in the generated
Info.plist (`project.yml`). The app starts `lan_probe.py` as a child on every backend spawn; it sends one mDNS
query to 224.0.0.251:5353 and records the `sendto` errno and any reply. It contacts no host.

Observed: the probe's `sendto` succeeded and replies arrived (82-124 bytes), `send_error: null`, in every run. The
unified log shows `UserEventAgent: LocalNetwork: found bundle id com.sentineleye.spike.lifecycle by PID`, i.e. macOS
attributed the traffic to the app's bundle id (the app is the responsible process for children spawned with
`posix_spawn`/`Process`), not to Python. I could not see a prompt in this headless session and could not tell whether
the permission was granted before or auto-allowed, and I could not produce a denial, so the denied-state error
(documented behaviour: `sendto` / `connect` fails with `EHOSTUNREACH` "No route to host", or silently blackholes
multicast; `NWBrowser` reports `.waiting` with `kDNSServiceErr_PolicyDenied`) is **unverified**.

Not provable here, user must check manually:
1. First launch of a freshly installed (renamed bundle id or `tccutil`-equivalent reset by toggling in System
   Settings > Privacy & Security > Local Network) build shows the prompt naming "Lifecycle Spike" with our usage text.
2. Click Don't Allow, run `lan_probe.py`-style probe (e.g. app's "Probe" action, or the probe launched by
   `test_lifecycle.sh` start): record the exact errno; confirm the app can detect it (probe exit code 3 + `send_error`).
3. Toggle on later in Settings: does it work without relaunching the app/child? (Apple: usually needs a new socket.)
4. Is the prompt triggered by a plain TCP `connect()` to the DVR from the child, not only by multicast? (Expect yes.)
5. Ad-hoc signing: does the grant persist across rebuilds of the same bundle id?

## Sleep / wake (stub only, no sleeping performed)

`NSWorkspace.willSleepNotification` / `didWakeNotification` are wired to `ProcessSupervisor.willSleep()` (log only)
and `didWake()` (immediate health re-check, which triggers the normal restart path if the backend died).
Plan: leave children running over sleep (they are suspended with the machine); on wake, re-check health within 1 s,
let the playback/live WebSockets reconnect from the UI, and have the backend's own recorder retry loops (guarded by
`recorder_guard`) resume. Needs a manual test with real sleep: confirm go2rtc/relays survive, clocks (timebase) recover,
no spurious guardian teardown (guardian only reacts to pipe/app/backend exit, none of which sleep causes).

## Risks

| Risk | Mitigation |
|---|---|
| Guardian wedged before arming kqueue (seen once: hung in `fopen` under ~/Documents) has no protection; app SIGKILL then leaves it | Start timeout in the supervisor (not yet built); run from the bundle |
| Guardian itself SIGKILLed externally leaves backend running | App kills group on guardian exit; optional Python opt-in stdin-EOF watcher later |
| Descendant that escapes the group via setsid | None today; add a test when new child types are added |
| macOS resource paths in TCC-protected folders hang children | Run only from bundle and `~/Library` (above) |
| `POSIX_SPAWN_CLOEXEC_DEFAULT` (0x4000) is Apple-private-ish | Documented in `spawn.h` on macOS; a closed-fd failure would show in tests |
| SIGTERM+KILL after 8 s grace may cut SQLite writes | uvicorn gets the full grace; export jobs resume metadata is on disk |
| `kill -KILL` of app during guardian start (before kqueue arm) | `getppid()` re-check after arming; verified by design, not stress-tested |
