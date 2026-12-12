# Review: the chain rule (one live run per resume chain)

Scope: `daemon/aviaryd/Runs/RunCoordinator.swift` (`start` lines 381-393 and 468-482,
`resumeCheck`, `releaseChain`, `chainRuns`, `liveRun`, `resumeTarget`, 2400-2520) and
`daemon/aviaryd/Daemon/Service/DaemonAPI.swift` `startRun` (155-210). Read only. 12 December 2026.

Result: 0 blockers, 0 should-fix in the code, 1 missing test, 3 nits.

## Answers to the six questions

1. **Is `chainStarts[root]` released on every path?** Yes. `defer` at line 393 runs on every
   exit after the reservation: a refusal later in `start` (image missing, rule refused), a
   failed `records.insert`, and the normal return after the session's start result. The gap
   between `resumeCheck` returning (line 383) and the `defer` (line 393) has no `await`, so
   nothing can run between them. A client that goes away: `StartWatch.markGone` returns an id
   only after `note` was called, and the live answer sends no progress, so a client that
   attached to a live run never stops it (DaemonAPI 200-208).
2. **Can two resumes both pass?** No. `resumeCheck` checks `liveRun` again after the last
   `await` (line 2427) and reserves with no `await` in between (2432-2436), on one actor.
   `RunResumeChainTests.twoConcurrentResumesOfOneChainStartOneRun` covers it.
3. **Are run ids ordered as text?** Run ids are ULIDs (`shared/AviaryKit/.../IDs.swift`), fixed
   length, Crockford base32, time first. Text order is time order to the millisecond. Within
   one millisecond the order is random; the choice only matters when two live runs exist,
   which the rule prevents.
4. **A stored Queued or Starting row after a crash?** `recoverOne` (1178) moves it to
   Interrupted at daemon start, before any resume is answered. While the daemon is up a stored
   live row always has a session. No blocker.
5. **Runs of another agent or project?** A resume of a run of another project or agent is
   refused with `conflict` (2416), so a chain never holds one. No second live run can appear.
6. **What do clients do with the live answer?** The daemon sends `liveRun: true` and the run id
   (`StartRunReply`). The app and CLI attach to that run (commit 4fc5edf, `AppModel.swift`);
   no warning or banner is sent.

## Findings

### T1. No test that a refused start releases the reservation (should add)

`start` reserves the chain at line 2436 and relies on the `defer` at 393. Tests cover the
concurrent case and the live case, but none makes the start fail after the reservation (for
example `images.choose` returns `.fail`) and then resumes again. A later change that moves the
`defer` would leave a chain blocked until the daemon restarts, and no test would say so.

### N1. Siblings of a deleted parent are two chains

`chainRuns` walks up through `resumeOf` while the parent is stored (2453-2459). If run A is
deleted, a run B with `resumeOf = A` is the top of its chain. Two runs resumed from A before it
was deleted would then be two chains, each allowed one live run. The target rule makes this rare
(a resume goes on from the newest ended run with a session, so a second resume of A normally has
`resumeOf = B`). Accepted; recorded.

### N2. A live run of a chain blocks a resume even when the resume asks for another agent session

By design (owner's rule of 11 December): the resume attaches. Noted so nobody reads it as a
fault.

### N3. `liveRun` counts a stored Paused run with no session

`liveRun` treats stored `paused` as live (2483). After a daemon restart `recoverOne` settles
Running and Paused rows first (1182), so this holds. If a future change keeps Paused rows across
restarts, a chain with a dead Paused run would attach to nothing.

## Fix list

- T1: add the test (task C2 of `docs/plans/remaining-tasks.md`).
