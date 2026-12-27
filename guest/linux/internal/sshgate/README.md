# sshgate

The SSH gate of the guest: the host reaches an `sshd` over one vsock connection per SSH connection.
The guest listens on no TCP port.

## What is here

| Path | Content |
|---|---|
| `sshgate.go` | `Gate`, its config and `sshd` start |
| `sshgate_test.go` | Tests with a fake runner |

## How to use it

```sh
cd guest/linux && go doc ./internal/sshgate
```

`Configure` takes the run's SSH settings; `Serve` joins one connection to a new `sshd -i`.

## Depends on / used by

- Uses `proto`.
- Used by `agent` and `run`.

## Rules here

- `sshd` runs as root and is started for one connection only.
- Only root can change its config and authorized key.

## Tests

```sh
cd guest/linux && go test ./internal/sshgate
```
