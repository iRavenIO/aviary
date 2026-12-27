# History

Watches the shared folder of a run and keeps the versions of its files. Part of
[`Changes`](../README.md).

## What is here

| File | Job |
|---|---|
| `FileHistoryService.swift` | Start and stop the watcher; answer history and version diffs |
| `ShareWatcher.swift` | One settled change of a path |
| `ShareFileReader.swift` | Read a path of the share safely |

## Depends on / used by

- Uses `Diff`, `SafeFS`, `Service`, `AviaryStorage`.
- Used by `MacCopy` and the daemon.

## Rules here

- The share is written by the VM, so reads follow no link.
- Versions are bodies in the blob store.

## Tests

From the repository root:

```sh
swift test --filter '^AviaryChangesTests\.'
```

Tests that need the diff helper are skipped until `make build-go` has made `.build/go/av-diff`.
