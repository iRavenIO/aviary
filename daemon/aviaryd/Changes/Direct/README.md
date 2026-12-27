# Direct

Direct mount runs, where the agent works in the project itself. It records what changed; there is no
apply. Part of [`Changes`](../README.md).

## What is here

| File | Job |
|---|---|
| `DirectSnapshot.swift` | Clone of the project at the start |
| `DirectChangeList.swift` | What changed since the snapshot |
| `DirectLiveRecord.swift` | Changes seen while the run lives |
| `FinalCheckpointsDirect.swift` | Start snapshot and end list of one project |
| `FinalCheckpointsDirectRoots.swift` | The same for a run with several folders |

## Depends on / used by

- Uses `Checkpoint`, `Diff`, `AviaryStorage`, FSEvents (CoreServices).
- Used by `Checkpoint`.

## Rules here

- The snapshot stays on the Mac and is never shared with the VM.
- A failure is returned as a note for the run summary, not thrown.
- A live record of the changed paths stands in for the snapshot here.

## Tests

From the repository root:

```sh
swift test --filter '^AviaryChangesTests\.'
```

Tests that need the diff helper are skipped until `make build-go` has made `.build/go/av-diff`.
