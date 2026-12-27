# Defaults

The built-in values that apply when no file sets a key. Part of [`Config`](../README.md). The values are
data in [`shared/defaults`](../../../../shared/defaults/README.md), which the Go code reads too.

## What is here

| File | Job |
|---|---|
| `BuiltInData.swift` | Reads the compiled text of `shared/defaults`; a damaged one stops the program |
| `BuiltInDefaults.swift` | Resource profiles and other defaults |
| `BuiltInLists.swift` | Protected file patterns and similar lists |
| `Profiles.swift` | How a profile sets change handling |
| `V1Defaults.swift` | Defaults with deferred features switched off |

## Depends on / used by

- Uses `Document` and `AviaryKit`.
- Used by `Loader`, `Meaning`, `Policy`, `Precedence`, `AviaryImages`, the daemon and the `aviary` command.

## Rules here

- Deferred features stay off.

## Tests

From the repository root:

```sh
swift test --filter '^AviaryConfigTests\.'
```
