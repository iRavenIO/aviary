# Runs

The life of a run, from the request to the end: start, attach, pause, standby, stop and recovery. It
joins all
the other libraries. It is the library `AviaryRuns`.

## What is here

| Files | Job |
|---|---|
| `RunRestarts.swift`, `KeptRunLimits.swift`, `KeptRunAccess.swift` | Bring runs marked to keep running back after a restart, an agent's exit or a VM crash, never more open than they were |
| `RunCoordinator.swift`, `RunSession.swift`, `RunParts.swift`, `LiveRunParts.swift` | Start, drive and end runs; the outside parts, real or fake |
| `PolicyChoice.swift` | The value a run gets for a key without one; a limited key gets one inside the policy's limit, or the run is refused |
| `AgentFileFormat.swift` | The formats of those files: JSON, a TOML table, a marked block of a Markdown file. It knows no agent |
| `RunStartPlan.swift` | What a guest is configured with, as one function of values; its vectors are `tests/fixtures/start-plan/` |
| `ManagedRunSettings.swift`, `AgentGuide.swift`, `SubagentFiles.swift`, `BuiltInRules.swift`, `PromptFile.swift` | Files and settings the agent gets |
| `McpConfig.swift`, `HostMcpReader.swift`, `HostMcpPlan.swift`, `HostMcpStart.swift`, `BrowserMcp.swift`, `RunTools.swift` | MCP servers (tool servers) of a run |
| `UnwrittenRunEnd.swift` | The end of a run that the store did not take, kept in memory so that the run does not read as running |
| `HeadlessRun.swift`, `HeadlessResult.swift`, `RunTimeLimit.swift`, `RunModelCalls.swift` | A task with nobody there: the checks of its request and the bounded copy of the program's output; its result, read from that output and kept in `runs.stats`; the clock of `run.maxMinutes` and the limit `run.maxModelCalls` |
| `ChosenSSHAgent.swift` | The chosen SSH key, loaded into a short-lived agent for one signature |
| `RunKeys.swift` | The keys of the person in a run: their rules, variables and Git settings |
| `RunSignIn.swift`, `RunCredentialRefresh.swift`, `RunHostFile.swift`, `RunHostKeychain.swift`, `RunSignInFile.swift` | Sign-in of the agent |
| `RunModelGateway.swift` | `run.agent.modelGateway`: the agent signs in at that gateway, its rules lead there, and its provider is closed |
| `RunBrowser.swift`, `BrowserData.swift`, `RunContainers.swift`, `RunInbox.swift`, `DesktopRun.swift`, `SSHKeyPair.swift`, `SSHSlotConnection.swift` | Browser, containers, files, desktop and SSH |
| `ContextAnswers.swift`, `ContextReadGate.swift`, `RunSiftSums.swift`, `StandbyClock.swift`, `RunBanner.swift` | Context lists, Sift sums, standby, banner |
| `SSHAgentWire.swift`, `MacSSHAgent.swift`, `RunSSHAgent.swift`, `SSHSessionProof.swift` | The SSH agent socket of a run: strict message parsing, the client of the Mac's own agent, and the relay that asks the person before each signature. It signs only for a session id that the server of one open stream is proven to have signed. Tests use a fake agent, never the Mac's. The guide names the socket only when the run has the relay. A run gets the socket only when the agent lists a key at the start |
| [`Access/`](Access/README.md) | Access requests of a run |
| [`Tests/`](Tests/README.md) | Tests |

## How to use it

The entry point is `RunCoordinator.start`. From the tests, with fakes for the outside parts:

```swift
let answer = try await w.coordinator.start(
    // request, progress
)
```

## Depends on / used by

- Uses every other library of `daemon/aviaryd` and `AviaryKit`, GRDB.
- Used by the daemon.

## Rules here

- A run keeps the settings it started with. A later change of a file does not reach it.
- The start marker, a stop, a pause and a resume say who caused them (`EventActor`). A new caller names
  the person or Aviary; it names nobody when the program ended by itself ([record
  contract](../../../docs/record-contract.md), section 5).
- Everything from the VM is untrusted.
- A long prompt goes to `~/.aviary/task/<id>/` in the run, where `<id>` is the first run of the chain
  of resumes. The guide names the notes file there. The guide tells only an agent the gateway can
  fold (`anthropic-messages`) about the fold.
- At most one Direct mount run per project.
- `image.rosetta` is read at every start: a new run, a resume, a kept run that comes back and the
  Desktop run. On a Mac without Rosetta such a start is refused before a run, an image build or a
  move of a kept disk (`RunVMHost.checkRosetta`). When the guest could not set Rosetta up it answers
  `rosettaFailed`, and the start fails with a message that names the key. `KeptRunLimits` does not hold it back, because it
  gives a run no more reach outside its VM.
- A run with `interaction: none` has no terminal and nobody to answer it, so an access request in it
  is denied at once. A run with `life: task` ends with its program: it never goes on standby and is
  never kept.
- `stop` is the person's and ends a run for good. The daemon stops a run with `stopForShutdown`,
  which leaves the mark of a kept run.
- Only the ends that `endsForRestart` names bring a kept run back. A new kind of end is final until it
  is added there, with a test in `RunComebackTests`.
- A kept run holds its standby clock (`StandbyClock.hold`). `keepRunningChanged` must follow every
  change of the mark on a live run.
- A host the person adds to a run for good, live or ended, is noted in `runs.stats.nextStartRules`,
  so a kept run comes back with it. The network mode they choose for it is noted in
  `nextStartNetworkMode`. Nothing else opens a comeback.
- What a run may reach that no setting says (the Mac's ports, MCP servers, the agent's own rules, slot
  names) is held by `KeptRunAccess`. A new way in of that kind needs a line there. It stores names,
  never a value.
- An error that starts a comeback again and one that ends it are told apart in `isRefusal`. A refusal
  must use one of its codes.
- `stop` of an old run also stops the run that continues it (`stopSuccessors`); `runDeleted` does so
  only while that run is still starting.
- A run is refused when the files for the VM pass the guest's limits (`HomeFileRoom`), and when
  the policy governs an agent setting that the guest is too old to hold.
- A new setting that says what a run may reach needs a line in `KeptRunLimits.order`. Without one, a
  kept run does not come back once that setting has changed.
- A run does not start below 5 GB of free disk.
- Trace of a run: [trace contract](../../../docs/trace-contract.md). Sift: [ADR
  0012](../../../docs/adr/0012-sift-rules.md).

## Tests

From the repository root:

```sh
swift test --filter '^AviaryRunsTests\.'
```
