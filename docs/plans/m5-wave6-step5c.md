# Wave 6 step 5c: real run size and clean-up after the end (3 December 2026)

This step follows step 5b, item F5 (`docs/plans/m5-wave6-plan.md`), and comes before step 6. The owner
chose two fixes: show what a run really holds, and clean up a run once its Changes are final.

## 1. Findings

Who reads a run folder (`<data>/runs/<id>/`) after the run ends:

- **Changes view.** `ChangeService.fileDiff` (`Changes/Service/ChangeService.swift:191-253`) reads
  `data.baseline(run)` and the checkpoint, only for the change set's row paths.
- **Apply.** `ChangeServiceWrites.apply` (`ChangeServiceWrites.swift:39-102`) and `planChanges` read each
  row's path in `checkpoints/1`, `oldPath ?? path` in `baseline`, and the folders above each row. Missing
  files give "The run's saved files are gone" (`openOwn`, 407-415) or "The checkpoint of this run is
  missing." (`ApplyEngine.openCheckpoint`, `ApplyEngine.swift:452-460`).
- **Undo.** `ApplyEngine.undo` (`ApplyEngine.swift:363-388`) reads only `applies/<n>/`. `undoUpdate`
  (392-406) sets the rows back to pending, so a later apply needs the checkpoint again.
- **Finishing an interrupted apply.** `resumeApply` with Finish (`ChangeServiceWrites.swift:144-181`,
  `ApplyEngine.swift:289`) reads the checkpoint.
- **File history.** `FileHistoryService` (`FileHistoryService.swift:214-282`) uses stored blobs, plus
  `data.baseline(run)` for a path's first version (271). It never reads `workspace` or the checkpoint.
- **Resume.** The agent's session lives in `<root>/projects/<project-id>/agent-state/<agent-id>/`
  (`AgentStateStore.swift:7`), not in the run folder. Resume does not need the run folder.
- **Trace.** Needs the database and `terminal.cast`.
- **Output folder.** It is the `workspace`, shown only when that folder exists (`LiveRunParts.swift:258-260`,
  `RunListColumn.swift:339-340`). After clean-up the menu item goes away.
- **Delete and the start sweep.** `RunDelete` (`RunDelete.swift:51-155, 185-201`) handles a missing
  `workspace` or checkpoint.
- **Risk found.** `discardRunFolder` (`LiveRunParts.swift:283-287`) deletes the whole run folder when
  `movedWorkspace == nil`. After clean-up that is always true. It must keep the folder when a checkpoint
  exists or `cleanedAt` is set.

"Changes final": `changesets.decidedAt` is set when no row is pending or held. An empty change set gets
`decidedAt = createdAt` (`ChangeStore.swift:45`). Undo clears it again. A run whose diff failed has a
checkpoint and no change set (`FinalCheckpoints.swift:122-186`).

Locking: `claim` and `release` on `busyRoots`, keyed by the project root's device and inode
(`ChangeServiceSupport.swift:66, 75-84`); `deletingRuns` and `refuseDeleting`; `activeFolders`,
`refuseInterrupted` and `liveBusy` (`ChangeServiceDelete.swift:32-66`).

Size today: not computed or shown anywhere. The ADR 0007 checks (`VM/FreeSpace.swift`) use only the
volume's free space.

## 2. Rulings

