# Diff

Compares two folder trees with the Go helper `av-diff` and turns its output into a change set. Part of
[`Changes`](../README.md).

## What is here

| File | Job |
|---|---|
| `ChangeSetBuilder.swift` | Rows of one change set, stored in one transaction |
| `DiffProcess.swift` | Run the helper with limits while reading |
| `DiffWire.swift` | The limits of the helper output |
| `DiffRecordChecker.swift` | Check each record of the output |
| `DiffPath.swift` | A path kept as raw bytes |
| `DiffHelper.swift` | Text diff of one file on request |

## Depends on / used by

- Uses `SafeFS`, `AviaryStorage` and `AviaryWorkspace`.
- Used by `Checkpoint`, `Direct`, `History`, `Service`, `AviaryRuns` and the daemon.

## Rules here

- The output of the helper is checked before use.
- The helper runs under the sandbox profile `sandbox/diff.sb`. Only tests with a fake helper start
  it without one.

## Tests

From the repository root:

```sh
swift test --filter '^AviaryChangesTests\.'
```

Tests that need the diff helper are skipped until `make build-go` has made `.build/go/av-diff`.
