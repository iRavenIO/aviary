# M2b wave C review: image methods, build queue and saved agent state

Scope: tasks 12, 13, 15, 16 and 17 as uncommitted in the working tree, read against rulings T14
and T15 and amendment C7. Read only: nothing was built, run or booted. Every finding was read in
the code. Where a step was not traced to its end, the finding says "uncertain".

Result: no High finding. 4 Medium, 7 Low, 6 Note.

Sound, as read:

- Guest restore opens each path part with `openat` and `O_NOFOLLOW`, refuses `..`, creates files
  with `O_EXCL`, and never follows a link.
- Set-id and sticky bits are refused on both sides (mode must fit in `0o777`).
- Frame sizes and the file, byte and path limits are checked before memory is taken or bytes
  are read.
- The Mac never unpacks `state.bin`. It opens each folder part with `O_NOFOLLOW`, writes a temp
  file with `O_EXCL` and mode 0600, syncs and renames. A damaged file becomes `state.bad`.
- `--no-saved-state` sends an empty `persist`, does not restore and does not save.
- `readBuildLog` bounds the offset (0 to 2^40) and the size (64 KiB). The file is found from the
  build's row, never from a client path. The build id must have the daemon's form.
- The agent id reaches a path only after `[a-z0-9][a-z0-9-]*` matched
  (`daemon/aviaryd/Images/BaseImages.swift:609`).

## Findings

### C-1. A client's cancel ends a build that a run waits for, and the run fails

- Severity: Medium
- Where: `daemon/aviaryd/Daemon/Service/LiveImageServices.swift:135` (`cancel`), `:267-274`
  (`buildForRun`)
- What is wrong: the registry remembers that a client asked for a build, so a stopping run
  leaves it alone. It does not remember the other direction. `cancel` stops the build's task
  with no look at who else waits. A run that joined the build then gets the outcome `cancelled`
  and fails with `imageBuildFailed`.
- Failing case: `aviary image build` runs in one terminal. In a second terminal `aviary run
  --wait-image` joins the build. Ctrl-C in the first terminal cancels the build; the run fails
  with "The image build did not finish". The same happens to a second `aviary image build`
  that joined: one client's Ctrl-C ends the build the other still follows.
- Fix: count the waiters of each active build (runs and clients). On `cancelBuild`, when a run
  waits, do not cancel the task: answer with the build's summary and let the CLI print "the
  build goes on for a run". Or, in `buildForRun`, start the build once more when the outcome is
  `cancelled` and the run itself was not stopped.

### C-2. A `persist` entry that names a file makes every save fail

- Severity: Medium
- Where: `daemon/aviaryd/Workspace/AgentStateRecords.swift:147`
- What is wrong: the guest sends a record whose path equals the entry when the entry is a
  regular file (`guest/linux/internal/run/agentstate.go:339-414`; `BelowPersist` in
  `guest/linux/internal/proto/bulk.go:154-161` allows it). The Swift `BulkReceiver` accepts it
  too (`PersistEntry.isAtOrBelow`). The store's checker asks for `bytes.count > prefix.count`
  with prefix = entry + "/", so it refuses the record as not below any entry.
- Failing case: an agent definition with `"persist": ["~/.claude.json"]`. Every run ends with
  the warning that the state was not saved, and nothing is ever restored. The Go comment in
  `proto/run.go` says "folders and files", so file entries are meant to work.
- Fix: in the checker accept a path that equals an entry, with the same whole-part comparison
  as `PersistEntry.isAtOrBelow`. Add a test with a file entry through guest, receiver and store.

### C-3. Three `persist` checks that do not agree

- Severity: Medium
- Where: `daemon/aviaryd/Images/AgentDefinition.swift:166-205` (`persist`), against
  `shared/AviaryKit/Sources/AviaryKit/Guest/ControlMessage.swift:1636-1658` (`WireCheck.persist`)
  and `guest/linux/internal/proto/bulk.go:115-139` (`ValidatePersist`)
- What is wrong: the definition loader accepts entries of up to 1,024 bytes, entries with
  control characters, and an entry below another (`~/a` and `~/a/b`). The wire check and the
  guest refuse all three (512 bytes, no control characters, no nesting). `AgentStateRecords`
  `relativeEntries` has a fourth, looser version.
