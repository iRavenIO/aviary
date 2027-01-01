# anthropic

The adapter that turns traffic of the Anthropic Messages API into trace events. `av-proxy` feeds it
a copy of each request and answer.

## What is here

| Path | Content |
|---|---|
| `adapter.go`, `limits.go` | Which requests it decodes, and its bounds |
| `decoder.go`, `normalise.go`, `sse.go` | The decoder, request hashing and the answer stream |
| `sizes.go` | Sizes of the parts of a request (context split) |
| `taskend.go` | The end of a background task, as the harness tells it to the model |
| `foldstate.go` | What the turn fold needs from the decoder |
| `*_test.go` | Unit, fuzz and benchmark tests |
| `testdata/` | Recorded requests and answers for the tests |

## How to use it

```sh
cd gateway && go doc ./internal/anthropic
```

`NewAdapter(emit)` returns the adapter; `Start` opens one call, then feed it the request and the
answer.

## Depends on / used by

- Uses `internal/httpcanon`, `internal/streamread` and `internal/wire`.
- Used by `internal/proxy` and `internal/fold`.

## Rules here

- Every byte is untrusted: a bounded, strict, one-pass reader, no tree.
- It never guesses. What it does not know gives one "unrecognized" note and no event.
- The events follow the [trace contract](../../../docs/trace-contract.md).
- The trace sees the original request, also when the fold changed what was sent.

## Tests

```sh
cd gateway && go test ./internal/anthropic
```

Fuzz one target:

```sh
cd gateway && go test ./internal/anthropic -run '^$' -fuzz '^FuzzStream$' -fuzztime 30s
```
