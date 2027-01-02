# cmd

One directory per program of the gateway. Each `main.go` reads flags, opens the descriptors it
inherited and calls a package in [internal](../internal/README.md).

## What is here

| Path | Content |
|---|---|
| `av-netstack/` | [The network stack of one VM](av-netstack/README.md) |
| `av-proxy/` | [The HTTP and TLS proxy of one run](av-proxy/README.md) |
| `av-injector/` | [The credential injector of one run](av-injector/README.md) |
| `av-line/` | [The end of the Mac line in a keeper pod](av-line/README.md) |
| `av-registry/` | [The container image cache](av-registry/README.md) |

## How to use it

Build all five, from the repository root:

```sh
make build-go
```

## Depends on / used by

- Used by the daemon, which starts them, and by `project.yml`, which copies them into the app.

## Rules here

- On a Mac the first three take only inherited descriptors and open no listening socket. In a
  cluster's keeper pod they use named sockets ([podmode](../internal/podmode/README.md)). `av-registry`
  listens on a loopback address.
- Each has a sandbox profile in [sandbox](../../sandbox).

## Tests

```sh
cd gateway && go test ./cmd/...
```