- **E85 Real size is a run's private bytes.** A walk of `runs/<id>/` sums `ATTR_CMNEXT_PRIVATESIZE` per file
  (`getattrlistat`, `FSOPT_NOFOLLOW | FSOPT_ATTR_CMN_EXTENDED`), stays on the same device, goes at most
  256 levels deep, and adds the allocated size of blobs that only this run references. The allocated sum
  is kept too, to explain what Finder shows. Reason: this is what deleting the run gives back; the logical
  sum (72 GB for 17 runs on the owner's Mac) is not.
- **E86 Wording.** Info: "Disk use: 12 MB. Finder may show 4.4 GB because most files are shared with your
  project." Delete confirm: "Deleting frees at least 12 MB. Space shared with other sessions of this project
  is freed only when the last of them is deleted." Run list row: the size only.
- **E87 ADR 0007 checks stay on free space.** `FreeSpace.whatToDelete` adds "sessions you no longer need
  (the Runs list shows what each one holds)".
- **E88 Clean-up ready** when all hold: the run has ended; it has a change set that is not live and has
  `decidedAt` (an empty set counts); `cleanedAt` is not set; no apply is interrupted; the run is not being
  deleted. A run with no change set is never cleaned: its checkpoint is the only record of the work.
- **E89 Undecided runs are never cleaned automatically.** Their `workspace` holds work the person has not
  looked at. Real size and Delete let the person choose.
- **E90 What clean-up removes.** `workspace` goes (renamed to `runs/<id>/.cleanup-workspace`, then removed
  with `removeTree`). `checkpoints/1` is trimmed in place to the change set's row paths and the folders
  above them. `baseline` is trimmed to the row paths, `oldPath` values and the paths in `file_versions`.
  `staging` and `history-tmp` go when present. Kept: `applies/`, `project-root.json`, `terminal.cast`.
  Diffs, Undo, apply after Undo, history and resume keep working, and the F5 risk shrinks to the files the
  run changed.
- **E91 Locking.** Clean-up is a `ChangeService` actor method: claim the root key, `refuseDeleting`,
  `refuseInterrupted`, check `activeFolders` and `liveBusy`, and hold the key through all file work. A busy
  key puts the run in a `cleanupPending` set, retried on `release` and at start. The trim is idempotent, so
  the start sweep finishes a clean-up that was cut short.
- **E92 When.** After an apply, Finish or discard that leaves the set decided; at the end of a run after its
  state has moved; in the start sweep. Size is measured after each clean-up, at the end of a run, at start
  for ended runs with no size yet, and on demand.
- **E93 Protocol 10, schema 6.** New method `runDiskUse(runId)`. `RunSummary` gains `diskBytes`,
  `diskApparentBytes` and `cleanedAt` (decoded with `decodeIfPresent`). `Migration0006` adds
  `runs.diskBytes`, `runs.diskApparentBytes`, `runs.diskMeasuredAt` and `runs.cleanedAt`. Step 6 moves to
  protocol 11 (E84 changes with it).

Decided by the managing session under the standing go-ahead: trim rather than remove the checkpoint
(keeps diffs and apply after Undo); never clean undecided runs (keeps unseen work); step 6 to protocol 11.

## 3. Tasks

Order: W6-DAEMON-9, W6-DAEMON-10, W6-DAEMON-11, W6-APP-11. The CLI does not change.

### W6-DAEMON-9 (builder-boundary): measure, schema 6, protocol 10

Files: new `daemon/aviaryd/Storage/RunDiskUse.swift`; `Storage/Schema/Migration0006.swift`,
`SchemaVersion.swift`, `Migrations.swift`; the run queries and records; `shared/AviaryKit/.../Models/Run.swift`,
`XPC/RunTypes.swift`, `AviaryDaemonProtocol.swift`, `DaemonConnection.swift`, `ProtocolVersion.swift`;
`Daemon/Service/DaemonAPI.swift` (`summary`, `listRuns`, `getRun`); tests.

Behaviour: `measure(run)` as E85. `runDiskUse` measures, stores and returns; refused for an active run or one
being deleted. The summary carries the stored values.

Fail first: a file and its clone each measure 0 private bytes; a fresh copy measures its full size;
migration 5 to 6 keeps rows; `RunSummary` round-trips with and without the new fields; protocol is 10.
Negative: a link to a large file outside is not counted; a folder on another device is not entered; a tree
deeper than 256 stops with an error; an unknown run id gives `notFound`.

### W6-DAEMON-10 (builder-boundary): clean-up and locking

Files: new `Changes/Checkpoint/FolderTrim.swift`; new `Changes/Service/ChangeServiceCleanup.swift`;
`ChangeService.swift` (state, start sweep); `ChangeServiceSupport.swift` (`release` retries, claim
message); `ChangeServiceWrites.swift` (hooks after apply, Finish, discard); `Storage/RunDelete.swift` (make
`removeTree` usable); tests.

Behaviour: `cleanUp(run)` per E88, E90, E91. The trim keeps only listed relative paths and their parent
folders, removes all else with `removeTree`, never follows a link. `cleanedAt` is set last, then the run is
measured. The start sweep removes only `.cleanup-workspace` and repeats trims for ready runs without
`cleanedAt`.

Fail first: after apply, `workspace` is gone, each row's diff works, `cleanedAt` is set; after Undo, apply
works again; after discard, clean-up runs; an undecided run and a run with no change set are untouched; a
clean-up cut short is finished by the start sweep. Negative: a link in `workspace`, `checkpoints` or
`baseline` pointing outside is unlinked and its target unchanged; a row path with `..` or an absolute path is
refused; a file swapped for a link between listing and removal is not followed; clean-up is refused for a
running run, an interrupted apply, a run being deleted, and while another claim holds the key; the project
folder is byte for byte unchanged.

### W6-DAEMON-11 (builder-boundary): triggers and the discard guard

Files: `Runs/RunCoordinator.swift` (`finish`), the run parts protocol and `Runs/LiveRunParts.swift`
(`discardRunFolder`), `Daemon/Service/LiveServeServices.swift` (wiring, start sweep, measure at start); tests.

Behaviour: the end of a run calls `cleanUp` and measures. `discardRunFolder` keeps the folder when a
checkpoint or `cleanedAt` exists.

Fail first: a run that ends with an empty change set is cleaned; `discardRunFolder` keeps a cleaned folder.
Negative: a run being deleted while it ends is neither cleaned nor measured.

### W6-APP-11 (builder): show the size

Files: `DaemonClient`; `apps/Aviary/Core/Sources/RunInfoRows.swift`; `AppModel.swift`; new
`Core/Sources/DiskUseText.swift`; `Features/Runs/RunListColumn.swift`; tests; `Makefile` (render
`runs-disk-use`).

Behaviour: the row caption shows the size (`Formatting.byteSize`). Info shows "Disk use" with the E86 text
and "Cleaned up: working copy removed". The delete confirm calls `runDiskUse` and shows the E86 text.

Fail first: text for 0 bytes, for a shared size, and for an unknown size ("Not measured yet").

## 4. Amendment C32 (added to `docs/v1-amendments.md`)

A run shows the space it really holds (its private bytes), with a note that Finder counts shared clones in
full. When a run has ended and its Changes are all decided, Aviary removes its working copy and trims its
saved copies to the files it changed; diffs, Undo, history and resume keep working. A run whose Changes are
not decided is kept whole until the person decides or deletes it. Protocol 10, schema 6; step 6 becomes
protocol 11. Reason: step 5b item F5 (rulings E85 to E93).

## 5. Owner test steps

1. Compare `du -sh` of a run folder with the size the app shows. Expected: MB in the app where `du` shows
   GB, and Info explains why.
2. Apply a run. Expected: its `workspace` is gone; diffs and History still open.
3. Undo, then apply again. Expected: it works.
4. Discard a run. Expected: it is cleaned up.
5. Leave a run undecided and restart the daemon. Expected: the run stays whole.
6. Open the delete confirm. Expected: "frees at least X" and the shared-space note.

Not verified by builders: real private sizes on other Macs, clean-up of large real projects.

## 6. Review and fix round

An independent review found no High finding, 3 Medium and 10 Low (`.build/w6-5c-review.md`, not kept).
Ruling E94: the size is a lower bound. Blocks shared only among the run's own copies (baseline,
checkpoint, workspace) count as shared, so the app says "at least". Grouping by clone id was left out.
Fixed in W6-5C-FIX: shutdown cancels and awaits start-time and recover clean-ups (M2); the end of a run no
longer waits for clean-up and measuring (M3); the trim leaves `history-tmp` alone (L1); a stale size is not
stored over a newer one (L2); Delete waits for a clean-up (L3); a folder mode is changed only when needed
(L5); case folding (L7); NULL run ids in the blob query (L8); the walk runs off the shared pool (L9); a
failing clean-up is logged once and stops after 3 tries (L10). Left: L4 (writers may wait behind queued
clean-ups of one project) and L6 (names that are not UTF-8, which APFS does not store). Apply never copies
folder modes from the checkpoint, so M2 and L5 could not reach the project.
