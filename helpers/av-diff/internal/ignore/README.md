# ignore

Reads the `.gitignore` files of a tree and `.git/info/exclude` and tells whether a path is
ignored. It parses them itself: no git code runs.

## What is here

| Path | Content |
|---|---|
| `ignore.go` | Parser and matcher |
| `ignore_test.go` | Matching and fuzz tests |
| `fifo_test.go` | A pipe in place of an ignore file |

## How to use it

The order of precedence follows git: a deeper `.gitignore` wins, and a later line wins.

```sh
cd helpers/av-diff && go doc ./internal/ignore
```

## Depends on / used by

- Used by the command in `cmd/av-diff`.

## Rules here

- A path under an ignored folder stays ignored; a `!` line cannot bring it back.
- Global ignore files are not read.
- Matching is case sensitive and byte by byte.

## Tests

```sh
cd helpers/av-diff && go test ./internal/ignore
```

Fuzz one target:

```sh
cd helpers/av-diff && go test ./internal/ignore -run '^$' -fuzz '^FuzzIgnore$' -fuzztime 30s
```
