# recordsqlite

Keeps an Aviary log in one SQLite file. The rules of a log are in [`go/record`](../record/README.md), whose
`Writer` writes it. This module is the store under it, for the part of Aviary that runs on a cluster. It is
a module of its own, so that a program that only reads logs does not fetch SQLite.

## What is here

| File | Content |
|---|---|
| `store.go` | `Open`, `Store` with `Update` and `View`, the settings that make a commit durable, `IsFull` |
| `session.go` | The questions and changes inside one transaction |
| `schema.go` | The tables, and the triggers that keep a faulty program from harming them |
| [`cmd/`](cmd/README.md) | A program that measures a disk |
| `store_test.go` | Settings, foreign files, transactions that fail, many writers, a full disk |
| `crash_test.go` | Other processes: killed at each step and at random moments, a write that fails in the middle, a file whose end is lost |
| `swift_test.go` | A run that stands still in `testdata/`, and the Swift verifier over it |

## How to use it

```go
store, err := recordsqlite.Open("/var/lib/aviary/log.db")
if err != nil {
	return err
}
defer store.Close()
w, err := record.NewWriter(ctx, record.WriterOptions{Store: store, Keys: keys})
```

## Durability

`Store.Update` returns without an error only when the disk has the transaction:

- `journal_mode=WAL` with `synchronous=FULL`: each commit waits for one sync of the write-ahead log.
- `fullfsync=1` and `checkpoint_fullfsync=1`: on macOS that sync empties the cache of the disk too. Other
  systems pass over them.
- `Open` asks SQLite for all settings again, refuses a file that did not take them, and syncs the folder.

An error at the commit itself leaves one question open: the transaction is there as a whole or not at all,
and only a look at the log says which.

| Shown by a test | Not shown |
|---|---|
| A process that is killed at any step or moment loses nothing that it acknowledged | A real loss of power. The tests cut and overwrite the end of the write-ahead log in its place |
| A full disk and a write that fails in the middle leave the log whole | A disk that says it has written and has not |

On an Apple laptop one record in a transaction takes about 6 ms, and 100 in one about 12 ms. So put events
together. Measure your own disk with [`aviary-log-bench`](cmd/aviary-log-bench/README.md).

## Depends on / used by

- [`go/record`](../record/README.md), from the tree beside it.
- [`modernc.org/sqlite`](https://pkg.go.dev/modernc.org/sqlite) 1.64.0, which is SQLite 3.54.1 in pure Go, so
  `CGO_ENABLED=0` holds. Its licence is BSD with three clauses, which fits Apache-2.0. It brings nine modules
  into a program: `libc`, `mathutil` and `memory` of the same authors, `golang.org/x/sys`, and five small ones.
- [`go/core`](../core/README.md) uses it. No program of the product does yet.

## Rules here

- **The file lies on a disk of the machine.** The write-ahead log does not work over a network.
- Several processes on one machine may write. Each takes the lock at the start of its transaction and waits up
  to 30 seconds for it.
- The bytes of a record, an entry and a seal are the log. The columns beside them are copies.
- The triggers guard against mistakes and not against somebody with the file. The seals are for him.
- A new version of the driver needs all tests here, also the long one below. `go.sum` holds its checksum.
- A new form of the tables needs a new `version` in `schema.go` and a way from the old one.

## Tests

```sh
cd go/recordsqlite
export GOWORK=off
go test ./...
AVIARY_KILL_SECONDS=60 go test -run TestAProgramThatIsKilled -v .
AVIARY_VERIFY_PROGRAM="$PWD/../../.build/debug/aviary" go test -run TestSwift -v .   # after swift build, on macOS
AVIARY_WRITE_KEPT_LOG=1 go test -run TestTheKeptLog .   # writes testdata/whole-run.jsonl again
```

## Not finished

- Others cannot fetch the module yet: `go.mod` takes `go/record` from the tree until that has a tag.
- The file is not encrypted. The reserve for a full disk and the backup are in [`go/core`](../core/README.md).
- A deleted record is written over with zeros in the file. Its bytes stay in the write-ahead log until SQLite
  writes over that part.
- A log that grew keeps the size of its file.
