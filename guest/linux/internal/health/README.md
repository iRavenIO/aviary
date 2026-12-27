# health

The guest's integrity check: it compares checksums of loaded system files over time and watches
the kernel log.

## What is here

| Path | Content |
|---|---|
| `health.go` | `Report`, `Reporter` and the kinds of report |
| `health_on.go` | The loop, with the tag `aviary_health` |
| `health_off.go` | `Start` that does nothing, without the tag |
| `*_test.go` | Tests for both builds |

## How to use it

```sh
cd guest/linux && go doc ./internal/health
```

Only `aviary-guest-health` carries the loop; `make build-go` builds it beside the normal binary.

## Depends on / used by

- Uses the standard library only.
- Used by `cmd/aviary-guest`.

## Rules here

- Reports go to the console only.
- Without the tag, `Start` does nothing.

## Tests

```sh
cd guest/linux && go test ./internal/health
```

The loop's tests need the tag:

```sh
cd guest/linux && go test -tags aviary_health ./internal/health
```
