# verify

Checks the detached OpenPGP signature of a release's `SHA256SUMS`.

## What is here

| Path | Content |
|---|---|
| `verify.go` | The check |
| `verify_test.go` | Unit and fuzz tests |

## How to use it

The only trusted key is the one carried in the program. A valid signature from another key is
refused.

```sh
cd imagebuilder && go doc ./internal/verify
```

## Depends on / used by

- Uses [`imagebuilder/keys`](../../keys/README.md) and `go-crypto`.
- Used by `cmd/avx-imagebuilder`.

## Rules here

- No key server is asked at run time.
- See [ADR 0008](../../../docs/adr/0008-openpgp-library.md).

## Tests

```sh
cd imagebuilder && go test ./internal/verify
```

Fuzz one target:

```sh
cd imagebuilder && go test ./internal/verify -run '^$' -fuzz '^FuzzVerify$' -fuzztime 30s
```
