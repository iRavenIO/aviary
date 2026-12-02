# M4 plan: changes

Written by the managing session on 2 December 2026. M4 is what happens to the agent's work
after a run: the final checkpoint, `av-diff`, the change set, Review, the apply engine with its
journal, conflicts and undo (roadmap 3.4; specification 3.5 to 3.8, 9.5 to 9.8, 9.10, 9.11).

The facts this plan rests on are in `docs/plans/m4-survey.md`: parts A to G are the
requirements with their section numbers, part H is the code as it stands with `path:line`. A
task block points into that file instead of repeating it. The layout and conventions of
`docs/plans/m2-plan.md` (sections 1, 3 and 4) still hold. Builders follow
`docs/plans/builder-rules.md`.

## 1. Rulings

Each one is a reading of the specification, the amendments or an ADR, unless it says
"amendment". "Open point" with a number is a row of the survey, part G.

| # | Ruling |
|---|---|
| H1 | Scope of v1 (ADR 0006). Built: manual apply at run end, with journal and undo, for Isolated workspace runs. Not built: automatic apply (AI-8, AI-9, AI-18, the limits, the 5.19 warning), Direct mount, the Files tab, History, the Settings forms for Changes and Storage, turn and manual checkpoints. `run.changes.apply: automatic` is already refused by the version gate (`Config/Meaning/VersionGate.swift:231`); M4 adds nothing there. |
| H2 | One checkpoint and one change set per run. v1 has two triggers, run end and Stop, and both are final: the VM stops afterwards. A run therefore has checkpoint 1 and at most one change set. A Stop during the run-end checkpoint does not start a second one. The decision columns `held` and the triggers `turn` and `manual` stay in the schema and are not written. |
| H3 | Checkpoint order (9.5, B13, open point 8). Host sends `flush(token)`. The guest freezes what is left of the run's processes (SIGSTOP to the run's process group and session), calls `syncfs` on the share, and answers `flushed(token)`. The host waits 5 seconds, pauses the VM, clones the workspace into `runs/<id>/checkpoints/1/`, then stops the VM instead of resuming it. No `thaw` message is built; it comes with turn checkpoints. The clone uses the existing clone walk (`CloneWalk.swift`), without following links. |
| H4 | Incomplete checkpoints (ADR 0007). The checkpoint is marked incomplete when the guest does not answer in 5 seconds, when the pause fails, when the VM or a gateway helper died, or when the daemon finds on restart a run that was running. In each case the workspace as it stands is cloned and the change set carries `incomplete`. Manual apply is allowed; the API returns the warning text "The agent's last writes may be missing." A gateway death ends the run as Stop does (B16) and then takes this path. |
| H5 | `av-diff` is a Go program with its own module in `helpers/av-diff`, standard library only, built by `make build-go` into `.build/go` and packaged like the other helpers. It never runs another program and has no git code. |
| H6 | `av-diff` interface (open point 12). Two modes. `av-diff tree --base <dir> --head <dir>` reads a start message on standard input (JSON: exclusion patterns, VM-local folder names, limits) and writes JSON Lines on standard output: one `change` record per path, then one `summary`. `av-diff file --base <dir> --head <dir>` reads one relative path on standard input and writes `hunk` records and an `end` record. The tree mode runs once per checkpoint. The file mode is a new short process per request; the daemon never parses file content itself. Limits: 200,000 files, 4 KiB per path, 64 KiB per record, 2 MiB per file diff (then `truncated`), 120 seconds for a tree, 10 seconds for a file. Over a limit the helper stops with a `limit` record and the change set is not created; the run's change status says why. |
| H7 | The daemon trusts nothing from `av-diff` (B2). It checks every record: known type and kind, relative path without `..`, NUL, empty parts or a leading slash, at most 255 bytes per name, hashes of 64 hex digits, counts inside the limits, no path twice, no path part equal to `.git` in any letter case (review A-4; SafeFS refuses such a path as well). One bad record fails the whole change set. The host accepts `flushed` only while a `flush` is pending and its token matches, and never decides from `frozen` or `synced` (review A-14). |
| H8 | Sandbox. `sandbox/diff.sb` gives read access to the two folders passed as parameters and to the helper's own binary, and nothing else: no network, no write, no process start. The test `tests/security/sandbox-diff.sh` tries each (S-9). |
| H9 | Unchanged files are found without hashing: same type, size, mode and modification time in nanoseconds in baseline and checkpoint. Both are clones, so untouched files keep these values. A guest that fakes the time of a changed file hides that file from the change set; such a file is then never applied, so the project cannot be harmed. Everything else is hashed with SHA-256. |
| H10 | The applied tree (open point 2) is not stored as files. With H2 it is the baseline plus the rows of `changes` whose decision is `applied`. B for a pending change is always the baseline version. |
| H11 | Kinds (open point 4). `av-diff` reports `added`, `modified`, `modeChanged`, `deleted`, `renamed` and `typeChanged`. A rename is found by equal hash between one deleted and one added path; it is one row and is applied as write then delete. A change between a regular file and a folder is reported as deletions plus additions, never as `typeChanged`. `typeChanged` is kept for a regular file that became a symlink or a special file, or the reverse. Empty folders are not changes. |
| H12 | What is never applied (A8, AI-4, AI-14, AI-12, open point 3). Symlinks, special files, `typeChanged` rows and paths that match an excluded pattern appear in the change set with the flag `notAppliable` and a reason. They have no tick box; an apply request that selects one is refused with `invalidState`. Excluded names created by the agent (AI-12) are listed by name only, with no hash and no diff. Hard links arrive as separate regular files. |
| H13 | Excluded patterns have one source: the daemon. It sends the list to `av-diff` in the start message and checks every path again itself before a write (MC-11). The three files `.npmrc`, `.pypirc` and `.yarnrc.yml` are excluded when `av-diff` finds in them a line with `_authToken`, `_auth`, `_password`, `password`, `npmAuthToken` or `npmAuthIdent` as the key (open point 10). |
| H14 | `.gitignore` (open point 9). `av-diff` reads the `.gitignore` files and `.git/info/exclude` of the baseline, not of the checkpoint, so an agent cannot move its changes into the collapsed group by editing an ignore file. Grammar: comments, blank lines, `!`, a leading or trailing `/`, `*`, `?`, `[...]` and `**`; case sensitive. Global ignore files are not read. Ignored changes carry the flag `ignored`, are counted apart and are not ticked by default. |
| H15 | Flags: `protected` (9.7 defaults plus `run.changes.protected`, matched by the daemon), `executableAdded`, `symlink`, `special`, `hiddenChars`, `large` (over 5 MB), `binary`, `ignored`, `notAppliable`. `hiddenChars` covers bidirectional controls, other control characters, and U+200B to U+200D, U+2060 and U+FEFF inside a line, in the added or changed lines and in the path itself. A byte order mark at the start of a file is not flagged. The API returns each path twice: raw, and a display form with markers such as `\u{202E}` (S-3). |
| H16 | Text diffs are made on request and not stored (open point 7). Myers, up to 50 MB per side and only when the first 8 KiB hold no NUL; otherwise the answer is "binary changed" with sizes and hashes. `fileDiff(runId, path, checkpoint)` accepts checkpoint 1 only. `changes.patch` belongs to export and is not in M4. |
| H17 | Apply rule (9.8, open point 5). B, A and Y are each "absent" or a hash with the read, write and execute bits. Y equal to B: write A, or delete when A is absent. Y equal to A: nothing is written and the row becomes `applied`. Anything else is a conflict. Conflicts are found twice: when the change set is opened, and again by hashing Y right before each write (AI-3). |
| H18 | Resolutions. Keep mine: nothing is written, decision `skipped`. Take agent's: A replaces Y, or Y is deleted when A is absent; Y goes to `pre/`. Keep both: A is written beside Y as `name.aviary.ext`; if that name is taken, `name.aviary-2.ext` up to 99, then the row fails. Keep both is not offered when A or Y is absent. An apply request that meets a conflict with no resolution writes nothing for that row and returns it in the result as `conflict`; the other rows go on. |
| H19 | Write steps, in this order for one apply: deletions deepest first, removal of folders that became empty and are absent from the checkpoint, creation of missing folders (mode 0755), writes, mode changes. A mode change alone is `fchmod` on the opened regular file. A write is: temporary file in the same folder, mode with read, write and execute bits only, `fsync`, rename. `com.apple.quarantine` is set when the execute bit is new or the content starts with `#!` (AI-7). A deletion clones Y into `pre/` first, checks the copy's hash, then unlinks. |
| H20 | Path safety (9.8, A8, MC-9). Before any write the engine opens the project root and compares its device and inode with the project's record (`ProjectCreation.swift:88`) and with the forbidden folders (`ShareRoot.swift`); a mismatch refuses the whole apply and writes nothing (AI-17). Every path is walked from the root descriptor with `openat` and `O_NOFOLLOW`, one part at a time; a part that is a symlink, or not a folder, refuses that row (AI-4). Existing files are opened with `O_NOFOLLOW` and `O_NONBLOCK` and must be regular. A new name is compared with the folder's entries after case folding and Unicode normalisation; a different name that folds to the same one is a conflict (AI-6). The check runs on every volume, case sensitive or not. |
| H21 | Journal (open point 1). `runs/<id>/applies/<n>/journal.jsonl`, one JSON object per line, version field `v: 1`. Records: `begin` (apply id, change set id, root identity, number of operations), `plan` (sequence number, operation `delete`, `rmdir`, `mkdir`, `write` or `chmod`, path, hash and mode before, hash and mode after), `done` (sequence number), `end`, `rollback`. Every `plan` record is written and synced before the first write. `done` marks are synced at least every 64 operations and at the end. Recovery does not trust the marks alone: it hashes each path and reads "equals after" as done and "equals before" as not done; anything else is listed as changed by someone else and left alone. |
| H22 | Crash and disk full (ADR 0007, open point 1). A write error during Apply, disk full included, makes the engine roll back at once from the journal: the project returns to the state before Apply, the journal gets `rollback`, the caller gets `capacity` or `internal`. Before the first write the engine also refuses when free space on the project's volume is below the bytes to write. A journal with `begin` and no `end` or `rollback`, found when the daemon starts, is an interrupted apply: nothing is done by itself, and the change set reports it with the two choices Finish and Undo (AI-10). |
| H23 | Undo (9.10). Operations run in reverse. A path is restored only when it still holds exactly what the apply wrote; others are skipped and listed (AI-11). The changes that were restored return to `pending`; skipped ones stay `applied`. `applies.undoneAt` is set. Only the latest apply of a run that is not undone can be undone, and only while its `pre/` folder exists; otherwise `invalidState`. An undo cannot itself be undone. |
| H24 | States (open point 6). A change is `pending`, `applied`, `skipped` or `discarded`. Rows not selected in an apply stay `pending`. The state of a change set is derived by one function: any row pending and none applied gives `pending`; any pending and some applied gives `partial`; none pending and some applied gives `applied`; none pending and none applied gives `discarded`. `decidedAt` is set when no row is pending and cleared when Undo makes one pending again. The run's `changeStatus` follows the change set, and is `none` when the change set is empty. Discard marks every pending row `discarded`. |
| H25 | Amendment C11: one method beyond spec 14.1, `resumeApply(applyId, choice)` with `finish` or `undo`, for an interrupted apply. The spec demands the two choices and names no call for them. |
| H26 | Events. M4 writes no rows to `events`. The `checkpoint` and `apply` events and the file history under a diff come with M5, which reads the M4 tables. |
| H27 | Review window (open point 14). The spec puts Review in this step, so M4 builds a working window: list with groups and flags, diff pane, ticks, the rule that a protected file can be ticked only after its diff was shown, conflict choices, progress, the result with Undo, and the Finish or Undo prompt of H22. M4 also turns on the change status chip and the "Review changes" button in the run detail. Left for M6: notifications with actions, the badges in Runs and the menu bar, the full keyboard map, the "Blocked during this run" bar. Until M6 the output folder button of the preview stays. |
| H28 | CLI. `aviary review <run-id>` prints one line with the counts and asks the app to open the window through the URL `aviary://review/<run-id>`; with no app it prints where to look and ends with status 0. The result line of `aviary run` gains "N files changed · review open in Aviary". No other command is added. |
| H29 | Versions. The guest protocol number, the daemon protocol number and the schema version each rise by one if the task that touches them changes the wire or the tables. The existing tables already hold what M4 needs; a migration is added only for a missing column, and task 5 says which. |
| H30 | Retention (open point 18). M4 records `decidedAt` and refuses Undo once `pre/` is gone. The hourly sweep that deletes old workspaces, checkpoints and undo data is not built in M4; it is listed as open in the handover and belongs with the storage work before the full v1. |
| H31 | Performance. The 300 ms pause budget assumes a whole-tree clone; the clone here is file by file. Task 10 measures the checkpoint of 10,000 files and records the number in the handover. Since v1 does not resume the VM (H3), a miss does not block M4. AI-15 (first diff within 1 second for 10,000 changes) is a gate test. |
| H32 | Reviews and VM runs follow ruling G18 of the M3 plan: one independent review and one round of fixes per wave; a second pass only for a High or Medium finding, reading only that fix; real VM scenarios once per wave; after a fix only the failed scenario again. |
| H33 | Rulings from review A of wave A (`m4-review-a.md`, `m4-review-a2.md`). Delete and replace keep the H19 order and close the check-to-act window: hash by name, copy to `pre/`, move the file aside (delete) or swap it (replace) under a temporary name, check the moved file on its descriptor, then unlink. A file that cannot be put back is reported with its temporary name (`strandedAside`), never removed. The executor chooses the temporary name and records it in the journal for `write` and `delete`; recovery removes such a file only when its hash is the operation's `after`. Known limits, accepted: a program that already holds the file open can still write to it before the unlink (A2-4); the folder-name cache can miss a name another program adds in the same instant, with no overwrite as a result (A2-6); a volume without `RENAME_SWAP` or `RENAME_EXCL` fails each delete and replace with an error, and task 8 checks the volume once and refuses the apply with a clear message (A2-7); a cloned write reads source and clone once more to compare them (A2-8). A hard-linked or unreadable project file is not replaced, deleted or given a new mode. Task 8 also owns: setting `tempName`, the recovery rule above, and the ACL question on clones (A-10). Task 10 owns: a refused `flush` and a protocol 1 guest both give an incomplete checkpoint; `flushed` is accepted only while pending and with the right token (A-14). |
| H34 | Rulings from review B of wave B (`m4-review-b.md`). A mismatch found at write time on one row (a file changed since the check, a name collision, a refused path) rolls the whole apply back; the person deselects the row and applies again (B-4). This is the safe reading of H17, H18 and H20, and task 13 must show which row stopped the apply. A reversal (rollback or Undo) uses a fresh temporary name that is not in the journal; a crash during a reversal can leave a stray `.aviary-tmp-` file that holds no bytes found nowhere else (B-7). A file put back by rollback or Undo loses its extended attributes, ACL and resource fork (B-8). A temporary file with partial content after a crash stays in the project and is listed as kept (B-9). The latest apply for Undo is the latest one that is not undone, so after apply 2 is undone, apply 1 can be undone (B-11, reading of H23). A complete journal with no stored row is rebuilt at daemon start by the engine function task 8 provides; task 11 calls it beside `interruptedApplies` (B-2). A gateway that dies during the checkpoint adds no incomplete cause (second half of B-12, accepted). |
| H35 | Project identity (found by the first real run of `run-apply-undo`). The record of a project stored the device and inode of its folder only when the project was created. A folder that the person deleted and made again at the same path (a fresh clone) then failed the H20 check for ever. Now every run start compares the folder with the record and stores the new identity when it differs (`ProjectCreation.swift`, `refreshed`). The record alone is not what apply checks against: see H36. |
| H36 | Rulings from the review of wave C (`m4-review-c.md`, 0 High, 2 Medium, 6 Low). C-1: each run records the device and inode of the project folder it was started on, in `runs/<id>/project-root.json`, written when the workspace is built (`RunProjectIdentity`). Apply, Undo, resume and the root claim use that identity, so a change set is written only into the folder its run was made from; a folder that was replaced since is refused with the H20 message. A run with no such file (made before this ruling) falls back to the project's record. A file that is there but cannot be read as version 1 refuses every write. This also settles C-5: an apply made on an earlier folder is refused with the true reason. C-2: after Undo the Review window ticks only the rows that Undo made pending again. C-8: the display form doubles a real backslash. Accepted and left open: C-3 (an interrupted apply blocks only its own run, not other runs of the same project), C-4 (a failed database write after a finished apply is repaired only at the next daemon start), C-6 (a damaged journal is not logged at start and not shown), C-7 (reasons and error texts that carry file names reach the window without the H15 escaping). They go to the M7 list. |

