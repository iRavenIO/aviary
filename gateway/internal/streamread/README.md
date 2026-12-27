# streamread

The bounded readers the model decoders share: a strict one-pass JSON lexer and a reader for
server-sent events.

## What is here

| Path | Content |
|---|---|
| `json.go` | `Lexer` and `Limits` |
| `sse.go` | `SSE` and its `Sink` |
| `*_test.go` | Unit and fuzz tests |

## How to use it

```sh
cd gateway && go doc ./internal/streamread
```

`NewLexer(data, limits)` walks a document; `SSE.Feed(bytes, sink)` takes a stream in pieces.

## Depends on / used by

- Uses the Go standard library only.
- Used by `anthropic`, `openai` and `fold`.

## Rules here

- Every byte is untrusted.
- Each caller passes its own limits.

## Tests

```sh
cd gateway && go test ./internal/streamread
```

Fuzz one target:

```sh
cd gateway && go test ./internal/streamread -run '^$' -fuzz '^FuzzLexer$' -fuzztime 30s
```
