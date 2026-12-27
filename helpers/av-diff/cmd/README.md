# cmd

The programs of the Go module `av-diff`.

## What is here

| Folder | Content |
|---|---|
| [`av-diff/`](av-diff/README.md) | The diff helper's command |

## How to use it

```sh
make build-go      # builds it into .build/go/av-diff
```

## Depends on / used by

Uses the packages in [`internal/`](../internal/README.md). The daemon starts the program.

## Tests

```sh
cd helpers/av-diff && go test ./cmd/...
```
