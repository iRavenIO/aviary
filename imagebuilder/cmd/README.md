# cmd

The programs of the image builder module.

## What is here

| Folder | Content |
|---|---|
| [`avx-imagebuilder/`](avx-imagebuilder/README.md) | The image builder's command |

## How to use it

```sh
make build-go      # builds it into .build/go/avx-imagebuilder
```

## Depends on / used by

Uses the packages in [`internal/`](../internal/README.md). The daemon runs it in a sandbox
([`sandbox/`](../../sandbox/README.md)).

## Tests

```sh
cd imagebuilder && go test ./cmd/...
```
