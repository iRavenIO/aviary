# Tests

Tests of VM management, disks, pauses and limits, with fake VM drivers. They test [`VM`](../README.md).

## What is here

| Files | What they cover |
|---|---|
| `AviaryVMTests/VMManager*`, `LinuxConfigTests.swift`, `NetworkSocketPairTests.swift` | Life and configuration of a VM |
| `AviaryVMTests/*Pause*`, `LogHoldTests.swift`, `SleepWatchTests.swift` | Pauses |
| `AviaryVMTests/DiskOpsTests.swift`, `FreeSpaceTests.swift`, `DigestTimingTests.swift` | Disks |
| `AviaryVMTests/DirectMountVMTests.swift`, `DirectRootsVMTests.swift`, `BuildNetworkTests.swift` | Direct mount and build network |

## Depends on / used by

- The test target `AviaryVMTests` in [`Package.swift`](../../../../Package.swift).

## Rules here

- Tests use temporary folders. They never use the real `~/.aviary` or data folder.
- Booting real VMs belongs to the integration runner in `tests/integration/`.

## Tests

From the repository root:

```sh
swift test --filter '^AviaryVMTests\.'
```
