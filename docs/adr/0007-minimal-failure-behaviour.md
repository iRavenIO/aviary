# ADR 0007: minimal behaviour for six open failure cases

Date: 13 November 2026. Status: accepted. Decided by: Kousha Ghodsizad.

## Context

The specification leaves the behaviour after several failures undecided (spec 18.1) and forbids an implementer to fill it in. The design review found that a first product cannot leave six of them open:

- with TODO-5 open, nothing is guaranteed when the disk fills, and the development Mac has about 22 GB free;
- with TODO-1, TODO-2 and TODO-6 open, a crash of the daemon or a VM discards a run's work although the files are still on the Mac;
- with TODO-3 open, every sleep of a laptop is recorded as a gap in monitoring that did not happen;
- with TODO-8 open, a run whose gateway crashed stays paused with no way forward.

## Decision

For the first version, the simplest safe behaviour in each case.

| Case | Behaviour |
|---|---|
| Disk full (TODO-5) | A build does not start when free space is below the base image's target plus 5 GB. A run does not start below 5 GB. Each refusal says what can be deleted. Running VMs are paused when free space falls below 2 GB. Running out of space during Apply is handled like a crash: the journal restores the state before Apply. |
| VM crash, daemon crash, incomplete checkpoint (TODO-1, TODO-2, TODO-6) | On restart, the workspace as it stands becomes a change set marked incomplete. Manual Apply from it is allowed, with the warning that the agent's last writes may be missing. |
| Sleep and wake (TODO-3) | Before the Mac sleeps, every VM is paused and a host event records it. On wake the VMs resume, heartbeat timers reset and a host event records it. Heartbeat age is measured on a clock that does not advance during sleep. |
| Gateway crash (TODO-8) | The run ends as a Stop does: the final checkpoint is taken and the changes go to review. The run is marked Interrupted, with "network gateway stopped" as the reason. |

Still undecided, and still not to be filled in by an implementer:

- TODO-1: how half-written files are reported in Direct mount (Direct mount is deferred by ADR 0006).
- TODO-2: whether a run can be reattached after a daemon crash.
- TODO-3: a warning before shutdown with active runs.
- TODO-5: disk quotas (this joins TODO-18).
- TODO-6: retrying a checkpoint.
- TODO-8: restarting helpers and resuming a run's network.

## Consequences

- Each behaviour gets a test in the suite of the milestone that builds it: disk checks with images (M1) and runs (M2), sleep and wake with the run path (M2), gateway crash with the gateway (M3), crash recovery and space during Apply with changes (M4).
- The thresholds (5 GB, 2 GB) are starting values, not configuration keys. Changing them needs no decision record; making them configurable does.
