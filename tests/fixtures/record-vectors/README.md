# record-vectors

Logs with a known answer. The Swift code writes them, and every program that reads or writes an
Aviary log must give the same answers, in any language. The rules are in
[the record contract](../../../docs/record-contract.md); its section 16 is the list these files follow.

## What is here

| Path | Holds | Contract |
|---|---|---|
| `canonical.json` | `read`: 53 texts, each accepted with its canonical bytes or refused. `write`: one value that only a writer sees. `hash`: two records, their hash, and a digest that is not the hash | 16.1 |
| `records/` | `records.json`: 62 events, each with the exact record and hash a writer must make, and two calls a writer must refuse. Four export files with these records | 16.2 |
| `actor/` | 6 cases | 16.3 |
| `chain/` | 37 cases. `base.jsonl` is the base of section 16 | 16.4 |
| `markers/` | 39 cases | 16.5 |
| `seals/` | 44 cases | 16.6 |
| `install-log/` | 29 cases | 16.7 |
| `exports/` | 29 cases, two of them over the logs of versions 0.5.4 and 0.11.1 in the fixtures of `AviaryKit` | 16.8 |
| `envelope.json` | `cases`: 12 bodies with the six values sent beside them. `prefixes`: what a key may sign | 16.9 |
| `signatures.json` | Every signature in these files with the message it is over | |
| `test-keys.json` | Two pairs of seal keys, private halves included | |

**The keys are test keys.** They are made from a text that stands in the generator, so everybody has
them. They protect nothing. Never use them outside these files, and never trust their key ids.

## A case

Each folder has a `cases.json`. A case names a file and the answer for it:

| Member | Meaning |
|---|---|
| `name`, `what` | A short name, and what was done to the log |
| `file` | The file, from this folder. Several cases can name one file |
| `policy` | The policy the verifier asks for: `hybrid` or `pq` |
| `not_an_export` | `true`: the reader refuses the file, and nothing is verified |
| `faults`, `warnings` | In the order of finding. `kind`; `count`; `seq` and `install_id` where the fault has that place |
| `losses` | The number of `loss` records for each `what`; a loss that names none counts under `""` |
| `sealed_through` | The last record under a valid seal. Absent when there is none |
| `records` | How many records were read |
| `deleted`, `fail_closed_off` | `true` when the log says so |
| `legacy` | `true` for a run made before the chain existed: no record has bytes, a hash or a link |
| `key_ids` | The keys the file brings along, where a person has to compare them |
| `actors` | What a reader shows for the actor of a record |

A `.jsonl` file is an export file and is always checked as an ended run. A `.json` file
beside it is what a verifier reads next to a database, for the cases no export can carry: the stored
bytes and hash of each record, the seals, the installation log, the keys, `live`, `now`,
`existing_runs`, and `install_log_complete`. Bytes are base64. A record there without `bytes` has none
in the database; it can still have its `hash` or its `prev_hash`. No other column is in the file, so
the check of the columns does not run.

The text that explains a fault is never part of an answer.

## records.json

`event` is what goes in. `attrs_json` and `blobs_json` are JSON texts, because they hold values that
no strict reader takes. `known_blobs` gives the SHA-384 of a blob, or why it is not known.
`store_open` says whether a blob store is there. `record` and `hash` must come out. `moved` names
the members of section 4.2 the record has, and `blobs_written` the content that moved to a blob.

A writer makes its own event ids and its own signatures. To compare bytes it takes the ids from here.

The records of the file `records/command-run.jsonl` are the events of section 7, which only the cluster
edition writes. The generator puts their attributes together, and the product's code makes the bytes.

## What repeats and what is verified

| Files | The check |
|---|---|
| All but `signatures.json` | Made again and compared byte for byte |
| `signatures.json` | Each signature is verified. ML-DSA-87 and ECDSA sign with random numbers, so no new signature has the same bytes |

The generator takes a signature from `signatures.json` when it is there and verifies. That is why the
seals inside the other files repeat. A new or changed message gets a new signature.

The answers are written by hand in the generator, from the contract. An answer of the code that
differs fails the test and is never written.

No Swift code decides these, so they are the contract's word alone: `refused` in `records.json`, and
the answers in `envelope.json`.

## How to use it

```sh
make vectors         # compare the Swift and the Go code with the files; new files go to .build/record-vectors
make vectors-write   # write them again after a wanted change, then compare
```

Both need the Swift build and Go, and no network. `scripts/check-vectors.sh go` runs the Go half alone.
`swift test` and `make test-go` run the comparison too.

## Depends on / used by

- Written and checked by `cli/aviary/Tests/AviaryCLITests/RecordVectors/`, which uses the daemon's
  store, the seal, the verifier and the export code of the product.
- [`record-vectors-go/`](../record-vectors-go/README.md) has the logs that only the Go code writes, made with the keys of
  `test-keys.json`.
- Read by the tests of the Go package [`go/record`](../../../go/record/README.md), which gives its own
  answers and compares them with these.

## Rules here

- Do not edit a file by hand. Change the generator and run `make vectors-write`.
- A change of a file that is there changes the format, or the verdict on logs that exist. Look at the
  difference before it is committed, and change the contract with it.
- `canonical.json`, `records.json` and the bodies hold odd characters on purpose. Read them with a
  strict reader; a text editor may repair them.

## Not finished

- The kind `restore-accepted` has no vector yet.
- The columns of a database have no vector, but for the `prev_hash` of a record without bytes.
