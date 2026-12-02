# M4 wave B review: planner, executor, diff runner, checkpoint

Findings: 0 High, 3 Medium, 10 Low.

## Scope and what was read

This is an independent review of M4 wave B as it stands uncommitted in the working tree. It
was done by reading only. Nothing was built, run or booted, so every finding below is
"judged by reading" unless it says otherwise.

Read in full:

- Task 7: `daemon/aviaryd/Changes/Plan/ApplyPlanner.swift`, `PlanTypes.swift`.
- Task 8: `daemon/aviaryd/Changes/Apply/ApplyEngine.swift`, `ApplyWorker.swift`,
  `ApplyDisk.swift`, `ApplyFiles.swift`, `ApplyStore.swift`, `ApplyTypes.swift`.
- Task 9: `daemon/aviaryd/Changes/Diff/DiffProcess.swift`, `DiffHelper.swift`,
  `DiffRecordChecker.swift`, `DiffPath.swift`, `DiffWire.swift`, `ChangeSetBuilder.swift`,
  `sandbox/diff.sb`, `tests/security/sandbox-diff.sh`.
- Task 10: `daemon/aviaryd/Changes/Checkpoint/FlushGate.swift`, `FinalCheckpoints.swift`,
  `CheckpointFolders.swift`, `CheckpointRecords.swift`.
- Task 10b: the git diff of `Runs/RunCoordinator.swift`, `Runs/LiveRunParts.swift`,
  `VM/VMManager.swift` (with the pause and resume code around it, lines 1270 to 1661),
  `Daemon/Service/LiveServeServices.swift`, `Package.swift`.

Read for context only: `Changes/SafeFS/ProjectRoot.swift`, `AtomicWrite.swift`,
`Changes/Journal/JournalReader.swift`, `Storage/ChangeStore.swift`, `docs/plans/m4-plan.md`
(H1 to H33), `docs/plans/m4-review-a2.md`.

Tests: the test names of every Plan, Apply, Diff and Checkpoint test file,
`RunCheckpointTests.swift` and `CheckpointPauseTests.swift` were listed, and the files were
searched for the cases named in question 7. The test bodies were not read line by line.

Not reviewed: `tests/integration/runner/` and the Makefile (another task is editing them).
The accepted limits A2-4, A2-6, A2-7 and A2-8 are not reported again.

## Short answers

1. **Can guest input make an apply write, delete or chmod outside the root, inside `.git`, or
   over a file the person changed?** No path was found. Every operation goes through SafeFS
   (no-follow walk from the root descriptor, root identity, `refuseGit`, fold collisions). Every
   write, delete and chmod checks the hash and mode of `before` on the open file, and each
   write checks the checkpoint file against `after` first. The planner's own `.git` test is
   weaker than SafeFS (B-5), but SafeFS still refuses.
2. **H19 order, H33, crash recovery.** The order is kept and the plan, with its temporary
   names, is on disk and synced before the first write. Recovery classifies by hashing, not by
   marks, and removes a temporary file only when it holds `after`. No lost bytes were found.
   Three cases report or record the end state wrongly: B-1, B-2 and B-3.
3. **Executor decisions.**
   - `rows.json` beside the journal: sound. It is written and synced first. See B-10.
   - Own `JournalAppender`: sound. It cuts a torn last line. See B-3 for one misuse.
   - A rolled-back apply stores no row: sound when the rollback was whole. Not sound when a
     reversal failed (B-1).
   - Partly foreign rows stay `pending`: sound, and the paths are listed.
   - Restores lose extended attributes: acceptable as a known limit (B-8).
   - Undoing a chmod keeps quarantine: sound. It is the safe side.
   - The space check counts the `pre/` copies: sound.
   - `checkUndoAllowed`: sound for safety. Its reading of "latest" needs recording (B-11).
4. **Can Undo overwrite a later change?** No. Each reversal runs only while the name holds
   exactly `after` (hash and mode), and SafeFS checks the hash again on the open file. A
   deleted file is put back with `RENAME_EXCL`, so a file the person made at that name stays.
5. **Diff runner.** The live path always builds the helper with the profile
   (`LiveRunParts.swift`, `LiveRunCheckpoints.make`); the unsandboxed initialiser is internal.
   Line, total and time limits are enforced and the helper is killed and reaped. Every record
   is checked as hostile. `diff.sb` denies by default and allows no write, no network, no fork,
   and reads only of the helper, system libraries, and the two folders.
6. **Checkpoint.** A `flushed` counts only while a flush is pending and only with the exact
   128-bit random token. A protocol 1 guest, a refusal, a send failure, a stopped VM and
   silence each give an incomplete checkpoint within the limit; no hang was found. A pause
   failure stops the VM; when the stop fails too, no clone is made. The clone goes to
   `1.partial` and is renamed with `RENAME_EXCL`. Pauses and resumes take turns, a VM with a
   driver call still out is refused and stopped, and nothing removes the reason `checkpoint`,
   so a wake or freed disk does not resume the VM during the clone. Two small points: B-12
   and B-13.
