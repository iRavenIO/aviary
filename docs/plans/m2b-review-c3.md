# M2b review C, third pass: the T17 fixes and the `ending` field

Read-only review of the uncommitted work. Nothing was built or run. The guest is treated as
hostile. Paths are relative to the repository root.

## Summary

- 1 Medium, 6 Low, 4 Note. No High.
- The Medium finding (E-1): a good state can be set aside when the host's own transfer failed
  or ran out of time, which ruling T17 says must not happen.
- The path order of `BulkPathOrder` is right for every byte value. No pair of a file `x` and a
  record `x/...` passes, and no valid state is refused (see "Checked and found right").
- A hostile guest gains no new power from the set-aside: it can already replace the state at
  save, and both need only the guest's own cooperation.

## Findings

### E-1 (Medium): a good state is set aside after a failure of the host's own transfer

- Where: `daemon/aviaryd/Runs/RunCoordinator.swift:1015-1030`, with the watchdog at
  `:1161-1167` and the guest at `guest/linux/internal/agent/agent.go:557-560`.
- What is wrong: the guest answers `restoreFailed` for every error of its transfer, also when
  the stream from the host ended early. The coordinator sets the state aside whenever
  `problem == nil` and the answer is `restoreFailed`. It does not look at `written`, the result
  of the host's writer, which `endTransfer` has already returned at line 1015. Ruling T17 says a
  failure of the channel does not set the state aside.
- Failing case 1: `writeBulk` throws in the middle (the vsock connection breaks). The guest sees
  the end of the stream, answers `restoreFailed` on the control channel, and the good
  `state.bin` becomes `state.bad`.
- Failing case 2: the feeding thread fails to read `state.bin` (`pread` error). `StateFeed`
  sends `abort` (line 1299). The guest answers `restoreFailed`. Same result.
- Failing case 3: the watchdog closes the bulk channel first and posts `.readyTimeout` after
  (lines 1165-1166). The guest's `restoreFailed`, caused by that close, can reach the inbox
  before `.readyTimeout`. The time limit then counts as a guest failure.
- Effect: the run does not save, the next run starts without a state and saves a new one, and
  the good state survives only as `state.bad` until the next set-aside replaces it.
- Proposed fix: set the state aside only when `written == nil` (the writer sent everything,
  the end frame included) and no time limit fired. In the watchdog, post `.readyTimeout` before
  `closeBulk()`, or record the timeout in a flag the coordinator reads before it trusts the
  answer. Add tests for the three cases.

### E-2 (Low): the check and the rename of the set-aside are two steps

- Where: `daemon/aviaryd/Workspace/AgentStateStore.swift:142-146` (and the same pattern at
  `:265-271`).
- What is wrong: `fstatat` checks that `state.bin` is still the loaded file, then `renameat`
  moves whatever has that name. `StateIO.queue` is concurrent, so the save of another run of
  the same project and agent can rename its new file in between.
- Failing case: run A's restore fails while run B finishes its save. B's rename lands between
  A's `fstatat` and `renameat`. B's new, good state becomes `state.bad` and no `state.bin` is
  left.
- Also: the snapshot's descriptor is closed before the set-aside runs (line 1282 of
  `RunCoordinator.swift`), so the identity check rests on inode numbers not being reused. That
  holds on APFS. It may not hold when `storage.root` is on another file system.
- Proposed fix: take an exclusive `flock` on the folder descriptor around the save's final
  rename and around the check plus rename of both set-aside functions. Or run these three
  steps on one serial queue.

### E-3 (Low): the CLI's wait is bounded by attempts, not by time

- Where: `cli/aviary/Run/RunCommand.swift:216-234`, `:246`, `cli/aviary/Run/RunSupport.swift:14`.
- What is wrong: `finalRun` allows 375 attempts. Each attempt is one `getRun` of up to
  `stateTimeout` (5 seconds) plus a sleep of 200 ms. The comment promises 75 seconds. The worst
  case is 375 x 5.2 seconds, about 32 minutes. The loop does end.
- Failing case: a daemon that answers each `getRun` in 2 seconds while the run is ending keeps
  the CLI waiting for more than 13 minutes.
- Proposed fix: compute a deadline from `services.clock()` at the start and leave the loop when
  it has passed, whatever the attempt count.

