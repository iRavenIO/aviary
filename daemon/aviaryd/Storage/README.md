# Storage

Everything the daemon keeps on disk: the SQLite database, the blob store (files named by their hash), the
local log with its chain and seals, and the folder layout. It is the library `AviaryStorage`.

## What is here

| Files | Job |
|---|---|
| `DataFolder.swift`, `Database.swift`, `Migrations.swift`, `VMIDAllocator.swift` | The data folder, the database and VM ids |
| [`Schema/`](Schema/README.md) | The numbered migrations |
| `Records.swift`, `*Queries.swift`, `ChangeStore.swift`, `ChangeRecords.swift`, `CarryStore.swift`, `SiftSums.swift` | Rows and queries |
| `EventAppend.swift`, `EventCommitter.swift`, `EventLossReporter.swift`, `LogHealth.swift`, `LogHealthTimer.swift`, `LongWriteMark.swift`, `NetworkAddressFill.swift` | Write events and watch the health of the log |
| `EventChain.swift`, `Seals.swift`, `LateSeals.swift`, `SealMarks.swift`, `SealKeys.swift`, `InstallLog.swift`, `InstallLogPolicy.swift`, `RunExportRead.swift` | Tamper evidence and export |
| `BlobStore.swift`, `BlobRefs.swift`, `BlobDigests.swift`, `FileVersionStore.swift` | Bodies and file versions |
| `PlaceRecords.swift` | The copy of a log that a cluster has |
| `TraceRecords.swift` | How far the trace of each run was sent to a server |
| `RunDelete.swift`, `RunDiskUse.swift` | Delete a run and measure it |
| [`Tests/`](Tests/README.md) | Tests |

## How to use it

```swift
let database = try AviaryDatabase(folder: try DataFolder.open(home: home))
```

From the tests; `home` is a temporary folder.

## Depends on / used by

- Uses `AviaryKit` and GRDB.
- Used by the libraries Gateway, Credentials, VM, Images, Workspace, Changes and Runs, the daemon,
  the `aviary` command and the integration runner.

## Rules here

- The home folder is always a parameter; nothing here looks up the real one.
- A migration that has shipped is not edited; add the next number.
- Write through `AviaryDatabase.write`, or `writeSealing` when you hold the pool. A record that is
  written to a run that has ended is sealed there, in the same transaction. A write that goes around
  them leaves a record under no seal, which the check reports as a fault.
- Every seal is held against the marks that `SealKeys.marks` carries. Seal only with the keys of the
  daemon's `SealKeyHolder`, which always have them. No Keychain call belongs inside a write.
- The record format and hashes: [the record contract](../../../docs/record-contract.md). A change of what
  is written here must pass `make vectors` ([the vectors](../../../tests/fixtures/record-vectors/README.md)).
- What the chain does and does not prove is in the [record contract](../../../docs/record-contract.md).

## Tests

From the repository root:

```sh
swift test --filter '^AviaryStorageTests\.'
```
