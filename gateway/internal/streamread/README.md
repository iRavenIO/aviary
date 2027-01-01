# streamread

The bounded readers the model decoders share: a strict one-pass JSON lexer, a reader for
server-sent events and one for compressed request bodies.

## What is here

| Path | Content |
|---|---|
| `json.go` | `Lexer` and `Limits` |
| `sse.go` | `SSE` and its `Sink` |
| `body.go` | `Coding` and `Open`: a request body sent with gzip, zstd or brotli, with a limit on what it opens to. `Window`: the memory it needs for that |
| `*_test.go` | Unit and fuzz tests |

## How to use it

```sh
cd gateway && go doc ./internal/streamread
```

`NewLexer(data, limits)` walks a document; `SSE.Feed(bytes, sink)` takes a stream in pieces.

## Depends on / used by

- Uses `github.com/klauspost/compress/zstd` and `github.com/andybalholm/brotli`: the Go standard library opens neither.
- Used by `anthropic`, `openai`, `fold` and `proxy`.

## Rules here

- Every byte is untrusted.
- Each caller passes its own limits.
- `Open` fails where another program could read something else: a second member or frame, bytes after the end, a wrong
  checksum. `Coding` fails for two encodings and for one that is not known. The model check then refuses the request.
- A zstd body is one frame with a window of 8 MiB at most (RFC 9659).

## Tests

```sh
cd gateway && go test ./internal/streamread
```

Fuzz one target:

```sh
cd gateway && go test ./internal/streamread -run '^$' -fuzz '^FuzzLexer$' -fuzztime 30s
```