- Failing case: a definition with `"persist": ["~/.config", "~/.config/claude"]` loads without
  complaint. Each run then fails when `configureRun` is encoded. Uncertain: the exact error the
  user sees was not traced through the coordinator; the refusal in `WireCheck.persist` is certain.
- Fix: one function in AviaryKit (`PersistEntry.check`) used by the definition loader, the wire
  check and the store. Refuse the definition at load, with the entry named.

### C-4. A run whose restore failed still saves, and replaces the good state

- Severity: Medium
- Where: `daemon/aviaryd/Runs/RunCoordinator.swift:988-1004` (`saveState`), `:918` (`restoreState`)
- What is wrong: `saveState` does not look at how the restore went. When the restore timed out,
  was refused, or broke half way, the guest home is empty or half filled. The save at the end
  of that run then replaces `state.bin` with that state.
- Failing case: a saved state of 200 MiB. The restore misses the 60 seconds once (see C-5). The
  agent starts with no login. The user exits. The save succeeds and the stored login is gone
  for good.
- Fix: keep a flag on the session when a restore was tried and did not end with
  `stateRestored`. In `saveState` skip the save for that run and note "the earlier state was
  kept". A damaged file (already moved to `state.bad`) and "no state yet" still save.

### C-5. A large state cannot move in 60 seconds at the shared rate limit

- Severity: Low
- Where: `daemon/aviaryd/Telemetry/GuestChannels.swift:936-944` (`throttle`), with
  `timings.stateTransfer` in `RunCoordinator.swift:1072-1083`
- What is wrong: the bulk channel shares the limiter of 8 MiB/s with a 16 MiB burst. 256 MiB
  needs about 30 seconds on the limiter alone, before hashing, disk and guest work, and the
  terminal draws on the same limiter.
- Failing case: a state near the 256 MiB limit on a busy Mac. Save or restore passes 60 seconds
  and fails with a warning each time. With C-4 this loses the state.
- Fix: give the bulk channel its own limiter or none (its size is bounded already), and add a
  test that moves 256 MiB inside the limit.

### C-6. File reads and writes of up to 256 MiB run on the actor and the shared pool

- Severity: Low
- Where: `daemon/aviaryd/Runs/RunCoordinator.swift:924` (`store.load`, on the actor), and the
  reader task of `saveState` (`save.file`, `save.bytes`, `save.finish` with `fsync`)
- What is wrong: `load` reads and hashes the whole file inside the `RunCoordinator` actor. While
  it runs, no other call on that actor is served (stop, pause, attach, for every run). The save
  writes and syncs on a pool thread.
- Failing case: two runs start together with large states on a slow disk. `aviary stop` for a
  third run waits until both loads end.
- Fix: run `load` and the save's writes on a queue of their own, as the Telemetry waits were
  moved, and await the result.

### C-7. A build that is still starting is missed by the end of `serve`, and by an early cancel

- Severity: Low
- Where: `daemon/aviaryd/Daemon/Service/LiveImageServices.swift:148-152` (`cancelAll`),
  `:95-97` and `:109-119` (`startOrJoin`)
- What is wrong: `cancelAll` walks `builds` only. A slot in `.starting` has no entry there, so
  its launch goes on and the build starts after `close()` returned. Also, a caller that joined
  a starting build can get its id back before the first caller has put it in `builds`; a
  `cancelBuild` in that gap finds nothing to cancel and answers "running".
- Failing case: a run needs an image and `serve` stops while `golden.resolve` runs. The build
  starts against a database that is about to close. The restart sweep (Q15) cleans up, so the
  harm is a wasted start. Uncertain: the stop order of runs and builds in `serve` may make this
  rarer than it reads.
- Fix: keep a `closed` flag in the registry that `startOrJoin` checks before and after the
  launch; in `cancelAll` also await the `.starting` tasks and cancel what they launched. Register
  the build in `builds` inside the launch task's continuation before any joiner is resumed.

### C-8. `close()` can wait 30 seconds for each build in turn

- Severity: Low
- Where: `daemon/aviaryd/Daemon/Service/LiveImageServices.swift:319-322`
- What is wrong: the loop waits up to `closeWait` for one task, then up to `closeWait` for the
  next. The comment promises 30 seconds in all.
