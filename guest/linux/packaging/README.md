# packaging

The systemd unit that starts `aviary-guest` in the VM, and a test of it.

## What is here

| Path | Content |
|---|---|
| `aviary-guest.service` | The unit: runs `/usr/local/libexec/aviary-guest` as root, restarts it |
| `unit_test.go` | Reads the unit and checks its settings |

## How to use it

The image builder takes the unit with its `-unit` flag when it makes the seed of a base image.

## Depends on / used by

- Used by `imagebuilder/cmd/avx-imagebuilder` and the daemon's base image code.
- The binary it starts is built from [`cmd/aviary-guest`](../cmd/aviary-guest/README.md).

## Rules here

- The unit starts after `systemd-tmpfiles-setup`, which empties `/tmp` at boot. A guest that started
  earlier lost its work files mid-run.
- It needs no network, because the guest serves vsock only.
- It writes to the console, so a crash leaves a trace.

## Tests

```sh
cd guest/linux && go test ./packaging
```
