# vsock

The guest's vsock transport: the guest listens on the channel ports and only the host's CID passes
the peer check.

## What is here

| Path | Content |
|---|---|
| `vsock.go` | `ChannelPorts`, `IsHost`, `KernelBind`, `Listener` |
| `*_test.go` | Tests with stand-in listeners |

## How to use it

```sh
cd guest/linux && go doc ./internal/vsock
```

`Listener(KernelBind)` gives the function that opens one port.

## Depends on / used by

- Uses `proto` and `github.com/mdlayher/vsock`.
- Used by `cmd/aviary-guest`, and by the tests of the A1 probe.

## Rules here

- Every channel port is below 1024, so only root can bind it in the guest.
- Every CID other than the host's is refused, the guest's own and loopback included.

## Tests

```sh
cd guest/linux && go test ./internal/vsock
```
