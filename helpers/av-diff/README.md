# av-diff

Compares a baseline tree of a project with a checkpoint tree of a run. The daemon uses it to make
the list of changes that the person reviews, and the line diffs of single files. It reads only.

## What is here

| Path | Content |
|---|---|
| [`cmd/av-diff/`](cmd/av-diff/README.md) | The program |
| [`internal/`](internal) | [hidden](internal/hidden/README.md), [ignore](internal/ignore/README.md), [secretfile](internal/secretfile/README.md), [textdiff](internal/textdiff/README.md), [tree](internal/tree/README.md), [wire](internal/wire/README.md) |
| `go.mod` | A Go module with no dependencies |

## How to use it

```sh
make build-go     # builds .build/go/av-diff with the other Go programs
```

The program takes `tree` or `file` with `--base <dir>` and `--head <dir>`, and reads one message on
standard input.

## Depends on / used by

- Started by `daemon/aviaryd/Changes/Diff` under [`sandbox/diff.sb`](../../sandbox/diff.sb).
- Copied into the app by [`project.yml`](../../project.yml).

## Rules here

- No code path starts a process, opens a socket or writes a file.
- The trees are untrusted: no link is followed and only regular files are opened.

## Tests

```sh
cd helpers/av-diff && go test ./...
bash tests/security/sandbox-diff.sh     # from the repository root
```
