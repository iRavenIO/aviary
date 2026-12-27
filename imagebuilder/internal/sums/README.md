# sums

Reads a `SHA256SUMS` file and checks files against it.

## What is here

| Path | Content |
|---|---|
| `sums.go` | Parser and check |
| `sums_test.go` | Unit and fuzz tests |

## How to use it

A line is 64 hexadecimal digits, a space, a mode character and the file name.

```sh
cd imagebuilder && go doc ./internal/sums
```

## Depends on / used by

- Used by `internal/fetch`, and by the tests of `cmd/avx-imagebuilder`.

## Rules here

- The parser is strict: any other line is an error.

## Tests

```sh
cd imagebuilder && go test ./internal/sums
```

Fuzz one target:

```sh
cd imagebuilder && go test ./internal/sums -run '^$' -fuzz '^FuzzSums$' -fuzztime 30s
```
