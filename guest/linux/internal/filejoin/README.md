# filejoin

Joins what the host sends for a file of the agent's home with the file that is there already.

## What is here

| File | Holds |
|---|---|
| `filejoin.go` | `JSON`: objects joined key by key, with a rule for each key. `Block`: a part of a text file between two marks |
| `filejoin_test.go` | Files that are new, empty, broken, or hold the block already |

A file with no join is written whole; that needs no code here.

## How to use it

```go
rule := filejoin.JSON{Keys: []filejoin.Key{{Name: "mcpServers", Levels: 1, Strict: true}}}
out, err := rule.Join(old, add) // err: leave the file as it is
```

## Depends on / used by

- Standard library only.
- [`run`](../run/README.md) uses it for the home files of a run (`homemerge.go`).

## Rules here

- No name of an agent and no path of one of its files. They come from the caller.
- An error means that the file stays as it is. A broken file of the person is never replaced.

## Tests

```sh
cd guest/linux && go test ./internal/filejoin/
```
