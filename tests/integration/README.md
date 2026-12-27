# integration

Tests that run the product's parts against the real Virtualization framework of the Mac.

## What is here

| Path | Content |
|---|---|
| [`runner/`](runner/README.md) | `aviary-integration`, the program that runs the scenarios |
| `.gitkeep` | Placeholder |

## How to use it

```sh
swift run aviary-integration --list                        # boots nothing
AVIARY_ALLOW_VM=1 make test-integration SCENARIO=smoke     # boots a VM
```

`make test-integration` rebuilds the Go helpers, builds the runner and signs it ad hoc with the
daemon's entitlements. A VM cannot start without that signature.

## Depends on / used by

- The runner is the `aviary-integration` target of [`Package.swift`](../../Package.swift).
- The `m1` to `m4` integration targets of the [Makefile](../../Makefile) run groups of scenarios.

## Rules here

- `make test` never boots a VM.
- A booting scenario refuses without `AVIARY_ALLOW_VM=1`.
- Data goes under `~/Library/Caches/`, never into the real Aviary folders.

## Tests

```sh
swift test --filter '^AviaryIntegrationRunnerTests\.'   # the runner's own checks, no VM
```
