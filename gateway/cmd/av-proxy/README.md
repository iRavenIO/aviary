# av-proxy

The HTTP and TLS proxy of one run. It sits between `av-netstack` and `av-injector`.

## What is here

| Path | Content |
|---|---|
| `main.go` | Flags, descriptors, loading of the request schemas, start of `proxy.Server` |
| `main_test.go` | Tests of the program |

## How to use it

The daemon starts it with inherited descriptors, so it is not run by hand. Check the build:

```sh
cd gateway && go run ./cmd/av-proxy --version
```

The daemon passes `--netstack-fd`, `--injector-fd`, `--control-fd`, `--record-fd`, `--run-id` and
`--rules`. `--rules` is the folder with the model API request schemas; in the source tree it is
[apps/Aviary/Resources/rules](../../../apps/Aviary/Resources/rules).

In a cluster's keeper pod it gets `--pair-dir` and the users of its peers in place of the
descriptors, beside `--run-id` and `--rules`: see [podmode](../../internal/podmode/README.md).

## Depends on / used by

- Uses `internal/proxy` and `internal/modelcheck`.
- Used by the daemon.

## Rules here

- It opens no listening socket and dials nothing.
  - It makes the run CA itself and sends only the certificate, as the first record.
- Exit status 0 after a stop message or SIGTERM; 1 when the CA cannot be made or sent, a channel
  fails or a control frame is refused; 2 on bad flags.
- [Sandbox profile](../../../sandbox/proxy.sb).

## Tests

```sh
cd gateway && go test ./cmd/av-proxy
```
