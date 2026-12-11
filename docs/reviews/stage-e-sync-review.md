# Stage E review: Mac changes brought into the workspace

Scope: the uncommitted E3 and E4 code (`MacSyncWriter.swift`, the `MacCopyWatcher.swift` diff,
the `Runs` and `EventTypes.swift` diffs and their tests), read against section 9 of
`docs/plans/next-version-plan.md` and the committed `SafeFS` and `MacCopy` code.

Result: no blocker, 2 should-fix, 4 nits. The tests `MacSyncWriterTests`, `MacCopySyncTests`
and `MacSyncPlanTests` pass (43 tests).

## What holds

- No path string is opened. Every side goes through `ProjectRoot` (`openat`, `O_NOFOLLOW`, one
  part at a time, another volume refused), so a link or a link in a parent on any side is
  refused, and `.git` is refused by the planner, the watcher and the writer.
- A FIFO or device is skipped by the planner (`isSpecial`) and refused again by the writer
  (`entry` then `openRegular` with `O_NONBLOCK`). A hard-linked target is refused by
  `atomicWrite` and `unlinkFile` (`st_nlink == 1`).
- The race between the plan and the write is closed for content: `bringIn` checks the
  workspace against the baseline hash, `atomicWrite`/`unlinkFile` check it again by
  descriptor (`expected`), and `finishSwap` checks the old file once more after the swap.
- The baseline only ever takes the bytes read once from the Mac (`readMac`), never the
  workspace's bytes, so the agent cannot put its own content into the baseline. `adopt`
  needs the workspace to equal those bytes and mode. I found no way for the agent to hide
  one of its changes from review.
- The 64 MiB bound is enforced on the size at open and again while reading; one file at a
  time is held in memory (at most 64 MiB). `sameContent` streams in 64 KiB blocks.
- After `stop()` no pass writes: `stop` sets the flag, then waits on the queue; the planner
  gets `active: !halted`. `stopMacCopyWatch` runs at the start of the run's end
  (`RunCoordinator.swift:1556`), before the VM stops and before the final checkpoint.
- The conflict paths in the notice are the Mac folder path plus the relative path, the same
  kind of path the notice's `paths` already carried. Nothing new leaves the Mac.

## Should-fix

### S1. An Undo of a live apply can wipe the agent's file in the workspace

- Where: `daemon/aviaryd/Changes/Service/ChangeServiceWrites.swift:133-141` (Undo writes the
  project, records, and only then calls `syncBaseFromProject`), against
  `daemon/aviaryd/Changes/MacCopy/MacCopyWatcher.swift:489-490` (the pass runs `bringIn`).
- Failure: the agent wrote X to `F`; the person live-applied it, so Mac, baseline and
  workspace all hold X. The person presses Undo. `ApplyEngine.undo` puts the old content O
  back on the Mac. FSEvents reports `F`; 0.5 s later a pass sees Mac O, baseline X,
  workspace X. The workspace equals the baseline, so the step is `bringIn`: the workspace and
  the baseline both take O. The agent's X is gone from the workspace, while amendment C68
  says an Undo offers the agent's version again. The window is the Undo's write plus its
  database record, so a larger Undo loses more files. The same holds for the Finish of an
  interrupted live apply (`ChangeServiceWrites.swift:208`).
- The sync also writes the baseline without the live gate (`liveApplying`, `liveBusy`) that
  the comment at line 116 relies on ("no listing of the live set may run meanwhile").
- Fix: give the run one lock (or a "paused" flag) that the change service holds from the
  first project write of an apply, Undo or Finish until its baseline move ends, and make the
  watcher treat a path as `skip` (kept listed, re-evaluated later) while it is held. A
  simpler alternative: the watcher skips any path in the rows file of an apply still in
  progress for this run.
- Test: Undo of a live apply with the watcher running and a pass forced between the project
  write and `syncBaseFromProject`; the workspace must still hold X.

### S2. On a large project every 2 s pass becomes a full walk, and some files never sync

- Where: `MacCopyWatcher.swift:383-385` (sync passes every `syncInterval`), `:400` (with
  `overflow` set, any event forces `rescanAll`), `:409-415`, `:568`
  (`overflow = ... || budget <= 0`), `:77` (`maxWalkEntries = 200_000`).
- Failure 1 (cost): a project with more than 200,000 walked entries, or more than
  `maxTracked` (10,000) differing paths, sets `overflow` for good. From then on, any save on
  the Mac makes the next pass (every 2 s) walk up to 200,000 entries with two `fstatat` each,
  and re-run `sync` (up to three content compares of up to 64 MiB) for every differing path,
  conflicts included. Before stage E this happened at most every 60 s (`interval`); now it
  can be 30 times as often, on the daemon's serial queue.
