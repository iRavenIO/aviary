# Tests

Tests of the run coordinator and its parts, with fakes for the outside. They test [`Runs`](../README.md).

## What is here

| Files | What they cover |
|---|---|
| `AviaryRunsTests/RunFakes.swift`, `RunWorld.swift` | The fake VM, gateway and images |
| `AviaryRunsTests/Run*Tests.swift` | One behaviour of a run each |
| `AviaryRunsTests/Desktop*`, `Managed*`, `Agent*`, `Mcp*`, `HostMcp*` | Desktop runs, settings, agent files, tool servers |
| `AviaryRunsTests/Browser*`, `SSHKeyPairTests.swift`, `AccessRequestsTests.swift` | Browser, SSH, access requests |

## Depends on / used by

- The test target `AviaryRunsTests` in [`Package.swift`](../../../../Package.swift).

## Rules here

- Tests use temporary folders. They never use the real `~/.aviary` or data folder.
- A time limit that fails under load is a defect of the test.

## Tests

From the repository root:

```sh
swift test --filter '^AviaryRunsTests\.'
```
