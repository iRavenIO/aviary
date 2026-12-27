# internal

The packages of the image builder. Go lets only this module import them.

## What is here

| Folder | Content |
|---|---|
| [`fetch/`](fetch/README.md) | Downloads the OS image and accepts it only after its checks |
| [`netcheck/`](netcheck/README.md) | Checks the real address of every outbound connection |
| [`verify/`](verify/README.md) | Checks the OpenPGP signature of `SHA256SUMS` |
| [`sums/`](sums/README.md) | Reads `SHA256SUMS` and checks files |
| [`qcow/`](qcow/README.md) | Converts qcow2 to a raw disk |
| [`seed/`](seed/README.md) | Writes the cloud-init seed ISO |

## Depends on / used by

Used by [`cmd/avx-imagebuilder`](../cmd/avx-imagebuilder/README.md).

## Rules here

Everything downloaded is untrusted until it is checked. Adding a dependency needs an ADR
([ADR 0008](../../docs/adr/0008-openpgp-library.md)).

## Tests

```sh
cd imagebuilder && go test ./internal/...
```
