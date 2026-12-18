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
| U-99 | `mac/u99-ci-venv` | `docs/mac/frozen/U-99.md` | frozen (test fails until the CI step is added) |
| U-02 | `mac/u02-harness` (PR #23, open) | no hash file in `macapp` yet | final mutation; its stub-hello test changes under U-98 (will be logged) |
| U-20 | `mac/u20-contracts` | `docs/mac/frozen/U-20.md` | frozen |

Hash files for merged units are in `macapp` (checked 2026-12-18: U-01, U-04, U-06, U-10, U-11, U-12, U-13, U-19, U-91, U-97).
U-02 and U-20 have no `docs/mac/frozen/` file in this worktree. Branch names and PR numbers are as given by the coordinator (2026-12-18).

## Frozen-test change log

| Date | Unit | File | Old hash | New hash | Reason | Decided by |
|---|---|---|---|---|---|---|
| 2026-12-17 | U-01 | `tools/test_ci_required_script.py` | `10ce090d75577176c9c1a31ff3ce6af5901784a28b2fa2a368d7b695cf5e8794` | `55221d6f7f723c7010ecb2ad857353050dd6d8f95dd62bb02d6f65303e1a13b9` | existing directory now exit 1. Orchestrator decision after U-01 red-team recheck: strict required-files checks (reject `..`/leading `/`/`//`, require regular files, fail on empty list, cancel-in-progress only for pull_request) | test-author per orchestrator red-team decision |
| 2026-12-17 | U-01 | `tools/test_ci_workflow_redteam.py` | `d77ee297c94bb52887e289017f85d41200036a6e0d79a3fa08a3d8ceb75daa28` | `a54d57421d2e496d9bbe0ed9ec60c79b39bb5f3287a8950dbc91718eaa705b3c` | empty and comments-only list now exit 1; cancel-in-progress must be the pull_request expression. Orchestrator decision after U-01 red-team recheck: strict required-files checks (reject `..`/leading `/`/`//`, require regular files, fail on empty list, cancel-in-progress only for pull_request) | test-author per orchestrator red-team decision |
| 2026-12-18 | U-10 | `tools/test_docs_closed.py` | `19a011bba035e65599637ad41ad5ade3e55f8b3b95a014e148a31ceb9125e592` | `4d8e19741514fcb3c23f175f93ce802c9ef95d6d8e9f4ab94bb94eb568aa19f7` | U-10 test assumed loopback bypass with the app secret set; SEC-a/U-12 ignore bypass for loopback. Secret-set bypass cases now use non-loopback peer 192.168.1.50 (still bypass viewer, 404); new loopback+bypass cases expect anonymous (302 /login or 404, never 200, no schema, `via` anon); secret-unset expectations unchanged | test-author on merge-time conflict |
| 2026-12-18 | U-01 | `tools/test_ci_workflow.py` | `31c9a2857716834af3926e907cfad1c003d294361a3f885391a3a1236ca4ab24` | `d46d9b5be9328098101e03b248d61f5b3bd217210246a8b0195b6407e015dfdc` | U-97 pins existing jobs' actions; red-team follow-up from U-01. `syntax-check` and `tests` may differ from main only in `uses:` becoming `<owner>/<repo>@<40-hex sha>` (`# vX.Y.Z` comment allowed) and `with: persist-credentials: false` on checkout; everything else still equal. Fixture `ci_main_jobs.json` unchanged. | test-author (not U-01's author) per orchestrator |
