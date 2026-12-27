# httpcanon

Reads HTTP requests from an untrusted stream into one canonical form and writes that form for the
next hop, so the injector reads exactly what the proxy checked.

## What is here

| Path | Content |
|---|---|
| `request.go`, `write.go`, `response.go` | Reading a request, writing it, reading and writing answers |
| `header.go`, `chunked.go`, `conn.go` | Headers, chunked bodies, facts about the connection |
| `h2.go`, `websocket.go` | HTTP/2 and WebSocket |
| `limits.go`, `reason.go` | Bounds and the named refusal reasons |
| `*_test.go` | Unit and fuzz tests |

## How to use it

```sh
cd gateway && go doc ./internal/httpcanon
```

`ReadRequest(reader, conn)` returns a `*Request` or a refusal with a reason.

## Depends on / used by

- Uses `internal/policy`.
- Used by `internal/proxy`, `internal/inject` and `internal/anthropic`.

## Rules here

- Every ambiguous request is refused with a named reason. The reasons are stable: they go into the
  400 body and the record.
- The package is pure: it opens no connection and starts no process.
- An encoded slash is allowed only in the narrow form described above.

## Tests

```sh
cd gateway && go test ./internal/httpcanon
```

Fuzz one target:

```sh
cd gateway && go test ./internal/httpcanon -run '^$' -fuzz '^FuzzReadRequest$' -fuzztime 30s
```
