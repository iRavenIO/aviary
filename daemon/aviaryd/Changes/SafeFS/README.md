# SafeFS

File system access for paths that come from the VM or the project. Part of [`Changes`](../README.md).

## What is here

| File | Job |
|---|---|
| `RelativePath.swift` | A checked path inside a root |
| `ProjectRoot.swift` | Open a root folder and keep its identity |
| `AtomicWrite.swift` | Write a file whole or not at all |
| `SafeFSError.swift` | Errors, and the fault point for tests |

## Depends on / used by

- Uses `AviaryKit`, CryptoKit and the system.
- Used by the other folders of `Changes`, `AviaryRuns` and the daemon.

## Rules here

- Every step walks from a root descriptor and follows no link.
- A path with `..`, an empty part or NUL is refused.

## Tests

From the repository root:

```sh
swift test --filter '^AviaryChangesTests\.'
```

Tests that need the diff helper are skipped until `make build-go` has made `.build/go/av-diff`.
