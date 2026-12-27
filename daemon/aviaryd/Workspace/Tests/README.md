# Tests

Tests of project finding, copying, exclusions and saved state. They test [`Workspace`](../README.md).

## What is here

| Files | What they cover |
|---|---|
| `AviaryWorkspaceTests/*Builder*`, `CloneWalkTests.swift`, `SessionCopyTests.swift` | Building copies |
| `AviaryWorkspaceTests/Exclusions*`, `Git*`, `SecretScanTests.swift`, `TrackedExcludedTests.swift` | What stays out |
| `AviaryWorkspaceTests/ShareRootTests.swift`, `FolderAccessTests.swift`, `DirectRootsTests.swift` | Folder checks |
| `AviaryWorkspaceTests/AgentState*`, `AgentSessionFinder*`, `MemoryProposalsTests.swift` | Agent state and memory |

## Depends on / used by

- The test target `AviaryWorkspaceTests` in [`Package.swift`](../../../../Package.swift).

## Rules here

- Tests use temporary folders. They never use the real `~/.aviary` or data folder.

## Tests

From the repository root:

```sh
swift test --filter '^AviaryWorkspaceTests\.'
```