### E-4 (Low): after the wait runs out, the CLI says the run goes on

- Where: `cli/aviary/Run/RunCommand.swift:178-183`.
- What is wrong: when the wait ends with the run still Running or Paused and `ending` true,
  the switch falls to the case for a live run. It prints "this terminal was disconnected ...;
  the run goes on" and exits 74. The run is being stopped, so the text is false. This is the
  case the `ending` field was added for.
- Failing case: a Stop whose VM stop and workspace move take longer than the wait.
- Proposed fix: add a case before it, `.daemonGone where waited && (state == .running ||
  state == .paused)`, with a text such as "the run is still ending" and a status the owner
  rules on.

### E-5 (Low): a cut terminal that asks late gets "the daemon went away" for a finished run

- Where: `cli/aviary/Run/RunCommand.swift:163-187`.
- What is wrong: the cases for Completed and Failed need `waited`, and `waited` is true only
  when one reply showed the run live and ending. When the first `getRun` already shows the
  final state, `wasEnding` is false. A Completed or Failed run then reaches
  `.daemonGone where state != .interrupted`, prints "the Aviary daemon went away ...; the run
  was interrupted" and exits 75. An Interrupted run is handled right in both orders, so the
  result depends on timing.
- Failing case: the exit frame is not delivered, the relay closes at the start of `finish`, and
  the CLI's first `getRun` arrives after the record became Completed (a slow or suspended CLI).
- Proposed fix: drop `waited` from the two cases. A daemon that answers with a final state did
  not go away.

### E-6 (Low): the wait for a build that is being cancelled cannot be cancelled

- Where: `daemon/aviaryd/Daemon/Service/LiveImageServices.swift:145-153`.
- What is wrong: `await active.build.task.value` does not end when the waiting task is
  cancelled. `Task.isCancelled` is read only after the build ended. Before T17 a run joined at
  once and then waited in `LiveImageBuilds.wait`, which a cancel does end.
- Failing case: a Queued run asks for its image while the line's build is being cancelled. The
  user stops the run. The Stop returns only when the cancelled build has ended (its VM gets 10
  seconds to power off). If that build's task never ends, the run, its Stop and every later
  `buildImage` call for the line wait for ever. Nothing in the registry bounds it; only
  `closeAll` at the end of `serve` does not depend on it.
