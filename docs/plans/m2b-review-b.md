# M2b review B: terminal fan-out, coordinator wiring, sleep fix, attach command

## Verdict

No High finding. One Medium: an attached terminal that is closed kills the run for every other
terminal, which goes against ruling T3. Nine Low findings, most of them in the late-landing paths
of the sleep fix and in the edges of attach. Review A finding 3.1 is fixed. The known doubt about a
resume that returns after its 15 second limit is confirmed in a narrow form for both halves: a VM
can run through a new sleep (B-3), and a VM can stay paused until the next wake, or for good when
the driver never returns (B-4). This review was read-only: nothing was built or run, so every
sequence below is from reading the code, not from a run.

## Findings

| Id | Severity | Path:line | Finding |
|----|----------|-----------|---------|
| B-1 | Medium | `cli/aviary/Run/TerminalSession.swift:215-221`, `:232` | An attached terminal forwards SIGHUP, SIGTERM and end of input to the agent, so closing one attached window ends the run for all. |
| B-2 | Low | `cli/aviary/Run/RunCommand.swift:138` | A leg that the daemon cuts while the run goes on is reported as "the Aviary daemon went away; the run was interrupted". |
| B-3 | Low | `daemon/aviaryd/VM/VMManager.swift:1448-1457`, `:1247` | A resume that lands late removes the sleep reason even when a new sleep pause came in between, so the VM runs through that sleep. |
| B-4 | Low | `daemon/aviaryd/VM/VMManager.swift:1213-1230`, `:1290-1292`, `:1432` | A sleep resume that times out and then fails late leaves the VM paused until the next wake; one that never returns leaves it paused for good. |
| B-5 | Low | `daemon/aviaryd/VM/VMManager.swift:1437-1447` | When the undo of a late pause fails, the VM is frozen with no reason recorded and nothing retries. |
| B-6 | Low | `daemon/aviaryd/Daemon/Service/LiveServeServices.swift` (`ServeWatches` tick sites) | No tick follows a late landing, so the run can stay recorded Paused while its VM runs, or the reverse. |
| B-7 | Low | `daemon/aviaryd/Runs/RunCoordinator.swift:178` | Attach is accepted while the run is recorded Paused and during the Stop grace; T3 refuses a run that is not Running. |
| B-8 | Low | `daemon/aviaryd/Telemetry/TerminalRelay.swift:237-259` | A leg that has finished still forwards the rest of its read chunk (input, resize) to the guest. |
| B-9 | Low | `daemon/aviaryd/Telemetry/TerminalRelay.swift:143-153` | An exit frame that pushes a slow leg over the lag limit cuts it with the "run goes on" notice and no exit frame. |
| B-10 | Low, not verified | `daemon/aviaryd/Telemetry/TerminalFanOut.swift:304-315`, `daemon/aviaryd/Runs/LiveRunParts.swift:241-245` | The recorder task may create `terminal.cast` while a failed launch deletes the run folder. |

## B-1 (Medium): closing an attached terminal ends the run

`AttachCommand` runs the same `TerminalSession` as `aviary run` (through `RunCommand.attach`,
`cli/aviary/Run/RunCommand.swift:114-121`). The session forwards signals to the agent.

Failure sequence:

1. Window A: `aviary run`. Window B: `aviary attach <id>`.
2. The user closes window B. The CLI in B gets SIGHUP.
3. `TerminalSession.swift:215-221` sends `.signal(.hup)` on B's leg. The fan-out passes it to the
   guest like any input frame.
4. The agent dies. The run ends for window A too.

The same happens with SIGTERM to the attach process. A second case: `aviary attach <id> < /dev/null`
sends `.endOfInput` at `:232`, which closes the agent's input for every terminal.

T3 says the run ends when the last terminal closes, so one attached terminal that leaves must not
end it. Ctrl-C (`.int`) is a different matter: sending it from any terminal is what a shared
terminal does.

Suggested fix: give `TerminalSession` an attach mode. In that mode HUP and TERM restore the
terminal and close the leg without sending a signal frame, and end of input is not forwarded.
A daemon-side guard (only the first leg may send HUP, TERM and end of input) would also hold
against a client that does not follow the rule.

