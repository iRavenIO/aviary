# Service

The methods of the daemon for the Changes of a run. It checks every id against the database. Part of
[`Changes`](../README.md).

## What is here

| File | Job |
|---|---|
| `ChangeService.swift` | Show, apply, discard and undo |
| `ChangeServiceWrites.swift` | Progress of an apply |
| `ChangeServiceLive.swift` | Change set while the run goes on |
| `ChangeServiceLiveApply.swift` | Summary fields for a live apply |
| `LiveApplyGate.swift` | Allow a live apply only between turns |
| `ChangeServiceCarry.swift` | Move undecided changes to a resumed run |
| `ChangeServiceCleanup.swift` | Clean an ended run |
| `ChangeServiceDelete.swift` | Delete an ended run |
| `ChangeServiceDiskUse.swift` | Measure its size |
| `ChangeServiceSupport.swift` | Shared helpers |
| `DeleteAuthorization.swift` | Check the administrator right for a delete |
| `ActionLock.swift` | The one lock before the actions that need a password (ADR 0016) |
| `RunProjectIdentity.swift` | Which folder the run was started on |

## Depends on / used by

- Uses `Apply`, `Checkpoint`, `Diff`, `Journal`, `MacCopy`, `Plan`, `SafeFS`, `AviaryStorage`,
  `AviaryWorkspace` and the Security framework.
- Used by `History`, `AviaryRuns` and the daemon.

## Rules here

- A live apply happens only while the agent is idle.
- Apply and Undo check that the project folder is the one the run started on.

## Tests

From the repository root:

```sh
swift test --filter '^AviaryChangesTests\.'
```

Tests that need the diff helper are skipped until `make build-go` has made `.build/go/av-diff`.
