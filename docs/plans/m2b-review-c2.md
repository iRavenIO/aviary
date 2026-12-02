# M2b review C, second pass: the T16 fixes

Read-only review of the uncommitted fixes for findings C-1 to C-17 and the six judgement points,
against ruling T16 (`docs/plans/m2b-plan.md` line 33). Nothing was built, run or tested. Every
entry below was checked in the code. Line numbers are those of the working tree on 2 December 2026.

## Summary

- High: 0. Medium: 1. Low: 4. Note: 7.
- All C findings are fixed as ruled. The C-4 fix brings the one Medium finding (D-1).
- The five doubts: doubt 1 is real (D-2). Doubt 2 is real but fails closed (D-6). Doubt 3 is
  sound: the guard is in force. Doubt 4: notes are bounded and cleaned before the terminal, with
  small gaps (D-9). Doubt 5 holds: a failed restore never leads to a save.

## Findings

### D-1 (Medium): a state the guest cannot restore is kept for ever, and no run saves again

- Where: `daemon/aviaryd/Runs/RunCoordinator.swift:963` (the run is marked before the transfer),
  `:1009` (the mark is removed only after a good restore), `:1026` (a marked run does not save).
  Cause on the save side: `shared/AviaryKit/Sources/AviaryKit/Guest/BulkFrame.swift:281-288` and
  `daemon/aviaryd/Workspace/AgentStateRecords.swift:134-139`. Guest side:
  `guest/linux/internal/run/agentstate.go:166-229` (`createStateFile`).
- What is wrong: C-4 is right for one run. But `state.bin` is not changed after a restore that
  the guest refused. The next run loads the same file, fails the same way and again does not
  save. The agent's state stops being saved for this project until someone deletes the file by
  hand. No command does that: `--no-saved-state` neither restores nor saves.
- Failing case 1 (hostile or raced guest): at save time the guest sends the file `x/y` and then
  the file `x`, both below one persist entry. `BulkReceiver` refuses a record below an earlier
  file, but not a file that is the parent folder of an earlier record. The record checker
  leaves this out on purpose (comment at line 134). The state is stored. At every later restore
  `createStateFile` finds a folder where the file `x` is due and fails the whole restore. So one
  hostile run can switch off state saving for the project for good.
- Failing case 2 (no attack): a new image version has a folder or a link where the saved state
  has a file, or the reverse. Every restore fails, every save is skipped.
- Failing case 3: a state that cannot move within the restore time limit on this Mac fails
  every time.
- Proposed fix: (a) refuse the parent case at save. Without extra memory: at the end frame sort
  the accepted paths as bytes and refuse when a path plus `/` is a prefix of its next neighbour.
  (b) When the guest answers that the restore failed (not when the VM or the channel failed),
  rename `state.bin` to `state.bad` as `load` does for a damaged file, so later runs start from
  "no state yet" and save again. (c) Say in the note what the user can do.

### D-2 (Low): a build that nobody waits for runs on (doubt 1)

- Where: `daemon/aviaryd/Daemon/Service/LiveImageServices.swift:199-204` (`cancel`) and
  `:208-213` (`runLeft`).
- What is wrong: `cancel` answers "kept for a run" but leaves `clientAsked` true. `runLeft`
  cancels only when `clientAsked` is false.
- Failing case: `aviary image build` starts a build. `aviary run` joins it. The user presses
  Ctrl-C in `image build`: refused, exit 130, as ruled. The user then stops the run. The build
  goes on to its end with no client and no run waiting, and holds the build slot.
- Proposed fix: in `cancel`, when the answer is "kept for a run", set `clientAsked = false`. The
  client has left; the last run to leave then cancels the build.

### D-3 (Low): a run can join a build that is already being cancelled

- Where: `daemon/aviaryd/Daemon/Service/LiveImageServices.swift:132-137` (`startOrJoin`).
- What is wrong: after a client's cancel was accepted, the entry stays in the active slot until
  the task ends. A run that asks in that window joins the cancelled build.