Test coverage: none. `AttachCommandTests` and `RunAttachTests` have no case for a signal or end of
input from a second terminal.

## B-2 (Low): a cut leg is reported as a daemon failure

Failure sequence:

1. An attached terminal falls 4 MiB behind (for example its window is suspended with Ctrl-S).
2. The relay cuts the leg. The CLI reads end of file and returns `.daemonGone`
   (`TerminalSession.swift:237-243`).
3. `finalRun` asks six times, 200 ms apart, and gets Running each time.
4. `RunCommand.swift:138` matches `.daemonGone where state != .interrupted` and prints "the Aviary
   daemon went away ...; the run was interrupted". The exit status is 75. Both are wrong: the
   daemon is up and the run goes on.

Suggested fix: when the daemon still answers and the state is Running or Paused, print that this
terminal was disconnected and the run goes on, and skip the wait for a final state.

Test coverage: none.

## B-3 (Low): a late resume lets the VM run through a new sleep

This is the first half of the known doubt. It is confirmed, but the window is narrow.

Failure sequence:

1. Wake: `resumeAll(.sleep)` calls the driver. The call passes the 15 second limit. The reason
   `sleep` stays set and the call is left to land.
2. The Mac goes to sleep again. `pauseAll(.sleep)` skips the VM at `VMManager.swift:1247` because
   the reason is already present. No driver pause is sent.
3. The old resume now returns with success. `callLanded` (`:1448-1457`) removes `sleep` and the
   VM runs.
4. `SleepWatch` acknowledges the sleep. The VM runs into it, which is the state the fix was
   meant to prevent (clock jump, timeouts in the guest).

The VM is not stuck afterwards: the next sleep pauses it normally.

Suggested fix: keep a counter per VM and reason that `pauseAll` raises each time it is asked,
also when it skips. When a late resume lands and the counter moved since the call started, pause
the VM again instead of clearing the reason.

Test coverage: none. `VMManagerTests` covers a late resume landing, but not with a pause asked
in between.

## B-4 (Low): a VM can stay paused after wake

This is the second half of the known doubt.

Failure sequence, bounded case:

1. Wake: `resumeAllRetrying` (`:1213-1230`) calls `resumeAll(.sleep)`. The driver call passes the
   limit.
2. The three retries, 2 seconds apart, are each refused as busy (`:1290-1292`) because the first
   call is still out.
3. The first call lands with a failure after the retries are over. `:1432` keeps the reason.
   Nothing asks again.
4. The VM stays paused for sleep, and the run stays Paused, until the next wake.

Unbounded case: the driver call never returns. `callOut` stays set, every later resume is refused
as busy, and the VM stays paused for good. Only Stop ends the run.

A disk pause does not have this problem: `DiskWatch.swift:66-71` asks again every 10 seconds.

Suggested fix: when a late resume lands with a failure, start one more `resumeAllRetrying` for
that reason, or let `ServeWatches` ask again on its tick while any VM holds `sleep` and the Mac is
awake. For a call that never returns, put a limit on how long the VM may stay in that state
before the run is failed with a clear reason.

Test coverage: none.

## B-5 (Low): a failed undo freezes the VM with no reason recorded

Failure sequence:

1. `pauseAll` times out on a VM. The reason is not recorded.
2. The pause lands late with success. `:1437-1447` sends a resume to undo it.
3. That resume fails. The VM is paused at the driver, its reason set is empty, and no watch will
   ever resume it, because both watches act only on VMs that hold their reason.

This is the end state of review A finding 3.1, reached by two faults instead of one.

Suggested fix: when the undo fails, record the reason, so the normal resume path picks the VM up.

Test coverage: none.

## B-6 (Low): the run record is not corrected after a late landing

`ServeWatches` sends a tick to `coordinator.vmPauseChanged` only on a sleep report and on a disk
outcome other than fine. `callLanded` changes the paused set later and sends no tick.

Failure sequence:

1. Wake: the resume times out. The tick fires, the VM still counts as paused, the run stays
   Paused.
2. The resume lands with success one second later. The VM runs.
3. `aviary ps` shows Paused until the next pause event, which may be hours away.

