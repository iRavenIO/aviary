# Journal

The record of an apply on disk, used to finish or reverse it after a crash. Part of
[`Changes`](../README.md).

## What is here

| File | Job |
|---|---|
| `JournalRecord.swift` | The record types |
| `JournalWriter.swift` | Append records, with a fault hook for tests |
| `JournalReader.swift` | Read a journal and say why one is damaged |
| `RecoveryClassifier.swift` | What a path holds now |

## Depends on / used by

- Uses `SafeFS`.
- Used by `Apply`, `Plan` and `Service`.

## Rules here

- The journal is `runs/<id>/applies/<n>/journal.jsonl`, one JSON object per line.
- Running out of disk during an apply is handled like a crash.

## Tests

From the repository root:

```sh
swift test --filter '^AviaryChangesTests\.'
```

Tests that need the diff helper are skipped until `make build-go` has made `.build/go/av-diff`.
