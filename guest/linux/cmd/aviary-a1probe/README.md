# aviary-a1probe

The security test. It runs in a test VM as an unprivileged user and tries to bind each
channel port, to connect to the host, to speak to the guest agent and to serve the host's ports.

## What is here

| Path | Content |
|---|---|
| `main.go` | Gives the attempts the kernel's vsock; tags `aviary_test` and `linux` |
| [`probe/`](probe/README.md) | The attempts themselves, testable on a Mac |

## How to use it

The integration runner builds it (`tests/integration/runner/Fixtures.swift`) and bakes it into a test
image. By hand:

```sh
cd guest/linux && GOOS=linux GOARCH=arm64 go build -tags aviary_test -o ../../.build/go/ ./cmd/aviary-a1probe
```

It prints one line per attempt. Exit status:

| Status | Meaning |
|---|---|
| 0 | Every attempt was refused |
| 1 | An attempt reached or served a channel |
| 2 | The run shows nothing either way |

## Depends on / used by

- Uses `probe` and `github.com/mdlayher/vsock`.
- Used by the integration runner only.

## Rules here

- Product images never carry it.

## Tests

```sh
cd guest/linux && go test ./cmd/aviary-a1probe/...
```
