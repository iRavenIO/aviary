# av-diff

The command of the diff helper. It reads one message on standard input and writes JSON Lines on
standard output.

## What is here

| Path | Content |
|---|---|
| `main.go` | Command line, the two modes, exit status |
| `adapters.go` | Connects the tree comparison to the ignore and secret file rules |
| `filemode.go` | The mode for one file's hunks |
| `main_test.go` | Tests of the program |

## How to use it

```sh
av-diff tree --base <dir> --head <dir>   # start message on stdin, change records out
av-diff file --base <dir> --head <dir>   # file request on stdin, hunk records out
```

Exit status: 0 done, 1 failed, 2 bad use or bad message, 3 a limit was passed. The messages are
in [`internal/wire`](../../internal/wire/README.md).

## Depends on / used by

- Uses all packages under [`internal/`](../../internal).
- Started by the daemon, under `sandbox/diff.sb`.

## Rules here

- Standard output carries records only.

## Tests

```sh
cd helpers/av-diff && go test ./cmd/av-diff
```
