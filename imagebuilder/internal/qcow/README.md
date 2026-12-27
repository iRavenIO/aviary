# qcow

Converts the qcow2 cloud image to the raw disk that the Virtualization framework reads.

## What is here

| Path | Content |
|---|---|
| `qcow.go` | The conversion |
| `qcow_test.go` | Unit and fuzz tests |

## How to use it

Unallocated and zero clusters stay holes, so the file is sparse. It is then grown to the asked
size.

```sh
cd imagebuilder && go doc ./internal/qcow
```

## Depends on / used by

- Uses Lima's `go-qcow2reader`.
- Used by `cmd/avx-imagebuilder`.

## Rules here

- The output is written beside the target and renamed only when the conversion succeeded.

## Tests

```sh
cd imagebuilder && go test ./internal/qcow
```

Fuzz one target:

```sh
cd imagebuilder && go test ./internal/qcow -run '^$' -fuzz '^FuzzOpen$' -fuzztime 30s
```
