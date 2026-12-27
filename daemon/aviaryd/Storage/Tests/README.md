# Tests

Tests of the database, blobs, events, chains and migrations. They test [`Storage`](../README.md).

## What is here

| Files | What they cover |
|---|---|
| `AviaryStorageTests/Migration*`, `SchemaDDLTests.swift`, `DatabaseTests.swift` | Schema and upgrades |
| `AviaryStorageTests/Event*`, `LogHealthTests.swift`, `CommitStallTests.swift`, `DurableCommitTests.swift` | Writing events and log health |
| `AviaryStorageTests/Seal*`, `ChainHeadEntryTests.swift`, `InstallLogTests.swift` | Tamper evidence |
| `AviaryStorageTests/Blob*`, `RunDelete*`, `RunDiskUseTests.swift` | Bodies and deletion |
| `AviaryStorageTests/*Quer*` | Queries |

## Depends on / used by

- The test target `AviaryStorageTests` in [`Package.swift`](../../../../Package.swift).

## Rules here

- Tests use temporary folders. They never use the real `~/.aviary` or data folder.

## Tests

From the repository root:

```sh
swift test --filter '^AviaryStorageTests\.'
```
