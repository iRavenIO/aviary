# streamread

The bounded readers the model decoders share: a strict one-pass JSON lexer, a reader for
server-sent events and one for compressed request bodies.

## What is here

| Path | Content |
|---|---|
| `json.go` | `Lexer` and `Limits` |
| `sse.go` | `SSE` and its `Sink` |
| `body.go` | `Coding` and `Open`: a request body sent with gzip, with a limit on what it opens to |
| `*_test.go` | Unit and fuzz tests |

## How to use it

```sh
cd gateway && go doc ./internal/streamread
```

`NewLexer(data, limits)` walks a document; `SSE.Feed(bytes, sink)` takes a stream in pieces.

## Depends on / used by

- Uses the Go standard library only.
- Used by `anthropic`, `openai`, `fold` and `proxy`.

## Rules here

- Every byte is untrusted.
- Each caller passes its own limits.
- `Open` fails where another program could read something else: two encodings, a second member, bytes after the end, a
  wrong checksum. The model check then refuses the request. zstd and brotli are not opened.

## Tests

```sh
cd gateway && go test ./internal/streamread
```

Fuzz one target:

```sh
cd gateway && go test ./internal/streamread -run '^$' -fuzz '^FuzzLexer$' -fuzztime 30s
```
