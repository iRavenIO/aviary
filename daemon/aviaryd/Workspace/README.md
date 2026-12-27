# Workspace

Finds the project, makes the copy the agent works on, keeps the saved agent state and the memory
notebook,
and guards which folders may be shared. It is the library `AviaryWorkspace`.

## What is here

| Files | Job |
|---|---|
| `ProjectRoot.swift`, `ProjectCreation.swift`, `StoredProjectRecords.swift`, `ShareRoot.swift`, `FolderAccess.swift`, `DirectRoots.swift`, `VolumeIdentity.swift` | Find and check project folders |
| `WorkspaceBuilder.swift`, `VolumeBuilder.swift`, `SessionCopy.swift`, `CarriedWorkspace.swift`, `CloneWalk.swift` | Build the baseline and the workspace |
| `Exclusions.swift`, `GitCleanup.swift`, `GitIndexReader.swift`, `TrackedExcluded.swift`, `SecretScan.swift` | What is kept out, and what to warn about |
| `AgentStateStore.swift`, `AgentStateRecords.swift`, `AgentStateMemoryReader.swift` | Saved state of the agent |
| `AgentStateBase.swift` | What a run was given at its start, kept beside its disk |
| `AgentStateJoin.swift`, `AgentStateLineJoin.swift` | Join a run's files with what other runs saved meanwhile, memory files by lines |
| `MemoryNotebook.swift`, `MemoryProposals.swift` | Shared memory between runs |
| [`Tests/`](Tests/README.md) | Tests |

## How to use it

```swift
#expect(ProjectRoot.find(startingFolder: inner, homeFolder: w.home) == outer)
```

From the tests: the project root is the nearest folder that holds `.git`.

## Depends on / used by

- Uses `AviaryKit`, `AviaryConfig`, `AviaryStorage`.
- Used by `AviaryChanges`, `AviaryRuns` and the daemon.

## Rules here

- A save never replaces what another run stored since: it joins under the lock of the state's folder.
  Whoever adds a kind of file to the
  state decides there how two forms of it join.
- No step runs `git`; the `.git` folder is cleaned as files.
- Forbidden folders are compared by device and inode, never by path text.
- Excluded secret files and git history are never copied into the VM.

## Tests

From the repository root:

```sh
swift test --filter '^AviaryWorkspaceTests\.'
```
