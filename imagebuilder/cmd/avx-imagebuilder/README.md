# avx-imagebuilder

The command of the image builder.

## What is here

| Path | Content |
|---|---|
| `main.go` | The subcommands, the event log and the results |
| `main_test.go` | Tests of the command line |

## How to use it

Every path is absolute.

```sh
avx-imagebuilder fetch -dir <folder>
avx-imagebuilder convert -in <qcow2> -out <raw> -size <bytes>
avx-imagebuilder seed -templates <dir> -guest <binary> -unit <unit file> \
    -image-id <base id> -instance-id <build id> -agent <id> -agent-version <version> -out <iso>
avx-imagebuilder version
```

Events go to standard error as JSON lines. A result goes to standard output as one JSON object.
`convert` and `seed` leave their output only when they succeed. Exit codes: 0 success, 1 failure,
2 wrong usage.

## Depends on / used by

- Uses the packages under [`internal/`](../../internal).
- Run by the daemon; `tests/security/sandbox-imagebuilder.sh` runs `seed` and `convert` under the
  sandbox profile.

## Rules here

- Outbound connections pass the guard of `internal/netcheck`.

## Tests

```sh
cd imagebuilder && go test ./cmd/avx-imagebuilder
```