7. **Negative tests.** Yes, for most protections: bad paths, links, fold collisions, `.git`,
   change during the write, a moved project, a damaged journal, a kill at every step, wrong
   tokens, the 5 second limit, pause failure, a link as the workspace, endless helper output,
   and the profile's denials. Missing: a rollback whose reversal fails (B-1), Finish over an
   operation that already has a mark (B-3), a `.git` spelling with ignorable code points in
   the planner (B-5), and `pauseForCheckpoint` with a driver call out or a pause that passes
   its limit (B-13).

## Findings

| ID | Severity | Where (path:line) | What goes wrong | Suggested fix |
|---|---|---|---|---|
| B-1 | Medium | `daemon/aviaryd/Changes/Apply/ApplyEngine.swift:155-168` (also `:218-227`, `:255-263`) | A rollback whose reversal fails is still closed as rolled back. `worker.reverse` returns `.kept` when it cannot put a file back, for example on a full disk, which is a likely cause of the rollback. The journal then gets `rollback`, `store` is nil, and no `applies` row exists. Neither Undo nor Finish can run again. The person's old version is only in `applies/<n>/pre/<seq>`, and the project holds the agent's version. No bytes are lost, but the person cannot get the file back without help. | When any reversal failed for a reason other than "changed since", do not write `rollback`. Leave the journal interrupted so recovery offers Undo again, and say so in the report. Add a test with a fault in `undoSafeFS`. |
| B-2 | Medium | `daemon/aviaryd/Changes/Apply/ApplyEngine.swift:131-144`, `:192-198` | A crash after `journal.finish()` and before the caller's `recordApply` leaves a complete journal with no `applies` row. The files are applied, the rows stay `pending`, `checkUndoAllowed` refuses Undo, and `interruptedApplies` lists only interrupted journals. No engine function rebuilds the store update from `rows.json`. | Add a function that returns the store update for a complete journal that has no row, built from `rows.json` and the journal. Call it at daemon start beside `interruptedApplies` (task 11). |
| B-3 | Medium | `daemon/aviaryd/Changes/Apply/ApplyEngine.swift:247`; `daemon/aviaryd/Changes/Journal/JournalReader.swift:199-211` | Finish can damage its own journal. When an operation already has a `done` mark but the disk now holds `before` (the person removed a folder the apply made, or put the old content back, before choosing Finish), Finish runs it again and appends a second `done` for the same sequence. The reader treats a repeated sequence as damage. The apply is recorded as applied, but a later Undo fails with `journalDamaged`. The trigger is narrow. | Append the mark only when the journal does not hold one for that sequence, or let the reader accept a repeated mark. Add a test. |
| B-4 | Low | `daemon/aviaryd/Changes/Apply/ApplyEngine.swift:106-128` | A mismatch found at write time on one row (`SafeFSError.changed`, a collision, a refused path) rolls the whole apply back. H17, H18 and H20 speak of refusing that row. The result is safe, but one row can block all others until the person deselects it. | Either record the choice as a plan ruling, or turn these SafeFS errors into a `conflict` for the row and go on. |
| B-5 | Low | `daemon/aviaryd/Changes/Plan/ApplyPlanner.swift:233`; `daemon/aviaryd/Changes/Diff/DiffPath.swift:66-69`; compare `daemon/aviaryd/Changes/SafeFS/ProjectRoot.swift:275-280` | The planner and the record checker test for `.git` by plain case folding. SafeFS also drops default-ignorable code points. A guest path such as `.g<U+200D>it/x` passes the checker and the plan, then SafeFS refuses it and the whole apply rolls back (B-4). Nothing is written into `.git`. | Use one shared `.git` test (the SafeFS one) in all three places, so the row is refused at review. Add a planner and a checker test. |
| B-6 | Low | `daemon/aviaryd/Changes/Apply/ApplyDisk.swift:146-147` | `guardedSetMode` sets the quarantine attribute before the mode. A file without the owner write bit (0444 to 0555) is likely to refuse the attribute, and the apply rolls back. A guest can cause this. | Add the owner write bit with `fchmod` first, set the attribute, then set the final mode. |
| B-7 | Low | `daemon/aviaryd/Changes/Apply/ApplyWorker.swift:174-195` | Reversals use random temporary names that are not in the journal. H33 asks for journalled names. A crash during a reversal can leave a stray `.aviary-tmp-` file. It holds no bytes of the person that exist nowhere else. | Record the choice as a ruling, or derive the reversal's name from the operation's journalled name. |
| B-8 | Low | `daemon/aviaryd/Changes/Apply/ApplyWorker.swift:174-192` | A file restored by rollback or Undo loses its extended attributes, ACL and resource fork, since the copy in `pre/` and the write drop them. | Record it as a known limit in the plan and in `docs/owner-test-plan.md`. |
| B-9 | Low | `daemon/aviaryd/Changes/Apply/ApplyWorker.swift:248-250` | A temporary file with partial content after a crash stays in the project, and Finish skips its row. This follows H33. The person sees it only in the kept list. | Name it in the owner test plan, with the text the person will see. |
| B-10 | Low | `daemon/aviaryd/Changes/Apply/ApplyEngine.swift:207`, `:301`; `daemon/aviaryd/Changes/Apply/ApplyFiles.swift:52` | A missing or damaged `rows.json` blocks both Finish and Undo, though the journal and `pre/` are enough to put the files back. The file is synced with plain `fsync`, not `F_FULLFSYNC` as the journal is. | Use `F_FULLFSYNC`. Let Undo restore the files without `rows.json` and leave the row decisions as they are. |
| B-11 | Low | `daemon/aviaryd/Changes/Apply/ApplyStore.swift:32-38`; `daemon/aviaryd/Storage/ChangeStore.swift:167-175` | "Latest apply" skips undone applies. After apply 2 is undone, apply 1 can be undone. The file guards keep this safe, but H23 does not say it. | Record the reading as a plan ruling. |
| B-12 | Low | `daemon/aviaryd/Runs/RunCoordinator.swift:1295-1296` | Every interrupted end sets `stopped`, so a closed client or a dead gateway gives a checkpoint with trigger `stop`. A gateway that dies after the result is known, during the checkpoint, adds no incomplete cause. | Set `stopped` only for a Stop. Ask the gateway's state again just before `capture`. |
| B-13 | Low | `daemon/aviaryd/Changes/Diff/DiffPath.swift:182-184`; `daemon/aviaryd/VM/Tests/AviaryVMTests/CheckpointPauseTests.swift` | Two gaps. (a) Protected names are matched with `fnmatch` and `FNM_CASEFOLD`, which folds ASCII only. On a volume that ignores case, a name such as `Ma<U+212A>efile` (Kelvin sign) is found as `Makefile` but gets no `protected` flag. The row is still shown and applied only by the person. (b) No test covers `pauseForCheckpoint` for a VM with a driver call out, or a pause that passes its limit; the code for both reads correctly (`VMManager.swift:1392-1396`, `:1412-1415`). | (a) Fold the name and the pattern with the fold used for collisions before matching. (b) Add the two tests. |

