# sniff

Identifies a guest stream from its first bytes: plain HTTP, a TLS ClientHello with its server name,
or something else.

## What is here

| Path | Content |
|---|---|
| `sniff.go` | `Sniff` and `Classify` |
| `sniff_test.go`, `fuzz_test.go` | Unit and fuzz tests |

## How to use it

```sh
cd gateway && go doc ./internal/sniff
```

`Sniff(conn, timeout)` reads at most `MaxPrefix` bytes and returns the kind and the bytes read.

## Depends on / used by

- Uses `internal/tlsmint`.
- Used by `internal/proxy`.

## Rules here

- It reads a bounded prefix and waits a bounded time.
- It refuses any ClientHello it cannot read exactly: split or oversized records, extra bytes, a
  missing or bad server name, encrypted ClientHello.

## Tests

```sh
cd gateway && go test ./internal/sniff
```

Fuzz one target:

```sh
cd gateway && go test ./internal/sniff -run '^$' -fuzz '^FuzzSniff$' -fuzztime 30s
```
