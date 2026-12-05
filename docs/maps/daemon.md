# Daemon map

Folder: `daemon/aviaryd`. One SwiftPM target per subfolder, all in `Package.swift`. The
executable `aviaryd` (`Daemon/`) serves the XPC API over the runs, the VM and the storage.
Entry: `Daemon/main.swift`; `Daemon/ForegroundCommands.swift` holds `aviaryd image build`.

## Folders

| Folder | Target | Depends on (Package.swift) | Holds |
|--------|--------|----------------------------|-------|
| `Config` | AviaryConfig | AviaryKit, Yams | Config load, precedence, checks |
| `Storage` | AviaryStorage | AviaryKit, GRDB | SQLite (GRDB), blobs, migrations |
| `Telemetry` | AviaryTelemetry | AviaryKit | Event ingest, terminal relays, advice ledger |
| `Gateway` | AviaryGateway | Kit, Credentials, Storage | Host side of the gateway |
| `Credentials` | AviaryCredentials | AviaryKit, AviaryStorage | Secret store, slots |
| `VM` | AviaryVM | AviaryKit, Storage, Telemetry, Gateway | VM driver and budgets |
| `Images` | AviaryImages | Kit, Config, Storage, VM, Gateway | Image builds, agent definitions |
| `Workspace` | AviaryWorkspace | AviaryKit, AviaryConfig, AviaryStorage | Project folder clone |
| `Changes` | AviaryChanges | AviaryKit, AviaryStorage, AviaryWorkspace | Diff, apply, undo |
| `Runs` | AviaryRuns | most of the above | Run coordinator and parts |
| `Daemon` | aviaryd | Runs and the others | XPC service, settings |

Each folder has its own `Tests` folder (a test target, see Tests below).

## Where things are

- `Daemon/Service/DaemonAPI.swift`: the handler of every XPC method (`hello`, `startRun`,
  `runSettings`, `setProjectSetting`, `typeContextCommand` and others), one `func` each.
- `Daemon/Service/ServeTypes.swift`: the service protocols the API calls (`runs`, settings).
- `Daemon/Service/LiveServeServices.swift`, `LiveImageServices.swift`: the real services.
- `Daemon/Service/ProjectSettings.swift`: `runSettings` and `setProjectSetting`; checks each
  `RunSettingKey` value and saves it (see `contextWarnAt` at line 70 and 171).
- `Daemon/Service/LiveAdvice.swift`: advisor and `typeContextCommand` on the live path.
- `Daemon/Service/EventRequests.swift`, `ChangeRequests.swift`, `ImageListing.swift`,
  `ServeCommand.swift`: request code for events, changes, images, `aviaryd serve`.
- `Runs/RunCoordinator.swift`: run start, stop, resume, `typeContextCommand`.
- `Runs/ActMark.swift`: compact or pause at the act mark. `Runs/McpConfig.swift`: MCP allowlist.
- `Runs/RunSession.swift`, `RunParts.swift`, `LiveRunParts.swift`, `RunInbox.swift`,
  `StandbyClock.swift`, `RunBanner.swift`: run state and parts.
- `Storage/Schema/SchemaVersion.swift`: `SchemaVersion.current` (7 now).
- `Storage/Migrations.swift`: the list `Migrations.all`; `Storage/Schema/Migration0001.swift` to
  `Migration0007.swift`: one file per migration.
- `Storage/Database.swift`, `Records.swift`, `RunQueries.swift`, `EventQueries.swift`,
  `EventAppend.swift`, `BlobStore.swift`: database and queries.
- `Config/AviaryConfig.swift`: entry. `Config/Generated/SchemaChecks.swift`: checks written from
  `schemas/` by `tools/schemagen`. Schemas: `schemas/config-project-v1.schema.json` and
  `config-agent-v1`, `config-global-v1`, `config-baseimage-v1`, `defs-v1`.
- `Config/Meaning/MeaningPass.swift` with `ContextChecks.swift`, `McpChecks.swift`,
  `NetworkChecks.swift`: checks of meaning. `Config/Defaults/V1Defaults.swift`: defaults.
- `Config/Effective/EffectiveConfigBuilder.swift`, `Config/Precedence/Fold.swift`: merge by level.
- `Config/Loader/RunConfigResolver.swift`: the config of one run.
- `Images/AgentDefinition.swift`: the agent definition decoder (known keys). The files are in
  `apps/Aviary/Resources/agents/claude-code.json`; steps: `docs/adding-an-agent.md`.
- `Images/BuildDriver.swift`, `BuildQueue.swift`, `ImageStore.swift`, `BaseImages.swift`.
- `Telemetry/EventIngest.swift`: guest events into the trace. `AdviceLedger.swift`: advice record.
- `Gateway/RunGateway.swift`, `AllowRules.swift`, `HelperSupervisor.swift`: gateway per run.
- `VM/VMManager.swift`, `VMDriver.swift`, `MemoryBudget.swift`, `FreeSpace.swift`.
- `Credentials/CredentialStore.swift`, `KeychainSecretStore.swift`, `Slot.swift`.
- `Workspace/WorkspaceBuilder.swift`, `ProjectCreation.swift`, `AgentStateStore.swift`.
- `Changes/Service/ChangeService.swift`, `Changes/Apply/ApplyEngine.swift`, `Changes/Plan/ApplyPlanner.swift`.

## How to add

Setting key (example `contextWarnAt`): `shared/AviaryKit/Sources/AviaryKit/XPC/SettingsTypes.swift`
(key, range), `Daemon/Service/ProjectSettings.swift` (check and save),
`Daemon/Tests/ProjectSettingsTests.swift`. Also the app files listed in `app.md` and
`cli/aviary/Run/ContextAdviceView.swift`.

XPC method (example `typeContextCommand`): `Daemon/Service/DaemonAPI.swift` (handler),
`Daemon/Service/ServeTypes.swift` (the service protocol and its default),
`Runs/RunCoordinator.swift` (the work), a test in `Daemon/Tests/ServeTests.swift`.
The protocol side is in `aviarykit.md`.

New migration: add `Storage/Schema/Migration0008.swift`, append it to `Migrations.all` in
`Storage/Migrations.swift`, raise `SchemaVersion.current`.

## Tests

Each subfolder `<Name>/Tests` is the test target `Aviary<Name>Tests`; the daemon's is
`AviarydTests` (`Daemon/Tests`). Example: `swift test --filter AviaryRunsTests`.
The list is in `docs/maps/README.md`.
