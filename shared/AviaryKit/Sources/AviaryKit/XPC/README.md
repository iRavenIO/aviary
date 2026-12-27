# XPC

The protocol between the daemon and its clients, and the types sent over it as JSON.

## What is here

| File | Content |
|---|---|
| `AviaryDaemonProtocol.swift, XPCInterface.swift` | The protocol and its interface |
| `ServerPolicyTypes.swift` | A server's policy handed to the daemon, forgotten, and asked for (ADR 0015) |
| `XPCEnvelope.swift` | JSON in and out; `DaemonInfo` |
| `DaemonConnection.swift, DaemonListener.swift` | Client and server ends |
| `PeerPolicy.swift, ServiceName.swift` | Who may connect; service names |
| `ProgramSignature.swift` | The team in the running program's own code signature |
| `ProtocolVersion.swift` | The protocol number |
| `SettingKeyTable.swift` | Titles, groups and units of setting keys |
| `SignInAllowed.swift, SignInCommands.swift` | Where the token of a linked sign-in may go, and the commands a sign-in may run |
| `*Types.swift, *Reply.swift, RunSiftSummary.swift` | Requests and replies by area. `RunTypes.swift` has `interaction` and `life` of a start request and of a run, why a run is paused, and the `RunResult` of a task |

## How to use it

```swift
let data = try XPCEnvelope.encode(value)
let back = try XPCEnvelope.decode(Value.self, from: data)
```

## Depends on / used by

`Foundation` and `Security`. Used by `daemon/aviaryd`, `cli/aviary` and `apps/Aviary/Core`.

## Rules here

- Each reply has a payload or an error, never both.
- The two ends must speak the same `ProtocolVersion`.
- Each end checks the other (`PeerPolicy.swift`). The program's own signature picks the check, not
  the build type. A program signed by a team accepts only programs of that team, and the daemon
  also checks the user id. A program without a team (`make app`, tests) checks the user id. A
  signature that cannot be read refuses every connection.

## Tests

```sh
swift test --filter AviaryKitTests
```
