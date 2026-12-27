# netstack

The body of `av-netstack`: one VM's network, served frame by frame with gVisor's network stack.

## What is here

| Path | Content |
|---|---|
| `netstack.go` | The stack, the addresses, `New` and `Serve` |
| `frame.go` | The filter every guest frame passes first |
| `gateway.go` | `Install`: synthetic DNS, hand-off of TCP streams, per VM limits |
| `counters.go`, `records.go` | Drop counters and the record queue |
| `*_test.go` | Unit and fuzz tests |
| `handoff/` | [Passing a stream to the proxy](handoff/README.md) |
| `netstacktest/` | [A test guest](netstacktest/README.md) |

## How to use it

```sh
cd gateway && go doc ./internal/netstack
```

`New(cfg)` makes the stack, `Install` adds the gateway, `Serve` runs it on the VM's datagram socket.
The VM is 192.168.127.2/24 and the gateway 192.168.127.1.

## Depends on / used by

- Uses `dnsgate`, `netcheck`, `handoff`, `wire`, gVisor and `gvisor-tap-vsock`.
- Used by `cmd/av-netstack` and `netstacktest`.

## Rules here

- Only ARP and IPv4 from the VM's own link and address pass. No fragments, no IPv6, no ICMP except
  to the gateway, no other IP protocol. Each drop is counted.
- From `gvisor-tap-vsock` it takes only the switch, the frame handling and DHCP: no DNS server, no
  forwarder, no NAT and no port forwarding.
- A full record queue drops the record and counts it, so a slow reader never stalls the stack.

## Tests

```sh
cd gateway && go test ./internal/netstack
```

Fuzz one target:

```sh
cd gateway && go test ./internal/netstack -run '^$' -fuzz '^FuzzClassifyFrame$' -fuzztime 30s
```
