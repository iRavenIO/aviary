# Document

A parsed configuration file as a tree that remembers line and column. Part of [`Config`](../README.md).

## What is here

| File | Job |
|---|---|
| `ConfigDocument.swift` | File, tree and hash of its bytes |
| `ConfigNode.swift` | A value with its position |
| `DocumentParser.swift` | The interface from bytes to document |
| `KeyPath.swift` | A path such as `run.network.allow[2].host` |

## Depends on / used by

- Uses `AviaryKit`.
- Used by the other folders of `Config`, `AviaryRuns`, the daemon and the `aviary` command.

## Rules here

- Every error names the file, line and column.
- The hash of the bytes is what a save sends as the version it edited.

## Tests

From the repository root:

```sh
swift test --filter '^AviaryConfigTests\.'
```
