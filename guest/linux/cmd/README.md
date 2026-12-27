# cmd

The programs of the guest module. Both are built for Linux Arm64.

## What is here

| Path | Content |
|---|---|
| [`aviary-guest/`](aviary-guest/README.md) | The guest agent, and its hooks and helper commands |
| [`aviary-a1probe/`](aviary-a1probe/README.md) | A test that no unprivileged process can use the guest channels |

## How to use it

From the repository root:

```sh
make build-go
```

The target builds `./cmd/...` of this module into `.build/go`. `aviary-a1probe` has a build tag, so this
build leaves it out.

## Depends on / used by

The programs use the packages in [`internal/`](../internal/README.md).

## Tests

```sh
cd guest/linux && go test ./cmd/...
```
