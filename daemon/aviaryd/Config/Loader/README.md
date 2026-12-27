# Loader

Reads the files, runs the three checking passes and resolves the settings of a run. Part of
[`Config`](../README.md).

## What is here

| File | Job |
|---|---|
| `Loader.swift` | The three passes, in order |
| `ConfigRoot.swift` | The configuration folder and what reading a file gave |
| `ProjectLookup.swift` | Find the project file of a folder |
| `RunConfigResolver.swift` | Settings and policy of one run; `held` are the values a run that comes back must keep |

## Depends on / used by

- Uses `Store`, `YAML`, `Meaning`, `Precedence`, `Effective`, `Policy`, `Defaults`, `Document`.
- Used by `Store`, `Policy`, `AviaryWorkspace`, `AviaryRuns`, the daemon, the `aviary` command and the
  integration runner.

## Rules here

- A file that fails a pass gives all its errors, with their positions.
- A project is found by the exact folder, else its nearest ancestor.

## Tests

From the repository root:

```sh
swift test --filter '^AviaryConfigTests\.'
```
