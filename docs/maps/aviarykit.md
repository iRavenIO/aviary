# AviaryKit map

Folder: `shared/AviaryKit`. SwiftPM target `AviaryKit`, test target `AviaryKitTests`.
The types that the app, the CLI and the daemon share: XPC protocol, models, guest wire frames.
`AviaryKit` has no dependency in `Package.swift`; every other Swift target depends on it.

## Folders

| Folder | Holds |
|--------|-------|
| `Sources/AviaryKit/XPC` | The XPC protocol, its request and reply types, the connection |
| `Sources/AviaryKit/Models` | Run, Event, Image, Project, Change and other records |
| `Sources/AviaryKit/Generated` | Config types written by `aviary-schemagen` (do not edit) |
| `Sources/AviaryKit/Guest` | Frames and messages of the host-guest wire |
| `Sources/AviaryKit/Terminal` | Terminal frames and the terminal filter |
| `Sources/AviaryKit/Geo` | The geo table |
| `Tests/AviaryKitTests` | All tests of this target |

## Where things are

- `Sources/AviaryKit/XPC/ProtocolVersion.swift`: `ProtocolVersion.current` (20 now). Raise it
  on any change of a method or an envelope.
- `Sources/AviaryKit/XPC/AviaryDaemonProtocol.swift`: the method list (`hello`,
  `effectiveConfig`, `startRun`, `runSettings`, `setProjectSetting`, `events`,
  `typeContextCommand` and more).
- `Sources/AviaryKit/XPC/DaemonConnection.swift`: the client side of each method.
- `Sources/AviaryKit/XPC/DaemonListener.swift`: the listener; `XPCInterface.swift`,
  `XPCEnvelope.swift`, `PeerPolicy.swift`, `ServiceName.swift` hold the plumbing.
- `Sources/AviaryKit/XPC/SettingsTypes.swift`: `RunSettingKey` (the keys, `savable`, `lists`),
  `ProjectSettingLimits` (ranges and checks), the `runSettings` reply, `SetProjectSettingRequest`.
- `Sources/AviaryKit/XPC/RunTypes.swift`: `startRun` request and the run summary.
- `Sources/AviaryKit/XPC/ContextCommandTypes.swift`: the `typeContextCommand` request.
- `Sources/AviaryKit/XPC/AdviceTypes.swift`: advice step and record types.
- `Sources/AviaryKit/XPC/EventTypes.swift`: the `events` request and reply.
- `Sources/AviaryKit/XPC/ChangeTypes.swift`, `ImageTypes.swift`, `RunDeleteTypes.swift`: the
  types of the change, image and delete methods.
- `Sources/AviaryKit/Models/Event.swift`: `Event`, `EventKind`, `EventSource`, `Trust`,
  `EventStatus` (the trace's event types; `advisor` is the newest kind).
- `Sources/AviaryKit/Models/TraceKeys.swift`: the key names of `attrs`
  (contract: `docs/trace-contract.md`).
- `Sources/AviaryKit/Models/AdvisorEvent.swift`, `ContextAdvice.swift`, `ContextUse.swift`:
  the context advisor models.
- `Sources/AviaryKit/Models/Run.swift`, `Image.swift`, `Project.swift`, `Change.swift`,
  `ChangeSet.swift`, `Apply.swift`, `Credential.swift`, `Rule.swift`, `VM.swift`, `IDs.swift`:
  the records.
- `Sources/AviaryKit/Generated/ConfigTypes.swift`: generated from `schemas/`. Change a schema in
  `schemas/`, then `make schemas-write`.
- `Sources/AviaryKit/Guest/Frame.swift`, `ControlMessage.swift`, `EventMessage.swift`,
  `BulkFrame.swift`, `PortForwardFrame.swift`, `GuestPorts.swift`: the guest wire. The Go side is
  in `guest/linux/internal/proto`.
- `Sources/AviaryKit/AviaryError.swift`: the error type; `CanonicalJSON.swift`,
  `ContentHash.swift`, `Diagnostic.swift`: shared helpers.

## How to add

Setting key (example `contextWarnAt`; grep finds it here in `XPC/SettingsTypes.swift`): add a
case to `RunSettingKey`, add it to `savable` (and `lists` if a list), add its range to
`ProjectSettingLimits`. Then see `daemon.md` and `app.md` for the other files.

XPC method (example `typeContextCommand`): add the types in a file under `XPC/`, the method in
`AviaryDaemonProtocol.swift`, the client call in `DaemonConnection.swift`, raise
`ProtocolVersion.current`. Other areas: see `daemon.md`, `cli.md`, `app.md`.

## Tests

Folder `shared/AviaryKit/Tests/AviaryKitTests`. Target `AviaryKitTests`.
Command: `swift test --filter AviaryKitTests`.
Protocol tests: `ProtocolVersionTests.swift`, `XPCRunTests.swift`, `XPCContextCommandTests.swift`.
