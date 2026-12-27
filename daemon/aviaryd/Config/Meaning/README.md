# Meaning

The third pass: rules that a JSON schema cannot express. Part of [`Config`](../README.md).

## What is here

| File | Job |
|---|---|
| `MeaningPass.swift` | Runs the checks |
| `ContradictionChecks.swift`, `NetworkChecks.swift`, `FirewallChecks.swift`, `PortChecks.swift` | Network and run settings |
| `PathChecks.swift`, `VolumeChecks.swift`, `ImageChecks.swift`, `UserChecks.swift`, `McpChecks.swift`, `FreeSpaceChecks.swift` | Paths, images, users, tool servers, disk |
| `VersionGate.swift`, `SchemaVersionGate.swift`, `LegacyKeys.swift`, `RetiredKeys.swift` | Versions, old and unused keys |

## Depends on / used by

- Uses `Document`, `Defaults`, `AviaryKit`.
- Used by `Loader`, `Store`, `AviaryRuns`, the daemon and the `aviary` command.

## Rules here

- The schemas keep every key of the full design; `VersionGate` refuses what the first version does not
  do.
- Keys of revision 1 are refused with the name of their replacement.

## Tests

From the repository root:

```sh
swift test --filter '^AviaryConfigTests\.'
```
