# textdiff

Makes a line diff of two versions of a file, with hard bounds on memory and time, because the
agent writes the input.

## What is here

| Path | Content |
|---|---|
| `textdiff.go` | Linear space Myers diff with limits |
| `textdiff_test.go` | Unit and fuzz tests |

## How to use it

`Diff` answers "not a text diff" for a side over the size or line bound, as for a binary file.

```sh
cd helpers/av-diff && go doc ./internal/textdiff
```

## Depends on / used by

- Used by `cmd/av-diff`, and by the tests of `internal/tree`.

## Rules here

- Past the edit distance or work bound, the changed middle is reported as all removed and all
  added. The result is still exact.

## Tests

```sh
cd helpers/av-diff && go test ./internal/textdiff
```

Fuzz one target:

```sh
cd helpers/av-diff && go test ./internal/textdiff -run '^$' -fuzz '^FuzzDiff$' -fuzztime 30s
```
