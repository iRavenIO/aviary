# Schema

The SQL of the database, one file per numbered step. Part of [`Storage`](../README.md).

## What is here

| File | Job |
|---|---|
| `SchemaVersion.swift` | The version, kept in `PRAGMA user_version` |
| `Migration0001.swift` | All tables |
| `Migration0002.swift` to `Migration0006.swift` | Credential kind, run title and pin, file versions, resume, run size |
| `Migration0007.swift` to `Migration0012.swift` | Advisor events, custom images, event index, memory, carried changes, browser events |
| `Migration0013.swift` to `Migration0021.swift` | Log losses, installation log, chains, seals, export and policy entries, Sift sums, runs that stay on, entries of the marks |
| `Migration0022.swift` | The index that finds the resumes of a run |
| `Migration0023.swift` | The installation log kind `lock` |
| `Migration0024.swift` | The variable and the projects of a key of the person |
| `Migration0025.swift` | The SSH key that runs may use |
| `Migration0026.swift` | The hosts for which a key was allowed for a project |
| `Migration0027.swift` | How far the trace of each run was sent to a server |

## Depends on / used by

- Read by `Migrations.swift` in the folder above; `Database.swift` migrates on open.

## Rules here

- A migration that has shipped is not edited. Add the next number and raise `SchemaVersion`.
- Where SQLite cannot change a check, the table is rebuilt and every row copied unchanged.
- JSON columns are text; times are UTC microseconds.

## Tests

From the repository root:

```sh
swift test --filter '^AviaryStorageTests\.'
```