- Failing case: one running build that is slow to stop and one more that hangs: `serve` takes
  60 seconds to end. Queued builds end fast, so more than two slow ones is unlikely.
- Fix: one deadline for the whole loop.

### C-9. Reading a long log moves at 64 KiB a second

- Severity: Low
- Where: `cli/aviary/ImageBuildCommand.swift:83-90`, with `wholeLines` in
  `LiveImageServices.swift:402` and `:426`
- What is wrong: the client reads on without a pause only when a chunk has the full 64 KiB.
  The daemon cuts every chunk back to the last line feed, so a chunk is almost never full and
  the client sleeps a second after each.
- Failing case: `aviary image logs` on a stored log of 32 MiB (the log limit) takes about eight
  minutes.
- Fix: read on at once while `nextOffset` moved and the chunk is larger than, say, half the
  limit; or add `more: Bool` to `BuildLogChunk`.

### C-10. The guest saves any regular file below a persist entry, as root, with no owner or link check

- Severity: Low
- Where: `guest/linux/internal/run/agentstate.go:339-414` (`entry`, `folder`), `:467-502`
  (`openStateFile`)
- What is wrong: the scan does not check `st.Nlink`, the owner or `st.Dev`. A hard link below a
  persist folder to a file only root may read would be saved, and restored later as a file the
  agent owns. A mount below a persist entry is walked as well.
- Failing case: uncertain. It needs `fs.protected_hardlinks` off in the guest image or a file
  system the agent can mount. The data stays inside the user's own disposable VM and its own
  state file, so the gain is small.
- Fix: skip (count as skipped) files with `Nlink > 1`, files not owned by the agent uid, and
  entries whose `st.Dev` differs from the home's.

### C-11. The guest scan has no depth limit and reads whole folders at once

- Severity: Low
- Where: `guest/linux/internal/run/agentstate.go:339-414` (`Readdirnames(-1)`, one descriptor
  per level)
- What is wrong: a folder tree thousands of levels deep uses a descriptor and a stack frame
  per level, and a folder with millions of names is read into memory before the 20,000 file
  limit counts anything.
- Failing case: an agent (or code it ran) makes such a tree below `~/.claude`. The guest runs
  out of descriptors or memory; the save fails with a warning. The Mac is not touched, and the
  agent only harms its own save.
- Fix: stop at a depth that 1,024 path bytes allow anyway (512 parts), and read names in
  batches, ending when the file limit is passed.

### C-12. Leftover temp files of a crashed save stay until the same agent runs again

- Severity: Note
- Where: `daemon/aviaryd/Workspace/AgentStateStore.swift:144-167` (`removeLeftovers`)
- What is wrong: `state.bin.tmp-*` files, up to 256 MiB each, are removed only on a later load
  or save of the same project and agent, and only when older than 600 seconds.
- Failing case: the daemon is killed during saves in ten projects that are not used again:
  up to 2.5 GiB stay on disk.
- Fix: sweep all `agent-state` folders once when `serve` starts.

### C-13. The watchdog can still fire after its transfer ended

- Severity: Note
- Where: `daemon/aviaryd/Runs/RunCoordinator.swift:1072-1083`
- What is wrong: a cancel that comes after the sleep returned does not stop `closeBulk()` and
  the `.readyTimeout` post. `supervise` ignores the event. A late `closeBulk()` could close the
  next transfer only if a restore ended in the same instant a save began, which the run's order
  rules out.
- Fix: check `Task.isCancelled` after the sleep, before `closeBulk()`.

### C-14. `collectState` is allowed in a short window before the agent has a process group

- Severity: Note
- Where: `guest/linux/internal/run/agentstate.go:46-58` (`stateConf`), with
  `guest/linux/internal/run/run.go:215` and `:339`
- What is wrong: the state is `stateRunning` from line 215, the group id is set at 339, and the
  check reads "ended or no group". Only the host sends `collectState`, and the host is trusted.
- Fix: test the state alone.

### C-15. A restore replaces an existing home file below a persist entry

- Severity: Note
- Where: `guest/linux/internal/run/agentstate.go:163-226` (unlink, then create)
- What is wrong: no effect today, because `configureRun` sends `homeFiles: []`. When home files
  come back, one that sits below a persist entry would be replaced by the saved copy.
