# proto

The guest side of the vsock wire format: frames, messages, the events channel and the outbox that
sends unacknowledged events again after a reconnect. The Swift side is
[`AviaryKit/Guest`](../../../../shared/AviaryKit/Sources/AviaryKit/Guest).

## What is here

| Path | Content |
|---|---|
| `frame.go`, `json.go`, `limits.go` | Frames, the strict JSON reader, ports, sizes and `ProtocolNumber` |
| `control.go`, `mode.go`, `run.go` | Control and run messages |
| `events.go`, `outbox.go` | The events channel |
| `bulk.go`, `terminal.go`, `forward.go` | The framing of the other channels |
| `browser.go`, `sift.go` | Browser messages and Sift reports |
| `sshagent.go` | The SSH agent request and reply |
| `siftrules.json` | The rule names that a Sift report may carry |
| `*_test.go` | Fixture, fuzz and limit tests |

## How to use it

```sh
cd guest/linux && go doc ./internal/proto
```

The host reads the protocol number from hello and sends an older guest no more than its limits.

## Depends on / used by

- Uses the standard library only.
- Used by most packages of this module.

## Rules here

- The fixtures in [`tests/fixtures/vsock`](../../../../tests/fixtures/vsock) bind both sides: each one gives
  the
  same value or the same refusal in Go and in Swift.
- Everything from the host is hostile input: a length is checked before memory is reserved.
- A change of a message changes the protocol number (16 added the lean context keys, 17 the SSH agent frames, 18 disks that boot again,
  19 the agent's form).

## Tests

```sh
cd guest/linux && go test ./internal/proto
```
