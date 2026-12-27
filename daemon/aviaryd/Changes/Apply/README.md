# Apply

Writes the chosen changes of a run into the project, and reverses them. Part of
[`Changes`](../README.md).

## What is here

| File | Job |
|---|---|
| `ApplyEngine.swift` | Observe, plan, journal, write, roll back and recover |
| `ApplyWorker.swift` | One pass of operations over a project |
| `ApplyDisk.swift` | Reads of the project, following no link |
| `ApplyFiles.swift` | `rows.json`: the rows an apply decides, for recovery and Undo |
| `ApplyStore.swift` | Save the outcome in the database |
| `ApplyTypes.swift` | Where one apply reads and writes |

## Depends on / used by

- Uses `Plan`, `Journal`, `SafeFS`, `AviaryWorkspace` and GRDB.
- Used by `Service`.

## Rules here

- The journal is written before the project changes.

## Tests

From the repository root:

```sh
swift test --filter '^AviaryChangesTests\.'
```

Tests that need the diff helper are skipped until `make build-go` has made `.build/go/av-diff`.
