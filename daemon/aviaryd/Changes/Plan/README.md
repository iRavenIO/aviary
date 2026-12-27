# Plan

Decides what an apply must do. It reads no file and keeps no state. Part of [`Changes`](../README.md).

## What is here

| File | Job |
|---|---|
| `ApplyPlanner.swift` | Operations from baseline, agent result and project now |
| `PlanTypes.swift` | What one path holds, and the operations |

## Depends on / used by

- Uses `Journal`, `SafeFS`, `AviaryWorkspace`.
- Used by `Apply` and `Service`.

## Rules here

- Stays pure, so every case can be tested without files.

## Tests

From the repository root:

```sh
swift test --filter '^AviaryChangesTests\.'
```

Tests that need the diff helper are skipped until `make build-go` has made `.build/go/av-diff`.
