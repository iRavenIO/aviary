# agent

The session of `aviary-guest` with the host: it serves the vsock ports, says hello, sends a
heartbeat every 2 seconds, runs the control messages and streams step output.

## What is here

| Path | Content |
|---|---|
| `agent.go` | The session, the port handling and the build messages |
| `control.go` | The control connection and the run messages |
| `info.go` | What hello reports about the guest |
| `siftsend.go` | Sends a Sift report to the host |
| `sshsend.go` | Sends an SSH agent request to the host |
| [`agenttest/`](agenttest/README.md) | Stand-in listeners for tests |
| `*_test.go` | Session, run, access, browser and container tests |

## How to use it

```sh
cd guest/linux && go doc ./internal/agent
```

`New(Config)` makes the agent and `Serve` runs it over one listener per port.

## Depends on / used by

- Uses `run`, `proto`, `provision`, `clean`, `manifest`, `browser` and `sshgate`.
- Used by `cmd/aviary-guest`, and by the tests of `cmd/aviary-a1probe/probe`.

## Rules here

- The guest listens and the host connects in. A peer that is not the host is refused.
- Each port takes one host connection at a time.
- A build VM refuses run messages and a run VM refuses build messages, with the status "refused".
- A message that `proto` does not know closes the connection.

## Tests

```sh
cd guest/linux && go test ./internal/agent
```
