# record

A Go library that reads, writes and checks the records of an Aviary log, and the program
[`aviary-verify`](cmd/aviary-verify/README.md) on top of it. The log is evidence of what happened in a
run, so its bytes are fixed by [the record contract](../../docs/record-contract.md). The Mac's daemon
does the same work in Swift. This library shares no code with it, and both give the same answers to the
same [vectors](../../tests/fixtures/record-vectors/README.md).

**The keys in an export file are a claim of the file.** Anybody can write a whole log and sign it with
keys of his own. A verdict says something about a sender only when the key ids came from somewhere else.

## What is here

| File | Content | Contract |
|---|---|---|
| `doc.go` | The package comment | |
| `value.go` | `Value`: one JSON value, and the order of names | 2 |
| `parse.go` | `Parse`, the strict reader; `ParsePlain`, for attributes a program sends | 2 |
| `write.go` | `Canonical` and `Plain`: the bytes of a value | 2 |
| `hash.go` | `HashOf` for the chain, `DigestOf` for content | 3 |
| `event.go` | `Event.Make`: the record of an event, and what moves to a blob | 4 |
| `service.go` | `ServiceEvent.Make`: the record of a service about its own acts | 4.6 |
| `actor.go` | `Actor`: who caused an event, and how it is shown | 5 |
| `forms.go` | The attributes of markers, losses and notes | 6 |
| `record.go` | `Read`: a stored record | 4, 10 |
| `chain.go`, `fault.go` | `Chain`: the check of the records alone, and the faults | 3, 6, 11 |
| `key.go` | `PublicKey`, `Keys` and `Signer`: ML-DSA-87 and P-384 | 8 |
| `signed.go` | `Sign` and `Open`, with the closed list of prefixes | 8, 12.1 |
| `seal.go` | `Seal` | 8 |
| `install.go` | `InstallEntry`, and the check of the installation log | 9, 11 |
| `verify.go` | `Log.Verify`: the whole verdict. `Log.Begin` is for a run whose first records are gone; `Verdict.From` says it | 11 |
| `export.go` | `ReadExport`, `Export.Trusted`, `Export.TrustedService`, `Export.Verify`, `ExportContent.Write` | 10 |
| `envelope.go` | `Envelope`: what a keeper of logs is sent beside a body | 12 |
| `store.go` | `Store`: what a log is kept in, as the writer sees it | |
| `writer.go` | `Writer`: runs, events, markers, losses, the end of a run | 3, 4, 6 |
| `sealing.go` | When a seal is made, what is checked before it, and what happens without keys | 8.1 |
| `installation.go` | The entries of the installation log, deletion, check and export of a run | 9, 10 |
| [`cmd/`](cmd/README.md) | The program | |
| `vectors_test.go` | Every vector with its whole answer | 16 |
| `service_test.go` | The vectors that this module writes, the limits of a service's record, what a runtime may say | 4.1, 16.10 |
| `change_test.go` | 3,000 changed export files, and the comparison with the Swift program | 13 |
| `verify_test.go`, `review_test.go` | Attacks on seals, tombstones, keys and prefixes; limits and cost | 8 to 13 |
| `record_test.go`, `chain_test.go`, `fuzz_test.go` | Rules beside the vectors, and fuzz tests | |
| `writer_test.go`, `memstore_test.go` | The writer over a store in memory: the vectors again, a failure at each step, changed histories | 3 to 9 |

## How to use it

```go
made, err := event.Make(true) // true: a blob store is open
if err != nil {
	return err // the event is lost: write a Loss, or refuse the act
}
// Keep every made.Moved, store made.Bytes, and give made.Hash to the next event as Prev.

export, err := record.ReadExport(data)
if err != nil {
	return err // not an export file; nothing was checked
}
// The run and the key ids are the ones you expect. They come from somewhere else than the file.
verdict, ok := export.Trusted(record.PolicyHybrid, run, mlDSAKeyID, ecdsaKeyID)
if !ok {
	return fmt.Errorf("this is not the good log of %s: %v", run, verdict.Faults)
}
if verdict.Deleted {
	// A seal proves that the run was deleted. Nobody can say any more what was in it.
}
```

A service that is no run logs its own acts (section 4.6 of the contract):

```go
made, err := record.ServiceEvent{DeviceID: sender, EventID: id, Stream: stream, Seq: seq, Prev: prev,
	Ts: now, SeenTs: now, Action: "user.sign-in", Outcome: "ok", Trust: record.TrustService, Source: "sign-in"}.Make()
// Store made.Bytes, and give made.Hash to the next one as Prev. Seal the newest hash with record.Seal.

verdict, ok := export.TrustedService(record.PolicyHybrid, stream, mlDSAKeyID, ecdsaKeyID)
// verdict.Relayed records are the word of another system.
```

A program that writes a log uses a `Writer` over a store, such as
[`go/recordsqlite`](../recordsqlite/README.md):