- Failure 2 (correctness): the walk visits names in sorted order and stops at the budget,
  and in overflow mode the event paths are dropped (`pending = []`) instead of evaluated. A
  file past the budget is never synced, even when the person edits exactly that file. The
  person expects it in the VM and nothing says it is not.
- Fix: in a syncing watcher, keep evaluating event paths one by one even in overflow (sync
  the event's path, count with a walk at most every `interval`), and cache conflicts by
  (size, mtime) of the three sides so an unchanged conflict is not compared again each pass.

## Nits

### N1. The writer's roots carry no forbidden folders

- Where: `MacCopyWatcher.swift:241-242` (`forbidden: []`).
- The apply and `syncBaseFromProject` pass the run's forbidden identities to `ProjectRoot`.
  The share check at run start keeps `~/.aviary` and the data folder out of the project, but
  if one is moved into the project during the run, the sync would read it and copy its files
  into the VM. Fix: pass the same `forbidden` list as the change service.

### N2. A mode change the agent makes during the write is lost

- Where: `MacSyncWriter.swift:71-78`; `AtomicWrite.swift:139` compares the hash only.
- `sameAsBase` checks mode and content, but the recheck in `atomicWrite` checks content only.
  A `chmod +x` by the agent between the two is overwritten with the Mac's mode, with no
  conflict. Nothing unreviewed is applied (workspace and baseline end equal), but the agent's
  change is dropped. Fix: re-check the mode on the descriptor in `checkAndPreserve` when an
  expected mode is given, or accept and document it.

### N3. A failed baseline write is repaired only on the next event for that path

- Where: `MacSyncWriter.swift:85`, `MacCopyWatcher.swift:490-492` (`try?`) and `:506-508`.
- When the workspace write succeeds and the baseline write fails, the path stays in
  `changed` but is evaluated again only when FSEvents reports it again or a scan covers it.
  Until then the live set and the final change set list the Mac's own edit as an agent
  change (workspace M, baseline O). The writer test proves `adopt` repairs it, not that a
  pass reaches it. Fix: keep a small retry set that every pass re-evaluates.

### N4. Build-output folder names are never synced and not listed

- Where: `MacCopyWatcher.swift:103-106` and `:373`.
- `build`, `dist`, `target`, `.build`, `.next`, `__pycache__` and `DerivedData` are copied
  into the workspace at start but are dropped by `isIgnored` before planning, so an edit
  there on the Mac never reaches the VM and is not counted. Section 9 names only `.git`,
  VM-local names and excluded paths. Fix: for a syncing folder use only those three, or
  record the wider list as a decision in the plan.

## Fixed

Tests: `MacCopySyncTests`, `MacSyncWriterTests`, `MacSyncGateServiceTests` (new). Each new test
was run against the code with its fix taken out and failed (logs
`.build/test-logs/efix-mut-*.log`).

- S1: a new `MacSyncGate` (`Changes/MacCopy/MacSyncGate.swift`), owned by `ChangeService`
  (`macSyncGate`) and given to every watcher (`LiveMacCopyWatchers`, wired in
  `LiveServeServices.swift`). An apply, a live apply, an Undo and a Finish hold it from before
  the engine's first project write until the base move ends. The watcher takes a ticket before
  it reads the three sides of a path and writes only when the gate is open and no hold began
  since the ticket; a hold waits for a sync write in progress. A path refused this way is kept
  for the next pass. After an Undo the next pass finds Mac and baseline equal, so the agent's
  file stays in the workspace. Test: `anUndoOfALiveApplyKeepsTheAgentsFileInTheWorkspace`
  forces a pass before every SafeFS call of a real live Undo.
- S2: a syncing watcher walks every folder at most once per `interval` (60 s), also with the
  tracked set full or after a lost event at a root; meanwhile each pass looks only at the
  event paths, the paths of folder events and the paths left for a retry. In overflow the event
  paths are no longer dropped. A walk cut at its entry limit sets the new `incomplete` field of
  `MacCopyChange` (attrs `incomplete: true`, absent when false). Not done: the conflict cache by
  size and time (an unchanged conflict is compared again at each walk, every 60 s as before
  stage E); showing `incomplete` in the app and the CLI (E6 owns those files).
- N1: the writer's roots carry the change service's forbidden folders.
- N2: the workspace write checks the old file's mode on its descriptor (`preserve`); a change
  is a conflict. A `chmod` after that check and before the rename is still not seen.
- N3: a failed write is tried again at the next passes, at most `maxRetries` (3) times; then it
  waits for an event or the next walk.
- N4: left as is. A test shows a build-output path is neither brought in nor listed as a
  conflict or a change.
