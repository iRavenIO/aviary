# probe

The attempts of `aviary-a1probe`. The vsock calls go through the `Net` interface, so the same attempts
run on a Mac against fakes.

## What is here

| Path | Content |
|---|---|
| `probe.go` | The attempts and their verdicts |
| `probe_test.go` | The attempts against a fake network |

## How to use it

```sh
cd guest/linux && go doc ./cmd/aviary-a1probe/probe
```

## Depends on / used by

- Uses `internal/proto`. Its tests also use `github.com/mdlayher/vsock`, `internal/agent`,
  `internal/agent/agenttest` and `internal/vsock`.
- Used by `cmd/aviary-a1probe`.

## Rules here

- The probe passes only when every attempt is refused.
- A result that proves nothing is reported as such, not as a pass.

## Tests

```sh
cd guest/linux && go test ./cmd/aviary-a1probe/probe
```