```go
w, err := record.NewWriter(ctx, record.WriterOptions{Store: store, Keys: keys}) // keys: func() ([]record.Signer, error)
err = w.NewRun(ctx, run)
_, err = w.Start(ctx, run, record.Start{HeartbeatSeconds: 60}, actor)
_, err = w.Append(ctx, run, event)     // refused: the act must not happen
_, err = w.Observe(ctx, run, event)    // it has happened: what cannot be recorded becomes a loss
_, err = w.Heartbeat(ctx, run)         // the caller has the timer; every fifth one is sealed
_, err = w.End(ctx, run, record.End{State: "completed"})
exported, err := w.Export(ctx, run, file, false)
```

`go doc -all .` in this directory shows every function.

## Depends on / used by

- Depends on the standard library of Go only. `crypto/mldsa` is there since Go 1.27.
- **The module stands outside `go.work`.** Others fetch it by itself, so it is built, tested and checked
  by itself too: with `GOWORK=off` and the Go version of its own `go.mod`. A version of 1.27 in `go.work`
  would hold for every module there, and the programs of the product stay on theirs. `GO_ALONE` in the
  [`Makefile`](../../Makefile) names it. `make build-go`, `make test-go` and `make lint-go` do the rest.
- `aviary-verify` and [`go/recordsqlite`](../recordsqlite/README.md) use it. The part of Aviary that runs on
  a cluster uses it. The store on SQLite is a module of its own, so that a reader of logs does not fetch SQLite.

## Rules here

- `encoding/json` must not read or write a log. It repairs text that is not UTF-8, lets the last of two
  equal names win and ignores the case of names. The tests use it to read the vectors and to compare.
- The contract decides, not the Swift code. A change of an answer needs a change of the contract and of
  the vectors.
- Nothing is repaired. A text or an event that breaks a rule is refused with an error, or is a fault.
- Every limit of size and depth holds before the text is read. No input may end the program.
- A new case or file in the vectors fails the tests until a test names it.

- Nothing in the package trusts a key that came along with the data, and no signature is accepted for
  another prefix than the one the caller asked for.
- Cost grows with the size of a log and never with its square, also when a stranger wrote the file. For this
  a seal has at most 65,536 bytes and 16 signatures.
- **Memory is not bounded as tightly.** One line of 16 MiB that is no record can take 1.4 GiB while it is
  read, and a file is held in memory as a whole. A program that takes files from strangers on a small
  machine should set its own limit for the size of a file.
- `Verify` says that a file fits together, `Trusted` that it is the log you meant. The zero `Verdict` does not
  pass.
- **A seal signs only what the writer checked or wrote.** Before each one the writer reads back the records
  since the newest seal of its keys. Behind the end of a run it signs only its own late records. What
  somebody else put there is signed by `Reseal` and `Export` alone, because a person asked for them.
- A missing seal never stops the log. The log says that there is none and why, and `WriterOptions.Unsealed`
  is told. An error of the store does stop it: the caller must then stop what it cannot record.
- The writer does not repair the clock. A step back stands in the log, and a step forward of more than two and
  a half heartbeats is a `heartbeat-gap`.

## Tests

```sh
cd go/record
export GOWORK=off
go test ./...
go test -run '^$' -fuzz '^FuzzExport$' -fuzztime 60s -fuzzminimizetime 1s .
```

The other fuzz targets are `FuzzSeal`, `FuzzParse`, `FuzzRoundTrip` and `FuzzChain`.

One test gives 4,000 changed files and every export file of the vectors to `aviary-verify` and to the Swift
program, and compares the answers. It
needs macOS and a built `aviary`, and is left out without this variable. The program runs with an empty
home folder and may not use the network, write, or read the data of an installed Aviary:

```sh
swift build
AVIARY_VERIFY_PROGRAM="$PWD/../../.build/debug/aviary" go test -run TestSwiftGivesTheSameAnswers -v .
```

## Not finished

- No marks: the newest sealed heads are not kept outside the store. So somebody who can write
  the disk can take seals away, rewrite what followed the one he leaves, and the writer signs that. The place
  for them is named at the top of `sealing.go`.
- The writer has no store for bodies. `Blobs` is what it needs from one, and a deletion leaves the bodies to
  the caller.
- Nothing knows an event that was sent twice. Whoever takes events from a keeper has to see to that.
- The time between two heartbeats is not looked at, only their number.
- The `Writer` keeps runs only. A service chains what `ServiceEvent.Make` gives by itself, and signs with `Seal.Sign`.
- The columns of a database have no vector but `prev_hash`; `Stored.Compare` is tested here only.
- The forms of section 7 of the contract (`exec`, shells, files, control) have no functions of their own.
  An event takes their attributes as a `Value`.
- `make lint-go` runs `go vet` and `gofmt` here. golangci-lint 2.13 cannot read the packages of Go 1.27.
