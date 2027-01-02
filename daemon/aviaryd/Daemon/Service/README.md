# Service

`aviaryd serve`: the startup order, the XPC API and the live parts behind it. Part of
[`Daemon`](../README.md).

## What is here

| File | Job |
|---|---|
| `ServeCommand.swift`, `ServeTypes.swift`, `StartGate.swift` | Startup, stop and the gate until recovery ends; kept runs come back after it |
| `DaemonAPI.swift`, `ProjectSettings.swift`, `ImageListing.swift`, `SignInWayList.swift` | The XPC API and its replies, among them `takeServerPolicy`, `forgetServerPolicy` and `serverPolicy` for a server's policy ([ADR 0015](../../../../docs/adr/0015-policy-from-the-server.md)) |
| `ChangeRequests.swift`, `EventRequests.swift`, `ContainerRequests.swift`, `BrowserRequests.swift`, `AccessAnswers.swift`, `KeyQuestions.swift`, `AccessRequestServing.swift`, `DesktopAccessHooks.swift` | Requests by topic |
| `Live*.swift` | The real services behind the API |
| [`Cluster`](Cluster/README.md) | The runs that go on in a cluster |
| `SSHRelay.swift`, `AppWaker.swift` | SSH bytes; open an app |

## Depends on / used by

- Uses every library of `daemon/aviaryd`, `AviaryKit`, AppKit and GRDB.
- Used by `main.swift` and `ForegroundCommands.swift`.

## Rules here

- The peer check applies to every connection.
- Every request from a client is decoded within a size limit and its ids are checked.
- `allowRule` and `removeRule` take a Running run (the gateway and the project file) or an ended
  run (the project file only, for its next start). The policy is checked for both.
- The listener opens before recovery; all calls except `hello` wait for it.

## Tests

From the repository root:

```sh
swift test --filter '^AviarydTests\.'
```
