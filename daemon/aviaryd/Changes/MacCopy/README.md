# MacCopy

Watches the Mac folders of a running run and brings edits made on the Mac into the run. Part of
[`Changes`](../README.md).

## What is here

| File | Job |
|---|---|
| `MacCopyWatcher.swift` | One Mac folder and the copy the run started from |
| `MacCopyCompare.swift` | Compare a path with the baseline |
| `MacSyncPlan.swift` | What to do with a changed path |
| `MacSyncTake.swift` | The folders a take writes between |
| `MacSyncWriter.swift` | Put a file in its place |
| `MacSyncGate.swift` | Stop the sync while an apply or Undo writes |

## Depends on / used by

- Uses `History`, `SafeFS`, `AviaryWorkspace`.
- Used by `Service`, `AviaryRuns` and the daemon.

## Rules here

- No link is followed.
- A folder swapped since the watcher opened it is refused.

## Tests

From the repository root:

```sh
swift test --filter '^AviaryChangesTests\.'
```

Tests that need the diff helper are skipped until `make build-go` has made `.build/go/av-diff`.
