# aviary-guest

The guest agent of a Linux VM. With no argument it serves the vsock channels; with a subcommand it is a
hook or a helper command. `--pod` is the first process of a pod instead of a VM. [The module README](../../README.md) lists the subcommands.

## What is here

| Path | Content |
|---|---|
| `main.go` | Argument dispatch, start-up, wiring of the agent to the real system |
| `transport.go`, `transport_linux.go` | Connects the vsock listener; only a Linux build has one |
| `*_test.go` | Tests of dispatch, `request`, Sift and the transport |

## How to use it

```sh
cd guest/linux && go run ./cmd/aviary-guest --version
```

On a system other than Linux, a start with no argument ends with "this build has no vsock listener".

## Depends on / used by

- Uses the packages `agent`, `browser`, `clean`, `clock`, `disk`, `health`, `hook`, `manifest`, `pod`, `proto`,
  `provision`, `rosetta`, `run`, `sift` and `vsock` of [`internal/`](../../internal/README.md).
- The image builder installs it as `/usr/local/libexec/aviary-guest`.

## Rules here

- A hook runs as the agent's user, so it is matched before any root-only setup.
- `hook sift`, `hook sift-rewrite` and `hook report-mode` exit 0 for every outcome. A prompt hook that
  exits 2 would block every prompt of the agent.
- A failure in start-up work (disk, Rosetta, links) goes to the console and the guest goes on, because
  the host needs the channels to learn what happened.
- The version is stamped by the Makefile and stays fixed, so a release does not make base images stale.

## Tests

```sh
cd guest/linux && go test ./cmd/aviary-guest
```

`transport_linux_test.go` runs only on Linux.
