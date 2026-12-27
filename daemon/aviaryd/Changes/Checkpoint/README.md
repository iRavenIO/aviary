# Checkpoint

Takes the final copy of a run's workspace, then makes its change set and trims the run folder. Part of
[`Changes`](../README.md).

## What is here

| File | Job |
|---|---|
| `FinalCheckpoints.swift` | The checkpoint of a run and the change set after it |
| `CheckpointFolders.swift` | Folders under `runs/<run-id>/checkpoints/` |
| `CheckpointRecords.swift` | What the run row says about the checkpoint |
| `FlushGate.swift` | The host side of the flush handshake with the guest |
| `FolderTrim.swift` | Remove the working copy and trim the rest |

## Depends on / used by

- Uses `Diff`, `Direct`, `SafeFS`, `AviaryStorage` and `AviaryWorkspace`.
- Used by `Direct`, `Service` and `AviaryRuns`.

## Rules here

- A checkpoint folder is renamed into place only when whole.
- The guest is untrusted: a flush answer counts only with the token of that flush.

## Tests

From the repository root:

```sh
swift test --filter '^AviaryChangesTests\.'
```

Tests that need the diff helper are skipped until `make build-go` has made `.build/go/av-diff`.
