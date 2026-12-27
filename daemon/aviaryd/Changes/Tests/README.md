# Tests

Tests of checkpoints, diffs, apply, undo and the Mac sync. They test [`Changes`](../README.md).

## What is here

| Files | What they cover |
|---|---|
| `AviaryChangesTests/Apply*`, `Plan*`, `Journal*` | Planner, apply engine, journal, recovery |
| `AviaryChangesTests/SafeFS*` | Paths and writes, hostile cases |
| `AviaryChangesTests/Checkpoint*`, `Diff*`, `Direct*` | Checkpoints, diff output, Direct mount |
| `AviaryChangesTests/ChangeService*`, `Live*`, `RunCleanup*` | Service methods and live changes |
| `AviaryChangesTests/Mac*`, `*History*`, `ShareWatcherTests.swift` | Mac sync and file history |

## Depends on / used by

- The test target `AviaryChangesTests` in [`Package.swift`](../../../../Package.swift).

## Rules here

- Tests use temporary folders. They never use the real `~/.aviary` or data folder.
- Path and journal cases include hostile input and injected faults.

## Tests

From the repository root:

```sh
swift test --filter '^AviaryChangesTests\.'
```

Tests that need the diff helper are skipped until `make build-go` has made `.build/go/av-diff`.