- Proposed fix: wait with the cancel-aware pattern of `LiveImageBuilds.wait` (a continuation
  resumed by the build's end or by the cancel handler), and throw `waitEnded` on cancel.

### E-7 (Low): a cancel can take away the count of another client

- Where: `daemon/aviaryd/Daemon/Service/LiveImageServices.swift:221-232`.
- What is wrong: `cancel` does not know which client calls. Every refused cancel lowers
  `clientsWaiting` by one. The comment says a cancel by a client that never asked changes
  nothing. That is true only when the count is already zero.
- Failing case: clients A and B asked for the build (count 2) and run R waits. A sends
  `cancelBuild` twice, or a third XPC client that never asked sends one. The count is 0 while B
  still follows. R stops, `runLeft` finds no waiter and cancels the build under B.
- Limit of the harm: with no run waiting, any client's cancel already stops the build for all
  clients, so this only delays that effect.
- Proposed fix: count clients by connection (a set of connection ids in `Active`), or correct
  the comment and accept it in a ruling.

### E-8 (Note): cost of the path checks at the limits

- Where: `shared/AviaryKit/Sources/AviaryKit/Guest/BulkFrame.swift:284-288` and `:345-369`.
- Memory is fine: each path set holds at most 20,000 x 1,024 bytes, about 20 MB, and the sort
  adds 20,000 references. A save holds two sets (`BulkReceiver` and the checker), about 41 MB.
- The sort makes about 300,000 comparisons of up to 1,024 bytes through a `zip` iterator, per
  call. It runs twice per save and twice per restore. In `BulkReceiver` it runs inside the
  `GuestChannels` actor, where the watchdog cannot interrupt it.
- The older loop at lines 284-288 costs more: for a path of 512 one-letter parts it copies and
  hashes 511 prefixes, about 262 KB. For 20,000 such paths that is about 5 GB of hashing and
  10 million allocations on the `GuestChannels` actor. These are estimates, not measurements.
  The end check of T17 now finds the same pairs in both orders, so the loop is only an early
  refusal.
- Proposed fix: drop the per-file loop, or keep it and accept the cost in a ruling. Compare
  with `withUnsafeBufferPointer` in `precedes` if a measurement shows the sort is slow.

### E-9 (Note): an older `state.bad` is replaced without a word

- Where: `daemon/aviaryd/Workspace/AgentStateStore.swift:146`.
- `renameat` replaces an older `state.bad` atomically. A link named `state.bad` is replaced
  itself, not its target, and a `state.bin` that is a link fails the inode check. Both are
  safe.
- Two edges: the older `state.bad` may be the only copy of a state an earlier run set aside
  (see E-1), and it is gone. A folder named `state.bad` makes the rename fail, and the note
  then says the next run tries again, which is the loop D-1 described. Only the Mac's user can
  make such a folder.
- Proposed fix: none needed now. If wanted, name the file `state.bad-<time>` and keep the
  newest few.

### E-10 (Note): the save's note does not say what happened to the stored state

- Where: `daemon/aviaryd/Runs/RunCoordinator.swift:1027` and `:1056-1058`.
- A run enters `setAsideRestores` also when the set-aside did not happen (a newer state took
  its place, the rename failed, or the folder could not be opened). The save's note then says
  only that the state was not saved. The restore's note has the detail, so nothing is lost.
- Proposed fix: none needed, or reuse the wording "The earlier state was kept" for those cases.

### E-11 (Note): an honest guest's passing failure also sets the state aside

- Where: `guest/linux/internal/agent/agent.go:557-560`.
- The guest gives one answer for every cause. A full disk in the guest's home on one run sets
  aside a state that would restore on the next. This follows ruling T17 as written. It is
  listed so the owner knows the cost.
- Proposed fix: none without a ruling. A reason code in the guest's answer would let the
  daemon keep the state for causes that can pass.

## Checked and found right

- Path order (`BulkPathOrder.precedes`): it is byte order on an alphabet where `/` is the
  smallest letter, with a prefix before its extensions. That is a strict total order for all
  bytes 0x00 to 0xFF. For a file `a` and any record `a/...`, every path between them in this
  order starts with `a/`, so the neighbour straight after `a` is below `a`. Bytes below `/`
  (space, `-`, `.`, and 0x00) sort after `a/...`, not between. `isBelow` needs `a` plus `/` as
  a prefix, so `x` and `x.y`, `x-y` or `xy/z` are never refused. Paths that are not UTF-8 never
  reach the check (`BulkFrame.decode` line 93, `AgentStateStore.parse` line 344), and the order
  would hold for them too.
- Hostile use of the set-aside: restore and save both exist only when `keepsState` is true. A
  guest that can answer `restoreFailed` can also reach Running, exit and save any valid state.
  The store is per project and agent, so another agent's state is out of reach.
- `ending`: `stoppingRuns` is filled only by `stop` and `stopAgent`, and every path from there
  ends the run. `endWorkRuns` is filled only after `drive` left `supervise`. No path sets
  `ending` for a run that goes on. `sessions[id]` is removed after the record is final, so the
  order of the two reads in `DaemonAPI.summary` (line 396) is right. A reply without the key
  decodes to nil and the CLI behaves as before; the key is left out when nil.
- Notes: `RunCoordinator.append` and `RunSummary.boundedNotes` agree (first seven, last one).
  The skipped count is a 32-bit value read into `Int`, bounded by `validate`, clamped with
  `max(0, ...)`, and printed as a number, so it cannot overflow or carry control characters.
  The guest also caps it (`agentstate.go:372`).
- Image registry: a run's count goes down once on every path (`stopped` decides which call
  makes it), counts never go below zero, and `runLeft` after the build ended is a no-op. A
  client that leaves without a cancel stays counted; the file's header says a client that goes
  away leaves the build running. `close()` holds no lock and no actor while it waits and is
  bounded by `closeLimit`, so it cannot dead-lock.

## Not checked

- Nothing was compiled or run. The time figures in E-8 are estimates.
- `WireCheck`'s `cleanRelativePath` rule and the guest's own restore checks were not read.
- The path from `RunCoordinator.waitForImage` to `buildForRun` was read only at
  `LiveServeServices.swift:133-138`, not inside `buildAndWait`.
- The tests for T17 were not read.
