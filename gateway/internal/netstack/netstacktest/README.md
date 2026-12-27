# netstacktest

Runs a network stack inside a test process. A datagram socket pair stands in for the VM's network
device and a small gVisor stack stands in for the guest.

## What is here

| Path | Content |
|---|---|
| `netstacktest.go` | `SocketPair`, `Start` and the `Guest` |
| `frames.go` | Builders for Ethernet, ARP, DHCP, UDP and TCP frames |

## How to use it

From [the gateway tests](../gateway_test.go):

```go
gu := netstacktest.NewGuest(t, far)
```

`Start(t, install)` gives a running stack and the guest's end of its socket.

## Depends on / used by

- Uses `internal/netstack` and gVisor.
- Used by the tests of `internal/netstack` and `cmd/av-netstack`.

## Rules here

- Test code only. Nothing in the product imports it.

## Tests

It has no tests of its own. Run its users:

```sh
cd gateway && go test ./internal/netstack ./cmd/av-netstack
```
