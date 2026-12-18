# Sentinel Eye for macOS: frozen tests

Rule: PLAN section 0 rule 11. A unit's tests are written first by a test-author, then **frozen**. An implementer never
edits a frozen test file. The only way to change one is the procedure below, by a **different** test-author, with the
change logged here.

## Freeze procedure

1. The test-author finishes the unit's tests, commits them, and shows them failing for the right reason (backend units:
   test-first; Swift logic units: pure functions first).
2. The freezer writes `docs/mac/frozen/U-xx.md` on the unit's branch (`mac/<unit>`). It lists every frozen test file and
   fixture (path relative to the repository root) with its SHA-256, one per line, in exactly this form (two spaces):

   ```
   <64 hex characters>  <path>
   ```

   Other text in the file (title, date, notes) is allowed as long as it does not start with 64 hex characters and two spaces.
   Hashes come from `shasum -a 256 <path>`; test vectors and fixtures the tests read are listed too.
3. The file is committed. From then on **every runner invocation first verifies the hashes**:

   ```sh
   grep -E '^[0-9a-f]{64}  ' docs/mac/frozen/U-xx.md | shasum -a 256 -c
   ```

   Any `FAILED` or missing file stops the run; the runner reports it and does not run the tests.
4. The implementer works only outside the frozen files. If a frozen test is wrong, the implementer stops and reports; the
   orchestrator assigns a different test-author, who changes the file, the freezer rewrites the unit's `frozen/U-xx.md`,
   and one row is added to the change log below (same commit).
5. A frozen file never changes silently: a diff of a frozen path with no matching change-log row fails review.

## Current frozen units

