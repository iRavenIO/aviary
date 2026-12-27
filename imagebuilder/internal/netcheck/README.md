# netcheck

The dial guard of the image builder: it checks the real address of every outbound connection just
before the connection is made.

## What is here

| Path | Content |
|---|---|
| `netcheck.go` | The blocked ranges and the guard |
| `netcheck_test.go` | Tests |

## How to use it

The guard refuses the addresses that are always blocked, the private ranges and the Mac's own
addresses, which it reads again at each connect.

```sh
cd imagebuilder && go doc ./internal/netcheck
```

## Depends on / used by

- Used by `cmd/avx-imagebuilder`, which hands it to `internal/fetch` as the dialer.

## Rules here

- A build has no project, so there is no private address exception.
- No address form that reaches a private range is let through.

## Tests

```sh
cd imagebuilder && go test ./internal/netcheck
```
