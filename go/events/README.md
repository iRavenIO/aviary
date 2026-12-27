# events

A Go library that makes the event rows of a run from what the gateway helpers send: model steps,
exchanges, connections and alerts, with the captured bodies joined to their exchange. It is for the
keeper of a cluster run, and gives the rows the Mac gives, so a Timeline reads the same.

## What is here

| File | Content |
|---|---|
| `events.go` | `Maker`, `Row`, `Loss` and the event of each kind of record |
| `join.go` | The joining of captured parts, and `Spool`, where their bytes go |
| `events_test.go` | The same rows as the Swift code, from `tests/fixtures/event-vectors` |

## How to use it

```go
maker := events.NewMaker(newSpool) // newSpool gives a file for one captured part
rows, err := maker.Record(events.Proxy, frame)
for _, row := range rows {
	event, err := row.Event() // for record.Writer, after the run, the number and the hash are set
	_, _ = event, err
}
```

After a call, `Dropped` and `Unstored` say how many parts were lost; `Loss` makes the row for them.

## Depends on / used by

- [`go/record`](../record/README.md). Nothing uses this library yet; the keeper will.

## Rules here

- Everything a helper sends is guest-controlled. It goes into attributes and cut summaries only.
- The limits are those of `daemon/aviaryd/Gateway/RecordSink.swift`. Change both together and write
  the vectors again.

## Tests

```sh
cd go/events && GOWORK=off go test ./...
```

The rows are written by the Swift code:
`AVIARY_WRITE_VECTORS=1 swift test --filter '^AviaryGatewayTests\.EventVectorTests/'`.

## Not finished

- Rows the daemon makes itself (a run's life, notices, browser steps, port states) are not here. The
  browser and ports are not offered on a cluster yet.
- Drop counters and the connection and exchange tables are not events and are the keeper's to store.
