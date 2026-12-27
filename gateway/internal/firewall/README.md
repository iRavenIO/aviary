# firewall

The run's block list by IP address and by country. `av-injector` asks it after the dial guard
passed an address and before it dials.

## What is here

| Path | Content |
|---|---|
| `firewall.go` | `Set` (sorted ranges, binary search) and `Builder` |
| `firewall_test.go` | Tests |

## How to use it

```sh
cd gateway && go doc ./internal/firewall
```

A `Builder` takes the ranges part by part, as they arrive in `block-ranges` frames; `Set.Check(addr)`
answers whether the address is blocked and why.

## Depends on / used by

- Uses `internal/wire`.
- Used by `internal/inject`.

## Rules here

- The builder refuses a part that is out of order, overlaps or is unsorted.
- The daemon cuts country ranges around address ranges, so an address rule names the reason.
- It is kept apart from `netcheck`, which is a copy shared with the image builder.

## Tests

```sh
cd gateway && go test ./internal/firewall
```
