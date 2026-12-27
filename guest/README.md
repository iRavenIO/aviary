# guest

The code that runs inside a run's VM or a build VM. The daemon on the Mac (`aviaryd`) is on the other
side of the vsock connections; the guest trusts nothing it cannot read exactly.

## What is here

| Path | Content |
|---|---|
| [`linux/`](linux/README.md) | The Go module of `aviary-guest`, the guest agent of a Linux VM |

Linux is the only guest in the tree today.

## How to use it

Build the guest binary with the other Go programs, from the repository root:

```sh
make build-go
```

The Linux Arm64 binaries go into `.build/go`: `aviary-guest`, and `aviary-guest-health`, which is built
with the tag `aviary_health`.

## Depends on / used by

- The wire format has two sides: [`linux/internal/proto`](linux/internal/proto/README.md) here, and
  [`shared/AviaryKit/Sources/AviaryKit/Guest`](../shared/AviaryKit/Sources/AviaryKit/Guest) in Swift.
- The image builder puts the binary and its systemd unit into the base image.

## Tests

```sh
cd guest/linux && go test ./...
```
