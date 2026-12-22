# U-INT frozen tests

App composition root (AC-020, AC-028, AC-103, AC-104, AC-107..AC-109, AC-202, AC-206, AC-217, AC-233, AC-814):
- `LaunchFlowTests`: the launch-phase state machine (preflight, engine, handshake, session, reset sign-in).
- `LaunchSupportTests`: bundle layout, log tail without secrets, listener identity, two-factor sign-in body, Debug target.
- `ListenerLookupLiveTests`: the real `lsof` lookup against a real listener.
- `AppSessionWiringTests`: 401, 403 `2fa_required`, 4401, stale answers, challenge, engine respawn, failed hello.
- `SentinelEyeUITests`: sign-in, shell per role, forced two-factor, an app without its backend. Run with `bash mac/build/ui_tests.sh`.
- `OrphanSweepAppTests`: TERM then KILL against a real process, and the process record following its group.
- `test_go2rtc_lsof.py`: the backend finds `lsof` and `ifconfig` with only the bundle's `bin/` on PATH.

```
fdb0f8585fc2b11157b310ab94337b19df1b4e8b70634e752eac2d950573ef17  mac/SentinelCore/Tests/SentinelCoreTests/LaunchFlowTests.swift
96985baf5f3697eb9ae2ace230799c56fe8253facf426dde64116cefb4d24442  mac/SentinelCore/Tests/SentinelCoreTests/LaunchSupportTests.swift
7fb84df0cabbf2a9eea3948cda8dea4716a84ca2371d6a5497c81bc9a08a7403  mac/SentinelCore/Tests/SentinelCoreTests/ListenerLookupLiveTests.swift
c1bec92726991240562b7291012c262eafcd69516b8a6ec5081def7caff0fa08  mac/SentinelEyeTests/AppSessionWiringTests.swift
ce74f1f82de616e84083667c656bdb861bbe824d13c0abb83073977c4529c91a  mac/SentinelEyeUITests/StubBackedTestCase.swift
9f7424c7a083b9e0c9c548ca758d3ca8da0d53185e84daa0a96f158b0bf4ca1e  mac/SentinelEyeUITests/SignInTests.swift
823b25bbdbe1d605bad2598e96b5a7761582d9658960469a7ea42584a465d127  mac/SentinelEyeUITests/ShellRoleTests.swift
470060394272f646931a59f466ccc9ea842c08fbc1073cf6d24d5498ffb80c86  mac/SentinelEyeUITests/ForcedTwoFactorTests.swift
61e07c52c7dc23a8a24f8395e6216b283616640c9d2b6100432db7aad68645ff  tools/test_go2rtc_lsof.py
65f719bdd1c60277466740520faa65f4da5dd5a29755ed3e5b5cc34445d5a14a  mac/SentinelEyeUITests/MissingBackendTests.swift
4c8eeded5bb3c4f967f529ae40e6ce44905cb42cd6e4727a794809a25245e2d1  mac/SentinelEyeTests/OrphanSweepAppTests.swift
88446e6533e1bb3aafb723890d17a498265ddb387a0b7826d878e148b3ddfefe  mac/SentinelEyeUITests/QuitTests.swift
```

Logged changes (U-INT review, round 1; all to this unit's own tests):
- `LaunchFlowTests`: retry now returns `.stopEngineForRetry`, then `.runPreflight` once the engine is gone (four expectations); new suites for late engine news and an unconfirmed owner.
- `AppSessionWiringTests`: `socketClosed` takes the cookie the socket was opened with; a socket of a replaced session is ignored.
- `LaunchSupportTests`: new cases for the log tail, listener classification, unknown owners, the second half of the sweep and answers to a replaced session.
- `test_go2rtc_lsof.py`: covers `ifconfig`; `_lsof()` became `_system_tool()`.
- After merging U-31: `FailedProofTests` and `SilentBackendTests` keep its `.unanswered` hello on the "isn't the video engine" path.
