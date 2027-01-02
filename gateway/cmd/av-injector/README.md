# av-injector

The credential injector of one run and its only outbound dialer.

## What is here

| Path | Content |
|---|---|
| `main.go` | Flags, descriptors, start of `inject.Server` |
| `signins.go` | Where the value of an agent's sign-in goes, out of the definitions in `--agents` (cluster only) |
| `memory_linux.go`, `memory_other.go` | No core file, and on Linux no dump, before a key is read in a pod |
| `upstream.go` | The product's way out: the guarded dial and the system's certificate roots |
| `upstream_standin.go` | Only with the build tag `aviary_standin`: a stand-in model in place of the network, for the integration runner |
| `given_test.go`, `memory_linux_test.go` | The files of a pod, and what an abort leaves behind |
| `main_test.go`, `upstream_test.go` | Tests of the program and of the dial and roots `serve` really uses |
| `product_test.go` | No command of the product links the stand-in, and `GOFLAGS` does not carry its tag |

## How to use it

The daemon starts it with inherited descriptors, so it is not run by hand. Check the build:

```sh
cd gateway && go run ./cmd/av-injector --version
```

The daemon passes `--proxy-fd`, `--control-fd`, `--record-fd` and `--run-id`.

In a cluster's keeper pod it gets `--pair-dir` and the users of its peers in place of the
descriptors, beside `--run-id`: see [podmode](../../internal/podmode/README.md).

`--given` names a folder there. When the run clones a private repository, the operator puts the login into it as
`files.git` (`name:token`); see [`clone.go`](../../internal/inject/clone.go). Each other file there is the value
of a given slot, under the slot's name: see [`given.go`](../../internal/inject/given.go). Names that begin with `..`,
which a mounted Secret has, are passed by; any other name ends the start.

## Depends on / used by

- Uses `internal/inject` and `internal/proxy` (the injector header and channel).
- Used by the daemon.

## Rules here

- Secrets arrive in the `injector-config` control frame, and in a keeper pod also in the files of `--given`. They stay
  in memory and are never logged.
- In a keeper pod the process turns core files off, and on Linux marks itself as not dumpable, before it reads a key.
- Every request header from `av-proxy` must carry the run id.
- Exit status 0 after a stop message or SIGTERM; 1 when a channel fails or a control frame is
  refused; 2 on bad flags.
- [Sandbox profile](../../../sandbox/injector.sb).

## Tests

```sh
cd gateway && go test ./cmd/av-injector
```
