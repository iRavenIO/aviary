# Effective

The frozen settings of one run. Part of [`Config`](../README.md).

## What is here

| File | Job |
|---|---|
| `EffectiveConfig.swift` | The merged tree, its canonical JSON, hash and the origin of each key |
| `EffectiveConfigBuilder.swift` | Check the merged result and freeze it |

## Depends on / used by

- Uses `Document`, `Policy`, `Precedence`, `AviaryKit`.
- Used by `Loader`, `AviaryImages`, the daemon and the `aviary` command.

## Rules here

- The result is stored with the run with its SHA-256.
- Code reads configuration only from this value.

## Tests

From the repository root:

```sh
swift test --filter '^AviaryConfigTests\.'
```
