# Precedence

Merges the levels of configuration in their fixed order. Part of [`Config`](../README.md).

## What is here

| File | Job |
|---|---|
| `Level.swift` | The six levels, a later one wins |
| `Fold.swift` | The merge |
| `Origins.swift` | Which level set each key |
| `NotApplicable.swift` | Why a key has no effect |

## Depends on / used by

- Uses `Defaults`, `Document`, `Policy`.
- Used by `Effective`, `Loader`, `Policy`, `AviaryRuns` and the `aviary` command.

## Rules here

- The result does not depend on the order in which levels are given.
- A key without effect is kept and shown as not applicable, with the reason.

## Tests

From the repository root:

```sh
swift test --filter '^AviaryConfigTests\.'
```