## 2. Approval point

Covered by the standing go-ahead once this plan is committed:

- No download. `av-diff` uses the Go standard library only.
- Real VM boots for the scenarios of tasks 10 and 14.
- One small APFS disk image, made and removed by the out-of-space test with `hdiutil`, mounted
  without showing in Finder under a temporary folder. No `sudo`.

Not covered: nothing new. Task 23 of M3 (a real credential) stays with the owner.

## 3. Task table

The files each task owns are listed in `docs/plans/m4-survey.md`, part H, last table.

| Task | What | Agent | Wave | After | Tests it can pass |
|---|---|---|---|---|---|
| 1 | `av-diff` tree mode: walk without following links, hashing, kinds, renames, flags, limits, record format, the `main` of both modes | builder-boundary | A | | AI-13, AI-14, FS-7, FS-10 (helper side), S-3 (helper side) |
| 2 | `av-diff` packages for text: Myers diff, binary test, hidden characters, the ignore grammar, the token test of H13; fuzz targets | builder-boundary | A | | AI-12 (helper side) |
| 3 | Safe file operations in Swift: root identity, parent walk, collision check, regular-file open, hashing, atomic write, quarantine | builder-boundary | A | | AI-4, AI-5, AI-6, AI-7, AI-17 (unit level) |
| 4 | Journal: record format, writer, reader, classification for recovery | builder-boundary | A | | |
| 5 | Storage: record types and store functions for checkpoints, change sets, changes and applies; the state function of H24; a migration only if a column is missing | builder | A | | |
| 6 | Guest protocol: `flush` and `flushed` with the freeze, Swift and Go sides, limits, fixtures | builder-boundary | A | | |
| A-check | Checks, one review of wave A, fixes, commit | managing session, reviewer | A | 1 to 6 | |
| 7 | Apply planner, pure: the rule of H17, resolutions, operation order | builder-boundary | B | A-check | AI-1, AI-2 (planning) |
| 8 | Apply executor, undo, recovery and rollback, on tasks 3, 4 and 7; the integration tests on temporary folders | builder-boundary | B | 7 | AI-1 to AI-7, AI-10, AI-11, AI-17, AI-19, the two ADR 0007 tests |
| 9 | `av-diff` runner in the daemon: helper start under `diff.sb`, record checks of H7, change set builder, protected matching; sandbox test; packaging | builder-boundary | B | A-check | AI-12, AI-13, AI-14, S-9 |
| 10 | Checkpoint in the run path: flush, pause, clone, stop; incomplete cases of H4; restart handling; change status; the timing of H31 | builder-boundary | B | 9 | FS-2 |
| B-check | Checks, one review of wave B, one VM scenario (a run that edits files ends with a change set), fixes, commit | managing session, reviewer | B | 8, 10 | |
| 11 | Daemon API: `changeSets`, `changeSet`, `apply`, `discard`, `undo`, `fileDiff`, `resumeApply`; both fakes; one owner for the XPC files | builder-boundary | C | B-check | AI-15 |
| 12 | CLI `aviary review`, the result line, the URL scheme | builder | C | 11 | |
| 13 | Review window and the run detail entries of H27 | builder | C | 11 | UX-4 (chip) |
| 14 | Integration scenarios on real VMs: full flow with apply and undo through the API (AI-16, AI-1, FS-2), hostile workspace (S-3, AI-4, AI-14, FS-10) | managing session | C | 11 | AI-16, S-3 |
| 15 | `make m4-gate`, one review of wave C, fixes, traceability, owner test plan, commit | managing session, reviewer | C | 12, 13, 14 | |