## Checked and found sound

- Planner: the H17 table, the three resolutions, Keep both naming, renames, folder and file
  swaps, fold collisions, paths under written files, duplicate rows, temporary names, and a
  plan that does not depend on row order.
- The apply seed is random, and the plan with its temporary names is synced before the first
  write.
- The H19 order of deletes, folder removals, folder creations, writes and mode changes.
- Each write hashes the checkpoint file against `after` before it writes, and checks the name
  again after.
- Recovery settles temporary files before it classifies, removes one only when its hash
  equals `after` and it has one link, and moves the person's file back with `RENAME_EXCL` or a
  checked swap.
- Recovery and Undo open the root by the identity in the journal's `begin` record and refuse
  another folder.
- Undo and rollback touch a path only while it holds exactly `after`.
- `DiffProcess`: empty environment, close-on-exec by default, working folder `/`, a cap per
  line and in total, a timer that kills, and a reap.
- `TreeRecordChecker` and `FileRecordChecker`: unknown fields, wrong types, bad paths, a
  `protected` flag from the helper, duplicates, head-side fold collisions, summary counts and
  the limit record are all refused, and nothing is stored on a failure.
- `ChangeSetBuilder`: the daemon checks excluded names itself, an excluded row keeps its name
  only, and the rows and the change set go in one transaction.
- `diff.sb`: deny by default; reads of the two folders by real path; explicit denials of
  writes, network and fork. `sandbox-diff.sh` probes each denial and checks the log.
- `FlushGate`: exact token, only while pending, first answer only; a late answer is dropped.
- `FlushExchange`: every outcome other than `flushed` gives a reason, and the wait ends at the
  limit, on a refusal, or when the VM's messages end.
- `FinalCheckpoints.capture`: pause failure, then stop; stop failure, then no clone. The
  free-space floor of ADR 0007 is checked before the clone.
- `CheckpointFolders.clone`: the workspace is opened without following a link, the clone goes
  to `1.partial`, a failure removes it, and the rename is `RENAME_EXCL`.
- `recover`: removes a partial clone, records a whole clone that has no row as incomplete,
  clones the moved workspace when there is none, and runs a missing diff once.
- `VMManager.pauseForCheckpoint`: takes its turn with other pauses and resumes; refuses a VM
  that is starting, stopping or has a call out; a VM paused for sleep or disk only gains the
  reason; `resumeAll` for another reason leaves it paused; a stop of a paused VM does not
  resume it first.
- `RunCoordinator`: the checkpoint runs after the state save and before the VM stop, the
  change set after the stop, and a Stop during the checkpoint starts no second one.
- `StoredRunRecords`: the failure reason now keeps the other members of `runs.stats`.
