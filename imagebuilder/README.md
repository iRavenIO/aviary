# imagebuilder

`avx-imagebuilder` does the risky part of a base image build in a sandboxed process: it downloads
the Ubuntu cloud image, checks its signature and checksum, converts it to a raw disk and makes the
cloud-init seed. The daemon then boots that disk and installs the agent.

## What is here

| Path | Content |
|---|---|
| [`cmd/avx-imagebuilder/`](cmd/avx-imagebuilder/README.md) | The program |
| [`internal/`](internal) | [fetch](internal/fetch/README.md), [netcheck](internal/netcheck/README.md), [qcow](internal/qcow/README.md), [seed](internal/seed/README.md), [sums](internal/sums/README.md), [verify](internal/verify/README.md) |
| [`keys/`](keys/README.md) | The public key that signs Ubuntu's checksum files |
| [`templates/`](templates/README.md) | cloud-init templates of the base image |
| `go.mod`, `go.sum` | A Go module of its own |

## How to use it

```sh
make build-go     # builds .build/go/avx-imagebuilder with the other Go programs
```

## Depends on / used by

- Uses `go-crypto`, `iso9660` and Lima's `go-qcow2reader`.
- Run by the daemon's [`Images`](../daemon/aviaryd/Images/README.md) module.
- [`project.yml`](../project.yml) copies the program into `Contents/Helpers` and the templates
  into `Contents/Resources/cloud-init` of the app.

## Rules here

- The daemon always runs it under [`sandbox/imagebuilder.sb`](../sandbox/imagebuilder.sb), in
  Debug and Release builds alike.
- Downloads are pinned. A pin changes only by a commit.
- Trust comes from the key inside the program, not from a key server
  ([ADR 0008](../docs/adr/0008-openpgp-library.md)).

## Tests

```sh
cd imagebuilder && go test ./...
bash tests/security/sandbox-imagebuilder.sh   # from the repository root
```
