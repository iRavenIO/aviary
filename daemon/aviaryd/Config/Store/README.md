# Store

Reads a configuration file and saves it back. Part of [`Config`](../README.md).

## What is here

| File | Job |
|---|---|
| `ConfigStore.swift` | Text, hash and diagnostics of a file |
| `ConfigStoreFileSystem.swift` | The file system calls, so tests can fake them |

## Depends on / used by

- Uses `Loader` and `Meaning`.
- Used by `Loader`, `Policy`, `AviaryWorkspace`, the daemon and the `aviary` command.

## Rules here

- A link at the path itself is not followed.
- A save carries the hash it was edited from, so it cannot overwrite a newer change.

## Tests

From the repository root:

```sh
swift test --filter '^AviaryConfigTests\.'
```
