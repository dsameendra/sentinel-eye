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
| U-91 | `mac/u91-hello` (PR #28) | `docs/mac/frozen/U-91.md` | frozen, **merged**; v1 tests changed to v2 under U-98 (logged 2026-12-18; hashes in `docs/mac/frozen/U-91.md` updated) |
| U-97 | `mac/u97-pin` (PR #26) | `docs/mac/frozen/U-97.md` | frozen, **merged** |
| U-99 | `mac/u99-ci-venv` | `docs/mac/frozen/U-99.md` | frozen (test fails until the CI step is added) |
| U-02 | `mac/u02-harness` (PR #23, open) | no hash file in `macapp` yet | final mutation; its stub-hello test changed to v2 under U-98 (logged 2026-12-18; `docs/mac/frozen/U-02.md` updated) |
| U-05 | (branch not stated; PR #32) | `docs/mac/frozen/U-05.md` | frozen, **merged** (`tools/test_go2rtc_bin.py`, `tools/test_webrtc_bind.py`, `tools/mac_it_go2rtc_listeners.py`; `tools/test_go2rtc_watchdog.py` added after red-team, logged below); `test_webrtc_bind.py` gets a logged one-line golden change under U-100 |
| U-20 | `mac/u20-contracts` | `docs/mac/frozen/U-20.md` | frozen |
| U-98 | `mac/u98-hello2` | `docs/mac/frozen/U-98.md` | frozen (failing tests; implementer next) |
| U-08 | `mac/u08-execquote` | `docs/mac/frozen/U-08.md` | frozen (secret-set cases fail until `source_for` quotes) |
| U-09 | `mac/u09-private-files` | `docs/mac/frozen/U-09.md` | frozen (secret-set creation cases fail until `os.open(..., 0o600)` lands) |
| U-100 | `mac/u100-no-stun` | `docs/mac/frozen/U-100.md` | frozen (tests fail until `webrtc.ice_servers: []` lands) |
| U-90 | `mac/u90-signing-key` | `docs/mac/frozen/U-90.md` | frozen (16-process concurrency cases fail until atomic locked create lands) |

Hash files present in `macapp` when this section was written (2026-12-18 listing of `docs/mac/frozen/`): U-01, U-02, U-04, U-05, U-06, U-10, U-11, U-12, U-13, U-19, U-20, U-91, U-97, U-99; U-08 and U-98 have their own files per the rows above. Rows other than U-05 are the `origin/macapp` rows unchanged; where they say "open" or "no hash file yet" the later orchestrator report is that U-02 (#23), U-05 (#32) and U-99 (#33) are merged (STATUS).

**U-15 and U-05's `tools/test_go2rtc_watchdog.py` (decision 2026-12-18):** the kill-and-respawn-on-squatted-RTSP-port check is a **separate code path**, a post-spawn verification step called from `Go2rtc._spawn` after the existing `up()` wait (secret set only). It never raises, is skipped when the spawn itself raised `OSError`, and does not touch `_try_spawn`, `_watchdog` or `sync()`, so the frozen watchdog test (vanished binary, `sync()` must not raise) is unaffected and no change to it is expected; if U-15's implementer finds it is affected, that is a logged change by a different test-author.

**Announced frozen-test changes from SEC-b rev 2 (to be logged by their units, each by a test-author who is not the original author):** U-100 changes the `render_config` goldens of `tools/test_binpath.py`, `tools/test_binpath_chain.py`, `tools/test_binpath_redteam.py`, `tools/test_binpath_timeout.py` (U-04) and `tools/test_webrtc_bind.py` (U-05) by exactly one line (`ice_servers: []`); U-18 changes the measured `tools/vectors/listeners.json` read by U-05's `tools/mac_it_go2rtc_listeners.py` (API TCP listener replaced by the unix socket for the secret-set config).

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
| 2026-12-18 | U-91 | `tools/test_app_hello.py` | `f622bf580c84caea1e89133b280c3ee4ce25b35bfe9ba59e4b5bdb932b046629` | `b7634e942c8d0719baef063e324b3821aaf2e04db305af79877ce9171d4c0134` | D-18 rev 2 channel binding: label, message and literal vectors changed from v1 to v2 (endpoints server/client in the HMAC message; in-process client built with base_url 127.0.0.1:8007 and client=(peer, 50000); v1 label and v1 message must never validate; per-peer expectations). Secret-unset and route-gate assertions unchanged; one added check runs tools/test_hello_v2.py (v2 vectors, normaliser, rejects, proxy-header list) so those stay inside this suite's Done-when and mutation scope | test-author for U-98 (not the author of the U-91 tests), PLAN U-98 |
| 2026-12-18 | U-91 | `tools/test_app_hello_more.py` | `0b6b45c725ad0f650a344ac1cb3802f1d21a7799b37706ba49660345adcf7bc8` | `59c502aa2d8f856f26f6cbf0ccf49da1641dc01a3c75f7da0858ad014365eb72` | D-18 rev 2 channel binding: reuses the v2 oracle of test_app_hello.py; the no-secret `hello_proof` check tries the v2 call shapes (SPEC does not fix the parameter shape). Other assertions unchanged | test-author for U-98 (not the author of the U-91 tests), PLAN U-98 |
| 2026-12-18 | U-91 | `tools/vectors/hello.json` | `5fe50019795a2c1670e667d7e6fee10dde46127f6f514131e7a8310b8179d95c` | `d34512238ef137619435763c12f770add7784b9e132ba848cdb524e3d4f92eea` | D-18 rev 2 channel binding: rewritten for v2 (13 vectors: IPv4 loopback and LAN, IPv6, compressed, zone stripped, uppercase, three IPv4-mapped forms, ports 1 and 65535, nonces with 0x00 and 0xff bytes; 11 rejects), proofs computed independently from SPEC SEC-a2 | test-author for U-98 (not the author of the U-91 tests), PLAN U-98 |
| 2026-12-18 | U-02 | `tools/test_mac_stub_backend.py` | `2106f3fdd5e265dde91fbefb77336f8e3976e9dc304ced7d1c446743c466d3be` | `a9266e58ef8176c5ae0515f63c5b27f57bc9d3ab789a189a14eb5b9216baa90b` | D-18 rev 2 channel binding: stub `--secret` hello is v2; the test computes the proof from the endpoints of the real TCP connection, checks two connections differ, the v1 label is never the answer and proxy headers answer 400. Other assertions unchanged | test-author for U-98 (not the author of the U-02 tests), PLAN U-98 |
| 2026-12-18 | U-02 | `tools/test_mac_stub_backend.py` | `2106f3fdd5e265dde91fbefb77336f8e3976e9dc304ced7d1c446743c466d3be` | `a9266e58ef8176c5ae0515f63c5b27f57bc9d3ab789a189a14eb5b9216baa90b` | merge of U-02 final changes with U-98's logged v2 change: `docs/mac/frozen/U-02.md` now lists the v2 hash; the v2 file was checked line by line against `macapp`'s version and differs only by the v2 hello assertions already logged in the row above, so both sides' assertions are kept | orchestrator merge resolution (both sides' assertions kept) |
| 2026-12-18 | U-98 | `tools/test_hello_v2.py` | `9a8ac02af3f9eb9a5c99e52e6a251eb1ce7b0a5f9cf1f1938e5f1217075c3b2f` | `0f1636607064f5b8f21799c885741c89da4aa48c4dc6b3bbfc61af667ce4e480` | purpose-sensitivity case compared identical inputs ("http" repeated the base query, so it could not differ); "http" now asserted equal to base (determinism), "ws" must differ and equal the oracle; all endpoint-field and swap assertions unchanged | test-author on implementer report |
| 2026-12-18 | U-98 | `tools/test_serve_logging.py` | (new file) | `f11782a4a5e900c868f6702a529a7902a9fe4516c2c1e64c6590ff2598686433` | added after red-team: SEC-a2 Hygiene, serve.py's output must not hold hello nonces (uvicorn access log writes `GET /api/app/hello?n=<nonce>`), proofs, the secret or cookie values | test-author on red-team finding |
| 2026-12-18 | U-02 | `tools/mac_it_rig_final.py`, `tools/test_stub_final.py` | (new files) | `3b8530342cbad3d6fbfed30874c256f585dc5f529dec436b70411d2e773dfff2`, `5eeb33e423c8dec4e9329334c0c1e5a32a58e5078728bf659533d2ed22b6a8a7` | added after final mutation: stop token/descendant/SIGKILL behaviour, start-time locale, RIG_DIR guards, port validation, stub limits | test-author on mutation report |
| 2026-12-18 | U-05 | `tools/test_go2rtc_watchdog.py` | (new file) | `bbf22ead90fea5401285ed0f0dcf14300ac6c73ea6bd8bfca530a10d34302473` | added after red-team: watchdog thread must survive a vanished go2rtc binary and sync() must not raise (OSError from the spawn caught, logged, retried) | test-author on red-team finding |
| 2026-12-18 | U-08 | `tools/test_go2rtc_exec.py`, `tools/mac_it_go2rtc_exec_space.py` | `ed053c3ded072787c81406d9f83da8f9eb95635753f3ea50c87d3993b75bc6b1` | `8877628819ff723674cac6a5d1a5715e5c46125533c034bf5fca3e3a13cccb52`, `8bdaa245db605e2fb6b4556beafa8b10ec85daeb4b67e58b3cc2e4317c029f5d` (new file) | go2rtc-dependent cases ran on the ubuntu job; moved to mac_it per PLAN rule 3 (12 of the 52 checks moved unchanged: the 3 end-to-end runs and the binary check; 40 pure checks remain) | test-author on implementer report |
| 2026-12-18 | U-08 | `tools/test_go2rtc_exec.py` | `8877628819ff723674cac6a5d1a5715e5c46125533c034bf5fca3e3a13cccb52` | `e0cc1d97be3c976726967aab3c5a2dc41e376fe963a041134670df2a92774707` | mutation gaps: isspace and 
 (additive: secret-set cases for , , U+00A0, U+2003 quoted verbatim; 
 in each of the three paths refused) | test-author on mutation report |
| 2026-12-18 | U-08 | `tools/test_go2rtc_exec.py`, `tools/mac_it_go2rtc_exec_space.py` | `e0cc1d97be3c976726967aab3c5a2dc41e376fe963a041134670df2a92774707`, `8bdaa245db605e2fb6b4556beafa8b10ec85daeb4b67e58b3cc2e4317c029f5d` | `dae80c80c1a1e72e42e12cbc33d4f4494eb68761282482fb39dba68fcb561c47`, `93477c8046f50197ae3f46ad8c82012eb649c45fd6d1f982dbe08872e9be5170` | red-team F1–F4: #, braces, non-UTF-8 (additive: secret-set paths with `#`, `{`, `}` or a lone surrogate are refused like `"`/newline, streams omitted, nothing logged; one mac_it case for a `d x#y` dir; expected to fail until implemented) | orchestrator on red-team report |
| 2026-12-18 | U-02 | `tools/test_mac_stub_backend.py`, `tools/test_harness_gaps.py` | `a9266e58ef8176c5ae0515f63c5b27f57bc9d3ab789a189a14eb5b9216baa90b`, `149f5f6114e3ce51edc637aaf168f5afbaddff08031dac9b3d082cde3d15b191` | `3c83165bc417b5db305729ef50271f5cede6971ec86083000be4035b597574ce`, `856676a45a0a0a8e0d1338620541fd2791a416a98b0b66e640b64cbc9453c435` | random secret beginning with '-' was parsed by argparse as an option (stub exited 2 before listening); pass --secret=VALUE. Found from CI run 50242329430; the same pattern fixed in the second file; no assertion changed. `test_mac_stub_backend.py` is also hashed in `docs/mac/frozen/U-98.md` (updated) | test-author on CI flake evidence |
| 2026-12-18 | U-09 | `tools/test_perms.py` | `d82e01cae5ddce5c6985105a0adb791b5b204e558141ce9261f4b50536964fcf` | `29c0e2a6d688c23a6f0d22cce96854b9285a1054ab8919b0e0bab988642cf5fd` | fake go2rtc used BSD stat; GNU stat -f means filesystem status, so the 5 launch-mode checks failed on ubuntu CI. The fake now records the mode with the test's own Python (`os.stat`, octal); every assertion unchanged (60/60 on macOS; a GNU-stat shim fails the old file 55/60 and passes the new) | test-author on implementer report |
| 2026-12-21 | U-09 | `tools/test_perms_redteam.py` | (new file) | `7c161663947fe42c8de442b8be485ced9604afcfd1dc9b59e3938eedcd471711` | red-team findings on symlink-follow, directory chmod, FIFO hang, non-atomic write, fd leak | test-author on red-team findings |
| 2026-12-21 | U-04 | `tools/test_binpath.py` | `985c2a77ef280e80502f2bc253ce0f415f68cbda5ef7a2179c550cf7f7f0b4fb` | `54d6a953a3fb35944cf826f8a75d15113248fa0c5898ad6a0a5af8544358d522` | U-100: add single ice_servers: [] line under webrtc: in render_config golden (H-13, AC-031) | test-author for U-100 |
| 2026-12-21 | U-05 | `tools/test_webrtc_bind.py` | `544b09a13a41c7f4f79692b393cfc94b507273c3baa0aaa20fecf2646a4f5bd` | `4e918d7c8831d31203a0c945e40ed159a3d0a305ab8b86a9db00eaa00dd20949` | U-100: add single ice_servers: [] line under webrtc: in render_config golden (H-13, AC-031) | test-author for U-100 |
| 2026-12-21 | U-100 | `tools/mac_it_go2rtc_stun.py` | `12241c541d37e2b97a704f1f34c5eb3b29492c7280e6b6bdfa7bb3f59c5de1bf` | `be15d5d9275d5757372c8cb36b4a2aed976f0476bde36192c975feed4c92c090` | replace empty `u100_empty: ""` stream with synthetic `ffmpeg` `lavfi testsrc` H.264 stream (`u100_synth`) so go2rtc returns a real SDP answer (`v=0`) on `/api/ws` and `/api/webrtc` (HTTP 200/201), and assert both have no srflx/relay candidates plus nettop UDP bytes_out == 0 (7/7 passed including negative control) | test-author (not original U-100 author) on implementer report |
| 2026-12-21 | U-90 | `tools/test_signing_key_m100.py` | (new file) | `81bbcf325f21d4d1a5a6154cb5f68b169afc617ccfdb699ae4317eccae45e157` | U-90 M100 mutation survivors M3, M5, M8 | test-author on mutation report |
