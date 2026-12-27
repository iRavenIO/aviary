# tree

Compares a baseline tree with a checkpoint tree and reports what changed.

## What is here

| Path | Content |
|---|---|
| `tree.go` | The comparison |
| `walk.go` | Walks a tree |
| `read.go` | Reads file content |
| `exclude.go` | What is left out |
| `tree_test.go, race_on_test.go, race_off_test.go` | Tests, with limits that differ under the race detector |

## How to use it

The command calls it for both of its modes.

```sh
cd helpers/av-diff && go doc ./internal/tree
```

## Depends on / used by

- Uses `internal/wire`. Its tests also use `internal/hidden`, `internal/secretfile` and
  `internal/textdiff`.
- Used by `cmd/av-diff`.

## Rules here

- Both trees are read with `lstat`.
- It never follows a link, never opens anything but a regular file and never starts a process.

## Tests

```sh
cd helpers/av-diff && go test ./internal/tree
```
