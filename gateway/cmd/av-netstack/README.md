# av-netstack

The network stack of one VM. It answers the guest's ARP, DHCP, ICMP echo and DNS, and hands each
TCP stream to `av-proxy`.

## What is here

| Path | Content |
|---|---|
| `main.go` | Flags, start and stop, wiring of the stack, DNS gate and record channel |
| `main_test.go`, `agentmcp_test.go`, `blocked_test.go` | Tests of the program and its network modes |

## How to use it

The daemon starts it with inherited descriptors, so it is not run by hand. Check the build:

```sh
cd gateway && go run ./cmd/av-netstack --version
```

The daemon passes `--vm-fd`, `--proxy-fd`, `--control-fd`, `--record-fd` and `--mac`.

In a cluster's keeper pod it gets `--pair-dir` and the users of its peers in place of the
descriptors, beside `--mac`: see [podmode](../../internal/podmode/README.md).

## Depends on / used by

- Uses `internal/netstack`, `internal/netstack/handoff`, `internal/dnsgate`, `internal/netcheck`,
  `internal/policy` and `internal/wire`.
- Used by the daemon.

## Rules here

- It opens no file and no listening socket, so [its sandbox profile](../../../sandbox/netstack.sb) can
  deny file and network access.
- Exit status 0 after a stop message or SIGTERM; 1 when the VM link or a channel fails, the first
  message is not start, or the daemon that started it has gone.

## Tests

```sh
cd gateway && go test ./cmd/av-netstack
```
