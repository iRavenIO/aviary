# wire

The messages `av-diff` reads and writes.

## What is here

| Path | Content |
|---|---|
| `wire.go` | Message types, encoding and decoding |
| `wire_test.go, fuzz_test.go` | Unit and fuzz tests |

## How to use it

The daemon writes one start message (tree mode) or one file request (file mode). The helper
writes `change` records and one `summary`, or `hunk` records and one `end`. When a limit is
passed it writes a `limit` record instead of the rest.

```sh
cd helpers/av-diff && go doc ./internal/wire
```

## Depends on / used by

- Used by `internal/tree` and `cmd/av-diff`.
- The daemon checks the records on its side, in `daemon/aviaryd/Changes/Diff`.

## Rules here

- Each side treats the other side's bytes as untrusted.

## Tests

```sh
cd helpers/av-diff && go test ./internal/wire
```

Fuzz one target:

```sh
cd helpers/av-diff && go test ./internal/wire -run '^$' -fuzz '^FuzzDecodeStart$' -fuzztime 30s
```
