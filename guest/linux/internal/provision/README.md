# provision

Runs the build steps of a build VM: each step runs with `/bin/bash -euo pipefail` as root in `/root`,
with the build's environment, and streams its output.

## What is here

| Path | Content |
|---|---|
| `provision.go` | `Runner`: one step, its timeout and output |
| `command.go` | `Command`, the real runner for other packages |
| `ca.go` | Installs a CA certificate |
| `network.go` | Waits for the network |
| `*_test.go` | Tests |

## How to use it

```sh
cd guest/linux && go doc ./internal/provision
```

`Runner.Run` runs one `ProvisionStep` and returns a `Result`.

## Depends on / used by

- Uses `proto`, `clean` and `disk`.
- Used by `agent` and `cmd/aviary-guest`.

## Rules here

- A step's timeout kills its whole process group.
- The environment of a step comes from the build, not from the guest agent.

## Tests

```sh
cd guest/linux && go test ./internal/provision
```