| Unit | Branch | Hash file | State |
|---|---|---|---|
| U-01 | `mac/u01-ci` (PR #16) | `docs/mac/frozen/U-01.md` | frozen, **merged** to `macapp` |
| U-04 | `mac/u04-binpath` (PR #18) | `docs/mac/frozen/U-04.md` | frozen, **merged** |
| U-06 | `mac/u06-version` (PR #21) | `docs/mac/frozen/U-06.md` | frozen, **merged** |
| U-10 | `mac/u10-docs` (PR #22) | `docs/mac/frozen/U-10.md` | frozen, **merged** (one logged change, 2026-12-18) |
| U-11 | `mac/u11-appsecret` (PR #17) | `docs/mac/frozen/U-11.md` | frozen, **merged** |
| U-12 | `mac/u12-gate` (PR #24) | `docs/mac/frozen/U-12.md` | frozen, **merged** |
| U-13 | `mac/u13-wsgate` (PR #27) | `docs/mac/frozen/U-13.md` | frozen, **merged** |
| U-19 | `mac/u19-guardian` (PR #25) | `docs/mac/frozen/U-19.md` | frozen, **merged** |
| U-91 | `mac/u91-hello` (PR #28) | `docs/mac/frozen/U-91.md` | frozen, **merged**; v1 tests change under U-98 (will be logged) |
| U-97 | `mac/u97-pin` (PR #26) | `docs/mac/frozen/U-97.md` | frozen, **merged** |
| U-02 | `mac/u02-harness` (PR #23, open) | no hash file in `macapp` yet | final mutation; its stub-hello test changes under U-98 (will be logged) |
| U-20 | `mac/u20-contracts` | `docs/mac/frozen/U-20.md` | frozen |

Hash files for merged units are in `macapp` (checked 2026-12-18: U-01, U-04, U-06, U-10, U-11, U-12, U-13, U-19, U-91, U-97).
U-02 and U-20 have no `docs/mac/frozen/` file in this worktree. Branch names and PR numbers are as given by the coordinator (2026-12-18).

## Frozen-test change log

| Date | Unit | File | Old hash | New hash | Reason | Decided by |
|---|---|---|---|---|---|---|
| 2026-12-17 | U-01 | `tools/test_ci_required_script.py` | `10ce090d75577176c9c1a31ff3ce6af5901784a28b2fa2a368d7b695cf5e8794` | `55221d6f7f723c7010ecb2ad857353050dd6d8f95dd62bb02d6f65303e1a13b9` | existing directory now exit 1. Orchestrator decision after U-01 red-team recheck: strict required-files checks (reject `..`/leading `/`/`//`, require regular files, fail on empty list, cancel-in-progress only for pull_request) | test-author per orchestrator red-team decision |
| 2026-12-17 | U-01 | `tools/test_ci_workflow_redteam.py` | `d77ee297c94bb52887e289017f85d41200036a6e0d79a3fa08a3d8ceb75daa28` | `a54d57421d2e496d9bbe0ed9ec60c79b39bb5f3287a8950dbc91718eaa705b3c` | empty and comments-only list now exit 1; cancel-in-progress must be the pull_request expression. Orchestrator decision after U-01 red-team recheck: strict required-files checks (reject `..`/leading `/`/`//`, require regular files, fail on empty list, cancel-in-progress only for pull_request) | test-author per orchestrator red-team decision |
| 2026-12-17 | U-02 | `tools/test_mac_stub_backend.py` | `21574a76cdaef327c2399da64c0a00ac6f2257e8a288dffb5d560e32ecbf8e27` | `6c6aa77519cedc1f0c702198f9968b2078b878f775cd0058e9411a959b24d845` | hard-coded macOS temp dir broke the ubuntu CI job (scratch dir now uses the platform default; no assertion changed) | test-author on implementer report |
| 2026-12-17 | U-02 | `tools/test_mac_stub_backend.py` | `6c6aa77519cedc1f0c702198f9968b2078b878f775cd0058e9411a959b24d845` | `2106f3fdd5e265dde91fbefb77336f8e3976e9dc304ced7d1c446743c466d3be` | hello key must be the ASCII secret per D-20; test mirrored the bug (key was base64-decoded). Proof now computed per SPEC D-18 with key = secret.encode("ascii"), plus a cross-check against appsecret's go2rtc API password convention | test-author on reviewer finding |
| 2026-12-17 | U-02 | `tools/mac_it_rig_lock_race.py` | (new file) | `b08661a1ff9173b833a91403d77670ce42072bddba2a975b9f9f9e4ff12ee41a` | added after review: stale-lock takeover race test (hook RIG_LOCK_TEST_PAUSE_AFTER_STALE_READ) | test-author on reviewer finding |
| 2026-12-17 | U-02 | `tools/mac_it_rig_safety.py`, `tools/test_mac_stub_limits.py` | (new files) | `7bd15f56526045bcb4fce19c278bc4a87ec7f8e362d56ddbbd56e325bce666e5`, `a11e37d13b29fdac96fb6451b23f60ef93c28068ff8a87d53ed2983e90708262` | added after red-team: rig dir/port/stop safety, lock ownership, stub request limits | test-author on red-team findings |
| 2026-12-18 | U-02 | `tools/test_harness_gaps.py`, `tools/mac_it_harness_gaps.py` | (new files) | `149f5f6114e3ce51edc637aaf168f5afbaddff08031dac9b3d082cde3d15b191`, `30ec46e58f8920d0b2415d9be0f3b0b576841a0c89a67c63e17cdaac88ebf4f7` | added after mutation run: behaviours of lock, fetch, rig dry run, stub and fake playback ws that survived | test-author on mutation report |
| 2026-12-18 | U-02 | `tools/mac_it_rig_strict.py` | (new file) | `15a2f84aede3910c67b92680234afe37d439664cd1b5972a6d86f94c0ca90910` | added after red-team recheck: strict port parsing, whole-token and start-time matching in stop | test-author on red-team recheck |
| 2026-12-18 | U-02 | `tools/mac_it_rig_locale.py` | (new file) | `2deadb52b7bad6952ba6814e68612bdaa9e22c1ec43c9db4ef37e8060e3bc9f2` | added after final review: stop must be locale-independent; message when no pid files | test-author on final review |
| 2026-12-18 | U-10 | `tools/test_docs_closed.py` | `19a011bba035e65599637ad41ad5ade3e55f8b3b95a014e148a31ceb9125e592` | `4d8e19741514fcb3c23f175f93ce802c9ef95d6d8e9f4ab94bb94eb568aa19f7` | U-10 test assumed loopback bypass with the app secret set; SEC-a/U-12 ignore bypass for loopback. Secret-set bypass cases now use non-loopback peer 192.168.1.50 (still bypass viewer, 404); new loopback+bypass cases expect anonymous (302 /login or 404, never 200, no schema, `via` anon); secret-unset expectations unchanged | test-author on merge-time conflict |
| 2026-12-18 | U-01 | `tools/test_ci_workflow.py` | `31c9a2857716834af3926e907cfad1c003d294361a3f885391a3a1236ca4ab24` | `d46d9b5be9328098101e03b248d61f5b3bd217210246a8b0195b6407e015dfdc` | U-97 pins existing jobs' actions; red-team follow-up from U-01. `syntax-check` and `tests` may differ from main only in `uses:` becoming `<owner>/<repo>@<40-hex sha>` (`# vX.Y.Z` comment allowed) and `with: persist-credentials: false` on checkout; everything else still equal. Fixture `ci_main_jobs.json` unchanged. | test-author (not U-01's author) per orchestrator |
| 2026-12-18 | U-03 | `tools/test_mac_playback_fixture.py` | `069fb4bb20dcfab29924938e531c649d6655f561c5d5e363e96ad0d9cdc8b900` | `db695a519f139b71c3162a5698fadd26a3015e7f67a52849c14f941b99f98825` | select()+buffered readline strands lines; fixture needed a sleep. Reader now uses os.read on the raw fd with own line splitting; new case feeds DATA, KEYFRAME, READY in one write; no assertion changed | test-author on reviewer finding |
| 2026-12-18 | U-03 | `mac/SentinelCore/Tests/SentinelCoreTests/PlaybackSocketTests.swift` | `85a5662dd84c95a3f1bde9255df653f445569985a03a6715bc1e8a6c352ba32a` | `9e34ea6e6a71f30c9eed7561d3ad48cf0cd5cd215cf97870d27b3387d12562c9` | FixtureProcess.stop could block forever in waitUntilExit (hung ~4 of 25 runs, sampled in NSConcreteTask waitUntilExit). Exit now observed via terminationHandler + semaphore; stop is SIGTERM, SIGKILL after 5 s, bounded; no assertion changed | test-author on implementer report |
| 2026-12-18 | U-03 | `mac/SentinelCore/Tests/SentinelCoreTests/PlaybackSocketGapTests.swift`, `tools/mac_playback_ws_stub.py` | (new files) | `2c447ac733e1cb0975d27a0415b715698029c987f876cb300abd5cec1d29adc9`, `0bc1eee11b2414ff3f20002ef357ab4f5363b559b6d8cdbef9480671d513a28c` | mutation gaps S8/S9/S12/S18/S22/S23/S24/M20: 2 MiB frame vs maximumMessageSize, https->wss, start percent-encoding, playing/segment then 1006 is feedEnded without retry, empty cookie sends no Cookie header, bool ints in queued; additive, the raw WebSocket stub is a new file (fixture unchanged) | test-author on mutation report |
| 2026-12-18 | U-03 | `mac/SentinelCore/Tests/SentinelCoreTests/PlaybackSocketRedTeamTests.swift`, `tools/mac_playback_ws_hostile.py`, `tools/test_mac_playback_fixture_guard.py` | (new files) | `4dc1e02d26076ede48151e13bbef5dbac835b57b17fc8f622dd1091d40d45d74`, `7e233a3a050f476f4bfe7fa02f6573b6b761b415525135c93c4065f0e7b02cb1`, `a92c905ef852449f9a00fde388f5f8836709cbd3a88c7d2e79cba65d163f97da` | red-team findings 1-6 (AC-430 null bound / number vs bool, AC-431 backpressure, AC-432 redirects, AC-433 fixture data-dir marker, AC-434 handshake timeout and liveness); written to FAIL against the current implementation | orchestrator decisions on red-team report |
| 2026-12-18 | U-03 | `mac/SentinelCore/Tests/SentinelCoreTests/PlaybackSocketRedTeamTests.swift`, `tools/mac_playback_ws_hostile.py` | `4dc1e02d26076ede48151e13bbef5dbac835b57b17fc8f622dd1091d40d45d74`, `7e233a3a050f476f4bfe7fa02f6573b6b761b415525135c93c4065f0e7b02cb1` | `98758aa288f23ec3760fe540b231e1e7f04eeb8bdafdb1b6e7462fe69426cbbf`, `dba39a7673f00acb878d87e07a93d60cbf3be53df868a02d1ab77fc17d5552f5` | AC-431 test was wrong: the consumer never resumed, so the server's sendall never returned and the .blocked file (written after sendall returned) was never written although the server was blocked. Server now marks BLOCKED from a watchdog thread when one send has been in progress over 0.5 s; test additionally resumes the consumer and asserts at least 30 further frames arrive consecutively (a client that never resumes fails); RSS and blocked assertions unchanged | test-author on implementer report |
