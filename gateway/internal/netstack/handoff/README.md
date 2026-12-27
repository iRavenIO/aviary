# handoff

How `av-netstack` hands one TCP stream to `av-proxy`: it makes a socket pair, sends one end over a
Unix socket with a small header, and copies the guest's bytes through the other.

## What is here

| Path | Content |
|---|---|
| `handoff.go` | `Header`, `Sender`, `Receive` |
| `handoff_test.go` | Unit and fuzz tests |

## How to use it

```sh
cd gateway && go doc ./internal/netstack/handoff
```

The sender calls `NewSender(conn).Open(header)`; the receiver calls `Receive(conn)`.

## Depends on / used by

- Uses `internal/policy`.
- Used by `cmd/av-netstack`, `internal/netstack` and `internal/proxy`.

## Rules here

- A message is a two-byte length and the header, with exactly one descriptor.
- The header holds `AVNS`, a version, the connection id, IPv4 address, port and name.
- The receiver answers each whole message with one acknowledgement byte (0x06). The sender keeps its
  copy of the descriptor until then, because macOS can drop a socket closed while in flight.
- Any other byte breaks the channel. The package imports no network stack.

## Tests

```sh
cd gateway && go test ./internal/netstack/handoff
```

Fuzz one target:

```sh
cd gateway && go test ./internal/netstack/handoff -run '^$' -fuzz '^FuzzUnmarshal$' -fuzztime 30s
```
