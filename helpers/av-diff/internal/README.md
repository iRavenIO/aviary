# internal

The packages of `av-diff`. Go lets only this module import them.

## What is here

| Folder | Content |
|---|---|
| [`tree/`](tree/README.md) | Compares the baseline tree with the checkpoint tree |
| [`textdiff/`](textdiff/README.md) | Line diff with limits |
| [`ignore/`](ignore/README.md) | `.gitignore` rules |
| [`secretfile/`](secretfile/README.md) | Finds auth tokens in package manager files |
| [`hidden/`](hidden/README.md) | Hidden characters |
| [`wire/`](wire/README.md) | The messages in and out |

## Depends on / used by

Used by [`cmd/av-diff`](../cmd/av-diff/README.md).

## Rules here

The content of a tree was written by the agent. Treat it as untrusted and keep the limits.

## Tests

```sh
cd helpers/av-diff && go test ./internal/...
```