- Fix: decide the order in the plan when `homeFiles` is used again, and test it.

### C-16. Save notes are not in the daemon log

- Severity: Note
- Where: `daemon/aviaryd/Runs/RunCoordinator.swift:1099` (`note`)
- What is wrong: a failed save is written to `stateNotes` and the progress sink only. See
  judgement 4.
- Fix: also log it, and add the notes to the run's summary.

### C-17. `cancelBuild`, `listBuilds`, `readBuildLog` and `imageStatus` answer while the daemon stops

- Severity: Note
- Where: `daemon/aviaryd/Daemon/Service/DaemonAPI.swift` (only lines 160, 243 and 252 test
  `isStopping`)
- What is wrong: nothing harmful was found. They only read, or cancel. A read after the
  database closed gives an `internal` error, not a crash, as far as read. Uncertain: the
  database's behaviour after close was not read.
- Fix: none needed; answer `daemonStopping` if a clean message is wanted.

## The six open points

1. **`buildImage` and "nothing to build".** The error does not fit. `invalidState` exits
   non-zero in the CLI (`cli/aviary/AviaryCLI.swift:26`), and the same code means other things,
   so the CLI cannot tell it apart without matching text. Smallest safe way: a reply case. Make
   `BuildStartReply.build` optional and add `nothingBuilt: String?`
   (`LiveImageServices.swift:473-476` returns it in place of the throw). The CLI prints the
   sentence, cleaned with `SafeText`, and exits 0. Both ends ship together and the change is
   additive, so the protocol version can stay 1. `buildBase` never gives this case today.

2. **Restored modes.** Files get the recorded permission bits OR 0600, folders 0700. That is
   T15 as written. Set-id and sticky bits cannot arrive (refused on both sides), and the owner
   is always `agent`. Acceptable. One effect to know: a file the agent had made read-only for
   itself (0400) comes back 0600.

3. **`aviary image list` shows only the current line.** Acceptable for this wave, since
   `listImages` is older work and no method gives all versions. The code comment says "Spec is
   silent", but the command's own help says "list image versions". Uncertain: the spec text of
   14.2 was not read. If it asks for every version, this needs an amendment and a line in
   `docs/owner-test-plan.md`, under the rule that a spec decision is not changed silently.

4. **Can the `aviary run` user see a save warning?** Only in one case: the terminal that
   started the run, while it still waits for the final state. Its progress sink stays open
   until `finalRun` returns, and the closure prints to stderr. Uncertain: that the note always
   arrives before the last `getRun` answer; no test pins the order. Not seen by: a terminal
   that attached later, a terminal that was cut or detached, `aviary ps`, and the daemon log.
   The result line the user reads is built in the CLI (`RunText.resultLine`) and never carries
   the daemon's notes. Suggest: put the notes in `RunSummary` so `getRun` returns them and the
   CLI prints them before the result line, and log them (C-16).

5. **Guest bytes on the bulk channel before `collectState`.** Acceptable. Early bytes wait in
   the socket buffer, which is bounded, and every byte still goes through the frame decoder and
   `BulkReceiver` with all limits. Refusing them would add no protection. During a restore the
   Mac only writes, so guest bytes are never read as records there.

6. **A wait that can block forever in `GuestChannels.swift`.** None found on the shared pool.
   Blocking reads and writes run on the connections' own queues and end when the descriptor is
   shut down. Waits that depend on another party:
   - `waitForHello` (lines 595-609): no limit by design (B18); the run's own ready timeout ends it.
   - `openBulk` retry loop (658-670): ends on `closeBulk` from the watchdog or a cancel.
   - `VirtioSocketConnector.connect` (162-188): the continuation does not react to a cancel. If
     the framework never calls back, the caller hangs and the watchdog cannot free it.
     Uncertain: this needs the framework to drop a callback. It is the one place a limit is
     worth adding (race the connect against the watchdog and drop the late answer).
   - `readBulk` after the end frame: waits for the guest to close; the watchdog ends it.
   - `StateFeed` semaphore wait in `RunCoordinator`: on a GCD thread, ended by `stop()`.
