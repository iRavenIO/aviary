# netcheck

The dial guard. It checks the real address of an outbound connection just before it is made.

## What is here

| Path | Content |
|---|---|
| `netcheck.go` | `Guard`: the always blocked ranges, private ranges and the Mac's own addresses |
| `netcheck_test.go` | Unit tests |
| `same_test.go` | Fails when this copy differs from the image builder's |

## How to use it

```sh
cd gateway && go doc ./internal/netcheck
```

`Guard.Check(addr)` refuses a blocked address; `Guard.DialContext` applies it while dialing.

## Depends on / used by

- Uses the Go standard library only.
- Used by `inject`, `policy`, `wire`, `netstack` and `cmd/av-netstack`.

## Rules here

- Private ranges are refused unless the project opens them with `allowPrivate`.
- The Mac's own addresses are read again at each connect.
- Everything below the package clause must stay identical to
  [imagebuilder/internal/netcheck](../../../imagebuilder/internal/netcheck). Edit both.

## Tests

```sh
cd gateway && go test ./internal/netcheck
```
