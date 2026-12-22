# U-INT frozen tests

App composition root (AC-020, AC-028, AC-103, AC-104, AC-107..AC-109, AC-202, AC-206, AC-217, AC-233, AC-814):
- `LaunchFlowTests`: the launch-phase state machine (preflight, engine, handshake, session, reset sign-in).
- `LaunchSupportTests`: bundle layout, log tail without secrets, listener identity, two-factor sign-in body, Debug target.
- `ListenerLookupLiveTests`: the real `lsof` lookup against a real listener.
- `AppSessionWiringTests`: 401, 403 `2fa_required`, 4401, stale answers, challenge, engine respawn, failed hello.
- `SentinelEyeUITests`: sign-in, shell per role, forced two-factor, an app without its backend. Run with `bash mac/build/ui_tests.sh`.
- `test_go2rtc_lsof.py`: the backend finds `lsof` with only the bundle's `bin/` on PATH.

```
7fc9976a3c5ae69bbf78f654459a55ced05625ce456c26482372d1d910d4f163  mac/SentinelCore/Tests/SentinelCoreTests/LaunchFlowTests.swift
c73524adc699d0ed4a8b11a2bd4eb1817b5c28c42fda116d403fbdc2c2951d33  mac/SentinelCore/Tests/SentinelCoreTests/LaunchSupportTests.swift
7fb84df0cabbf2a9eea3948cda8dea4716a84ca2371d6a5497c81bc9a08a7403  mac/SentinelCore/Tests/SentinelCoreTests/ListenerLookupLiveTests.swift
3da68c513c72e32fe7d60fa5c0c60b75b18984d12ebe620301c0b65ea3fe671c  mac/SentinelEyeTests/AppSessionWiringTests.swift
ce74f1f82de616e84083667c656bdb861bbe824d13c0abb83073977c4529c91a  mac/SentinelEyeUITests/StubBackedTestCase.swift
9f7424c7a083b9e0c9c548ca758d3ca8da0d53185e84daa0a96f158b0bf4ca1e  mac/SentinelEyeUITests/SignInTests.swift
823b25bbdbe1d605bad2598e96b5a7761582d9658960469a7ea42584a465d127  mac/SentinelEyeUITests/ShellRoleTests.swift
470060394272f646931a59f466ccc9ea842c08fbc1073cf6d24d5498ffb80c86  mac/SentinelEyeUITests/ForcedTwoFactorTests.swift
f795ca577a34277e87d837f8fcf40ea3c42f2d3933ecc5491935c3ed4e49ed98  tools/test_go2rtc_lsof.py
65f719bdd1c60277466740520faa65f4da5dd5a29755ed3e5b5cc34445d5a14a  mac/SentinelEyeUITests/MissingBackendTests.swift
```
