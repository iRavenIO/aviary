# record-vectors-go

Logs with a known answer that the Go code writes, because no Swift code writes such records: the log of a service
(`odin-event/v1`), the log of a run in which a runtime reports of itself, and a run whose first records are gone. The rules are in
[the record contract](../../../docs/record-contract.md), sections 4.1, 4.6, 10 and 11; its section 16.10 is the list of the files.

## What is here

| Path | Holds |
|---|---|
| `cases.json` | Each file with the answer of a verifier that knows the schema. `relayed` is how many records are the word of another system |
| `older.json` | The same files with the answer of a verifier that knows only the schema of a run, such as the one on the Mac |
| `service.jsonl`, `relayed.jsonl` | Two good logs of a service |
| `runtime.jsonl`, `another-origin.jsonl` | Two good logs of a run |
| `begins-later.jsonl` | A good rest of a run: its first two records are gone, and the header says so. A case has `from` then |
| The other `.jsonl` files | Logs with a fault, or with a record that claims what it may not |

A case has the form that [`record-vectors/`](../record-vectors/README.md) explains.

## How to use it

```sh
scripts/check-vectors.sh go   # the Go half
make vectors                  # Swift too
make vectors-write            # write them again after a wanted change
```

## Depends on / used by

- Written and checked by `go/record/service_test.go`. Read by `RecordVectorTests` of the `aviary` command.
- Signed with the test keys of `record-vectors/test-keys.json`, which protect nothing.

## Rules here

- Do not edit a file by hand. A signature is another one each time, so a new writing changes the seal of every file.
