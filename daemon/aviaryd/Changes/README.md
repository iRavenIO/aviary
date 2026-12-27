# Changes

The change engine of a run. It takes the checkpoint, lists what the agent changed, and applies or undoes
those changes in the person's project. It is the library `AviaryChanges`.

## What is here

| Files | Job |
|---|---|
| [`Service/`](Service/README.md) | The methods the daemon calls |
| [`Checkpoint/`](Checkpoint/README.md) | The final copy of the workspace and the clean-up |
| [`Diff/`](Diff/README.md) | Compare baseline and checkpoint, build the change set |
| [`Plan/`](Plan/README.md), [`Apply/`](Apply/README.md), [`Journal/`](Journal/README.md) | Plan the writes, carry them out, record them for recovery |
| [`SafeFS/`](SafeFS/README.md) | File access that follows no link |
| [`Direct/`](Direct/README.md) | Direct mount runs, where the agent works in the project |
| [`History/`](History/README.md), [`MacCopy/`](MacCopy/README.md) | File versions during a run; edits made on the Mac |
| `AviaryChanges.swift` | The namespace of the module |
| [`Tests/`](Tests/README.md) | Tests |

## How to use it

The planner is pure and can be called alone. From the tests:

```swift
let other = ApplyPlanner.keepBothName(name, number: n)
```

## Depends on / used by

- Uses `AviaryKit`, `AviaryStorage`, `AviaryWorkspace`, GRDB.
- Used by `AviaryRuns` and by the daemon.

## Rules here

- Paths from the VM are untrusted. Every read and write walks from a root folder without following a
  link.
- An apply writes a journal first, so a crash can be rolled back.

## Tests

From the repository root:

```sh
swift test --filter '^AviaryChangesTests\.'
```

Tests that need the diff helper are skipped until `make build-go` has made `.build/go/av-diff`.
