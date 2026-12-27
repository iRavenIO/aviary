# VM

Creates, watches, pauses and stops the virtual machines, and works on their disks. It is the library
`AviaryVM`.

## What is here

| Files | Job |
|---|---|
| `VMManager.swift`, `VMDriver.swift`, `LinuxConfig.swift`, `ConfigInspection.swift` | The life of a VM and its checked configuration |
| `DiskOps.swift`, `ProtectedRoots.swift` | Disk files; folders that no delete may reach |
| `MemoryBudget.swift`, `FreeSpace.swift`, `DiskWatch.swift`, `SleepWatch.swift` | Limits of memory and disk, and Mac sleep |
| `NetworkSocketPair.swift`, `BuildNetwork.swift`, `GatewayPlans.swift` | The one network device and its gateway |
| [`Tests/`](Tests/README.md) | Tests |

## How to use it

```swift
#expect(error.message.contains(FreeSpace.whatToDelete))
```

From the tests: every refusal for disk space says what can be deleted.

## Depends on / used by

- Uses `AviaryKit`, `AviaryStorage`, `AviaryTelemetry`, `AviaryGateway`, the Virtualization framework.
- Used by `AviaryImages`, `AviaryRuns`, the daemon and the integration runner.

## Rules here

- A VM has one network device, and it leads to its gateway only.
- Only a run VM may have the Rosetta share, and only when the project sets `image.rosetta: true`. A
  build VM and a golden image session never get it. The share is Apple's own
  (`VZLinuxRosettaDirectoryShare`): it takes no folder, so no file of the person can be in it.
  Aviary asks whether Rosetta is there and never installs it.
- Running VMs pause below 2 GB of free disk and before the Mac sleeps.
- A kept run disk is moved to the new VM (`VMStartRequest.takeOver`), never copied, and the Mac
  never reads its file system. Only a disk
  whose guest said protocol 18 or newer is taken over.
- The folder of a stopped VM that is kept is deleted after 24 hours. The daemon calls
  `deleteExpiredFolders` at its start and every hour.
- Disk caching of the root disk and the guest console are set for safety, not speed.

## Tests

From the repository root:

```sh
swift test --filter '^AviaryVMTests\.'
```
