# aviary-verify

Checks one export file of an Aviary run, or of the log of a service (`odin-event/v1`). It is for somebody who was given such a file and has no Aviary:
it needs no daemon, no Mac and no network, and it writes nothing but its answer. On a Mac with Aviary,
`aviary verify --file` prints the same,
but for the last line when no `--key` is given: that program can ask the Mac for its keys.

## What is here

| File | Content |
|---|---|
| `main.go` | The options, the reading of the file, and the words of the answer |
| `main_test.go` | Answers, exit codes, the size limit, and files that try to control the terminal |

## How to use it

```sh
make build-go
.build/go/aviary-verify --file tests/fixtures/record-vectors/chain/base.jsonl
```

```
Run "run_01HZ0000000000000000000000"
  8 records, sealed through record 8
  the header says: verified_at "2025-12-17T19:33:20Z"
Keys in this file (compare with `aviary log keys`):
  sha384:a22c8be72a69ea365693a188e587f68a678ffb8846d14eb6bd2013154a5e3dfb3ad434346b8aa3752ed4576428bc4e76 (signed a valid seal)
  sha384:aae0c75b6d95a34bc66d6c217de9e5c802cd5cd40b74f77f16c83d1c2cbd93b468eb9581ff131201d3168a8680d804c8 (signed a valid seal)
Run "run_01HZ0000000000000000000000": no fault, but nobody has compared the keys: they must be the sender's
```

**The last line is the result, always. The keys above it are what makes it worth something.**
The file brings its own keys along, so anybody can write one that passes. Ask the sender for the ids that `aviary log keys` prints, over another way than the one the
file came. Then compare them, or name them: `--key <id> --key <id>`. The file must have exactly these.

Each key id stands there once. The keys that signed a valid seal come first; a key marked
`(signed no valid seal)` only stands in the file, and proves nothing. After 20 ids the rest is counted, and
then the last line says that not all of them are shown. In that case name the keys with `--key`.

A changed file, with the last record of the run rewritten:

```sh
.build/go/aviary-verify --file tests/fixtures/record-vectors/chain/last-summary-changed.jsonl
```

```
Run "run_01HZ0000000000000000000000"
  8 records, sealed through record 3
  fault: seal at record 8: the seal's head is not the record at its seq
  fault: unsealed-tail at record 4: records after the last seal
  fault: chain-head at record 8: the run-head entry's head is not the event at its headSeq: the event was changed or removed
  the header says: verified_at "2025-12-17T19:33:20Z"
Keys in this file (compare with `aviary log keys`):
  sha384:a22c8be72a69ea365693a188e587f68a678ffb8846d14eb6bd2013154a5e3dfb3ad434346b8aa3752ed4576428bc4e76 (signed a valid seal)
  sha384:aae0c75b6d95a34bc66d6c217de9e5c802cd5cd40b74f77f16c83d1c2cbd93b468eb9581ff131201d3168a8680d804c8 (signed a valid seal)
Run "run_01HZ0000000000000000000000": FAILED
```

| Exit status | Means |
|---|---|
| 0 | No fault, and the keys are the ones you named, if you named any. A deletion that a seal proves is here too |
| 65 | No fault, but the run is gone and nothing proves that it was deleted (`deleted, not proven`), or only the file says where the run begins |
| 70 | A fault, other keys, or the file cannot be read or is no export file |
| 64 | A wrong command line |

A status of 0 without `--key` does not say whose log it is. It never says which run it is: a script should
name the keys and compare the run in the first line with the one it means. `--policy pq` asks for the ML-DSA-87 signature alone. The words
after a fault's place explain it to a person and can change.

For the log of a service the first and the last line begin with `Stream of a service` in place of `Run`. A note says how many
records are relayed, which are the word of another system. The program on a Mac does not know this schema and finds a fault.

A file whose header says that the first records of the run are gone is checked from there on. A note says from which record,
the last line says `only from record N on`, and the status is 65: only the file says so.

## Depends on / used by

Uses the package [`record`](../../README.md) and the standard library of Go. Nothing starts it.

## Rules here

- The file was written by somebody else. Every text from it goes through `record.Quote` before it is
  printed: in quotes, with escapes, cut at 64 characters. A list ends after 20 entries with the number of the
  others. So the file cannot control the terminal or write an answer of its own.
- The last line is the result. What the header says beside the checked values is shown as a claim.
- A file may have at most 1 GiB, and must be an ordinary file. It is read into memory.
  One hostile line can take 1.4 GiB more, and a hostile file of 1 GiB some minutes.
- An answer that could not be printed ends with 70.

## Tests

```sh
cd go/record && GOWORK=off go test ./cmd/...
```

## Not finished

- The answer has no JSON form, and `aviary verify` has none either.
- There is no option for the run you expect. The library has it: `Export.Trusted`.
- It is not part of a release yet. Section 13 of [the contract](../../../../docs/record-contract.md)
  says what no check of a file can find.