- Failing case: Ctrl-C in `image build` with no run waiting, and `aviary run` for the same
  project a moment later. The run fails with "the image build failed" though nothing is wrong.
- Proposed fix: mark the entry as cancelling. A joiner waits for its end and then starts a new
  build.

### D-4 (Low): the count of skipped files is dropped

- Where: `daemon/aviaryd/Runs/RunCoordinator.swift`, `StateSink.read`, the case
  `.end(let files, let bytes, _)`.
- What is wrong: after C-10 the guest skips more files (more than one link, not owned by the
  agent, another file system) and reports the count in the end frame. The daemon ignores it.
  The partial state replaces the earlier one and the user is not told.
- Failing case: the agent hard-links a credentials file inside `~/.claude`. The save skips it.
  The next run starts without it, with no note.
- Proposed fix: carry `skipped` in `Totals` and add a note when it is above 0, for example
  "3 files were not saved (links or files of another owner)."

### D-5 (Low): notes are cut from the wrong end

- Where: `shared/AviaryKit/Sources/AviaryKit/XPC/RunTypes.swift`, `boundedNotes` (keeps the
  first 8), and `RunCoordinator.swift:1146` (append with no bound of its own).
- What is wrong: the save note comes last and is the most useful one. If more than 8 notes
  collect, it is the one that is dropped. Today a run makes about 3 notes, so this does not
  happen yet. `stateNotes` itself has no bound in the coordinator.
- Failing case: a later change that adds a note per skipped file (see D-4) hides "the state was
  not saved".
- Proposed fix: bound at `note(...)`: keep the first 7 and the last one, or add "and N more".

### D-6 (Note): `BulkReceiver` drops invalid persist entries quietly (doubt 2)

- Where: `shared/AviaryKit/Sources/AviaryKit/Guest/BulkFrame.swift:231-233`.
- What is wrong: the receiver uses `PersistEntry.relative` per entry, not `PersistEntry.check`.
  It checks neither length, nesting nor count, and drops a bad entry without a word. This is a
  fourth, looser reader of persist entries; T16 names one check for all.
- Effect: fails closed. A dropped entry means records below it are refused. The coordinator
  passes a list the loader already checked, so it cannot happen today.
- Proposed fix: make the initialiser throwing and call `PersistEntry.check`.

### D-7 (Note): a damaged state that could not be set aside can still be replaced

- Where: `daemon/aviaryd/Workspace/AgentStateStore.swift:229-243` (`setAside`) and
  `RunCoordinator.swift:956-959`.
- What is wrong: `load` returns "damaged" also when `setAside` reports "a newer saved state
  took its place" or that the rename failed. The run then saves and replaces a file that was
  never copied to `state.bad`.
- Failing case: two runs of one project end close together; run B reads a file that run A
  replaces during the read. B treats A's new, good state as replaceable.
- Proposed fix: when the file was not set aside, mark the run as "do not save", as for a failed
  restore.

### D-8 (Note): an invalid definition is treated as a damaged state

- Where: `daemon/aviaryd/Workspace/AgentStateStore.swift:107-120`.
- What is wrong: the checker's initialiser throws inside the same `do` as the record checks. An
  invalid persist list would set a good `state.bin` aside as `state.bad`.
- Effect: not reachable while the loader refuses such a definition (C-3). It is a trap for a
  later change.
- Proposed fix: build the checker before the `do` and return an error, not "damaged".

### D-9 (Note): where notes are cleaned, and what is not removed (doubt 4)

- Where: `cli/aviary/Run/RunCommand.swift:119-123` and `:160`, `cli/aviary/Run/SafeText.swift:18-39`,
  `RunCoordinator.swift:223-227` and `:1145-1147`, `AgentStateRecords.swift:170-176`.
- Verified: notes are bounded (8 notes of 512 bytes, on init, decode and set). `aviary run` and
  `aviary attach` share `RunCommand.attach`, which prints each note through `SafeText.clean`
  with no line breaks kept. Escape sequences, C0, C1, DEL and the bidi embeddings and isolates
  are removed. A guest cannot move the cursor or forge a line of the CLI.