One owner per file. A file a task owns belongs to that task alone until the task is accepted.

## 4. Rules for every task

- Read the rulings above, then the survey rows named in the brief, then the code it names.
- The workspace, the checkpoint and everything `av-diff` reports are untrusted. So is the
  project folder at apply time: another program may change it between any two steps. A task
  marked `builder-boundary` ships negative tests: malformed input, oversized input, and the
  bypass each check exists to stop.
- No host code runs git or any project tool, and no host code opens a file by following a
  link (MC-8). A test proves each claim, not a comment.
- Tests work on temporary folders only. No test reads or changes the real `~/.aviary`, the
  real `~/Library/Application Support/Aviary`, the real Keychain or any real project.
- Go tests run with the race detector.
- Acceptance, from the repository root: `(cd helpers/av-diff && go vet ./... && go test -race
  ./...)` for the helper; `swift build --build-tests` and the package's own test filter for
  Swift tasks; `make lint` for both.

## 5. Done when

- `make m4-gate` passes: `m3-gate`, the helper's tests with the race detector, its fuzz
  targets for 30 seconds each, the sandbox test for `diff.sb`, the Swift suite with the
  apply-integrity tests.
- The apply-integrity suite passes for manual apply: AI-1 to AI-7, AI-10 to AI-17 and AI-19.
  AI-8, AI-9 and AI-18 are marked deferred with ADR 0006 as the reason.
- The two tests of ADR 0007 pass: recovery after the daemon is killed during Apply, and disk
  full during Apply.
- The scenarios of task 14 pass on real VMs.
- Every M4 row of `docs/traceability.md` names its test or says why it is deferred. MC-8,
  MC-9 and the apply half of MC-11 are closed.
- `docs/owner-test-plan.md` lists the hand steps for Review, Apply, a conflict and Undo.
