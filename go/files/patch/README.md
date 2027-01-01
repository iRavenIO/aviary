# patch

Writes what differs between two trees of files in the form of `git diff --binary --full-index --no-renames`. No Git
runs, since a Git program would read what the program of a run wrote: its attributes, its settings, its `.git` folder.

## What is here

| Path | Content |
|---|---|
| `patch.go` | `Change` is one path that differs, `Write` writes the patch, `Hash` is how the repository names its files |
| `patch_test.go` | A patch that `git apply` takes, the limits, and the comparison of lines |

## How to use it

```go
changes := []patch.Change{{Was: was, Now: now, WasFile: "/spool/1", NowFile: "/spool/2"}}
size, err := patch.Write(ctx, "/work/result.patch", changes, 64<<20, patch.Hash(false))
```

## Depends on / used by

- Uses [`go/link`](../../link/README.md) for the kinds of entries.
- Used by [`podfiles`](../../../guest/linux/internal/podfiles/README.md), whose tests apply patches of many trees.

## Rules here

- The caller leaves out each path for which `link.GitRefuses` is true. One such path makes the whole patch useless.
- The content comes from files that the caller names. No path of a change is ever opened.
- Two files differ when their files do, not when their hashes do: a program can make two files with one SHA-1.

## Tests

```sh
cd go/files && GOWORK=off go test -race ./patch
```

## Not finished

- A binary file comes with its new content only, so the patch cannot be applied in reverse.