Suggested fix: let `VMManager` call a change handler from `callLanded`, and connect it to the
tick stream.

Test coverage: none. `ServeWatchesTests` covers the tick on a report, not after a late landing.

## B-7 (Low): attach is accepted when the run is not Running

`RunCoordinator.swift:178` checks only `phase == .running`. The phase stays `.running` while the
run is recorded Paused and during the Stop grace of `stopAgent` (`:469-485`).

Failure sequence: `aviary stop <id>` in one window, `aviary attach <id>` in another within the
grace. The attach succeeds, shows a few lines, then the run ends. With a paused run the attach
succeeds and shows a frozen screen with no hint.

T3 says a run that is not Running is refused with `invalidState`. Whether Paused counts as
Running here is a point for a ruling; if attach to a paused run is wanted, say so in the plan and
print a notice.

Suggested fix: refuse attach once Stop has begun; decide the Paused case and record it.

Test coverage: `RunAttachTests` covers a finished run, not Paused or stopping.

## B-8 (Low): a finished leg still forwards buffered input

`readClient` (`TerminalRelay.swift:222-261`) reads up to 64 KiB and handles every frame in it. At
`:249` it stops on `cut`, but not on `finished`.

Failure sequence: a client writes many frames and closes. The leg is finished when the fan-out
sees the close or the run ends, but the frames already read are still sent to the guest. With a
run that has ended this is harmless; with a leg that was closed by `legGone` it sends input after
the terminal is counted as gone.

Suggested fix: check `finished` as well as `cut` before each frame.

Test coverage: none.

## B-9 (Low): the exit frame can be lost to the lag cut

Failure sequence:

1. A leg sits just under the 4 MiB limit.
2. The agent exits. The exit frame goes through `receive` (`:132-179`) like output and pushes
   the leg over the limit (`:143-153`).
3. The leg is cut with the notice that the run goes on. The CLI gets no exit frame, falls into
   the `.daemonGone` path, and exits with the wrong status.

Suggested fix: never cut on an exit frame; queue it regardless of the limit, since it is the
last frame.

Test coverage: none.

## B-10 (Low, not verified): recorder task and a failed launch

The recorder task (`TerminalFanOut.swift:304-315`) is detached and opens `terminal.cast` in the
run folder. When a launch fails right after `makeRelay`, `discardRunFolder`
(`LiveRunParts.swift:241-245`) deletes the folder. If the task creates the file while the
delete walks the folder, the delete can fail on a folder that is not empty, which leaves a run
folder behind. I did not confirm how `DiskOps.deleteFolder` treats that case.

Suggested fix: stop the tap and wait for it before the folder is deleted.

Test coverage: none.

## Dismissed doubts

- Peer check for `attachRun`: done once per connection in `DaemonListener.swift:53-63`, so it
  covers every call.
- Cap of four terminals under a race: admission is decided under one lock
  (`TerminalFanOut.swift:137-142`).
- Deadlock in the fan-out: no lock is held across a call into a relay or a handler.
- A stalled leg at exit: bounded by the grace of `drainTerminal`, then `finish` closes it.
- Interleaved frames from two legs: `GuestConnection.write` sends a frame in one piece.
- Input in the recording: the tap gets output and resize only; input never reaches it.
- Leaked legs: the client handle is the only reference; the daemon closes its copy
  (`DaemonAPI.swift:248-251`).
- Review A 3.1: fixed. Each driver call has its own limit and its own reason per VM; one stuck
  VM no longer holds the others.
- Paused recovery: `activeRuns` includes paused and `recoverOne` treats it as Running.
- Untrusted names in the banner: escaped and cut by `TrackedExcluded.printable`; the index is
  read from the baseline copy.
- Stop reason in the log: the recorder writes only its own fixed sentences.
- Exit codes: `invalidState` 70, capacity 69, unknown run 64, as asked
  (`RunSupport.swift:39-48`, `AviaryCLI.swift:14-17`).
- Terminal state: restored by `defer` in `TerminalSession.swift:137-143` on every return and
  throw, and before the wait after HUP or TERM.
- Stop of a paused VM: `performStop` skips the guest poweroff (`VMManager.swift:1062`) and
  stops at the driver.
