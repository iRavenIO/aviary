# av-registry

A pull-through cache for container images. It serves the read side of the OCI distribution API on a
loopback address and fetches what it lacks from Docker Hub. One process serves every run.

## What is here

| Path | Content |
|---|---|
| `main.go` | Flags, listener, shutdown |
| `main_test.go` | Tests of the program |

## How to use it

To try it with a throwaway cache folder (a pull through it needs the network):

```sh
cd gateway && go run ./cmd/av-registry -root "$(mktemp -d)"
```

It prints `listening <addr>`. Other flags: `-listen`, `-max-blob-bytes`, `-min-free-bytes`. The
default free space it keeps on the cache volume is 10 GiB, the default blob limit 8 GiB.

## Depends on / used by

- Uses `internal/regcache`.
- Used by the daemon
  ([RegistryHelper.swift](../../../daemon/aviaryd/Gateway/RegistryHelper.swift)).

## Rules here

- A run reaches it as `registry.aviary.internal`, only while its policy allows the registry.
- One JSON log line per request on standard error. Exit status 0 on SIGTERM or SIGINT, 1 on a
  runtime failure, 2 on bad flags.
- [Sandbox profile](../../../sandbox/registry.sb).

## Tests

```sh
cd gateway && go test ./cmd/av-registry
```