- Gaps: (1) `SafeText.clean` keeps U+200E, U+200F, U+061C, U+2028, U+2029 and U+FEFF, which
  `TerminalFilter.cleanTitle` (line 427) removes. (2) The daemon log line and
  `resultLine(for:)` (for the preview) get the note as it is; `shown()` only replaces the
  general category "control", so bidi overrides in a guest's path reach the log and the
  preview. `resultLine(for:)` has no caller outside tests yet.
- Proposed fix: one cleaning function in AviaryKit, used by `SafeText`, `cleanTitle`, `shown()`
  and `note(...)`, so the text is clean when it is stored.

### D-10 (Note): the ready watchdog can still fire late

- Where: `daemon/aviaryd/Runs/RunCoordinator.swift:1113-1126`.
- What is wrong: C-13 is fixed with a check of `Task.isCancelled` after the sleep. The check
  and the post are two steps. A cancel between them lets a stale "ready timeout" reach a later
  wait.
- Effect: a window of microseconds. A run could fail with a timeout it did not have.
- Proposed fix: give each wait a number and let the receiver drop a timeout with an old number.

### D-11 (Note): the stat-then-unlink of the sweep (doubt 3)

- Where: `daemon/aviaryd/Workspace/AgentStateStore.swift:144-167` and `:173-201`.
- Verified: every folder is opened with `openat` and `O_DIRECTORY | O_NOFOLLOW`. Each name is
  checked with `fstatat(AT_SYMLINK_NOFOLLOW)`, must be a regular file older than 600 seconds,
  and is removed with `unlinkat` on the folder's descriptor. A symbolic link is never followed
  and nothing outside the opened folder can be removed.
- What is left: the name can be swapped between the stat and the unlink. `unlinkat` then
  removes the link or the new file in the same folder, never its target. Only a process with
  the user's rights can do that. No change needed; recorded so nobody reopens it.

### D-12 (Note): notes are not printed for a stopped or detached session

- Where: `cli/aviary/Run/RunCommand.swift:144-152`.
- What is wrong: the "stopped after" and "detached after" paths return before the notes. For a
  detached run that is right. For a run the user stopped from the terminal, a note about the
  restore of that run is never shown; it is in the daemon log only.
- Proposed fix: for "stopped", ask for the run once and print its notes before the line.

## The C findings

- C-1: fixed as ruled (see D-2 and D-3 for what the fix left open).
- C-2: fixed as ruled.
- C-3: fixed as ruled (the receiver is a looser fourth reader, D-6).
- C-4: fixed as ruled (brings D-1).
- C-5: fixed as ruled.
- C-6: fixed as ruled.
- C-7: fixed as ruled.
- C-8: fixed as ruled.
- C-9: fixed as ruled (`ImageClient.readsOn`, `cli/aviary/ImageCommand.swift:110`).
- C-10: fixed as ruled (the skipped count is not shown, D-4).
- C-11: fixed as ruled.
- C-12: fixed as ruled (D-11).
- C-13: fixed as ruled (D-10).
- C-14: fixed as ruled.
- C-15: fixed as ruled (no change was ruled; none was made).
- C-16: fixed as ruled (D-9, D-12).
- C-17: fixed as ruled (no change was ruled; none was made).
- Point 1: fixed as ruled. Point 2: no change, as ruled. Point 3: as ruled, the limit is in
  `docs/owner-test-plan.md:396`. Point 4: fixed as ruled, `run` and `attach` share the code.
  Point 5: no change, as ruled. Point 6: fixed as ruled (30 seconds, `ConnectRace`).

## Not checked

- Nothing was built or run, so no test result stands behind any line above.
- The Go and Swift fixtures in `tests/fixtures/vsock` were not compared record by record.
- Whether a run the user stopped saves its state was not traced (it bears on D-12).
