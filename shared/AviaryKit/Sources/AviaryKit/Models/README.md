# Models

The values that are stored and shown: runs, events, changes, connections, images and ids.

## What is here

| File | Content |
|---|---|
| `Run.swift, VM.swift, Project.swift` | Runs, their states, VMs, projects |
| `Event.swift, EventActor.swift, TraceKeys.swift` | Events, who caused one, and the trace key names |
| `AdvisorEvent.swift, AdvisorNames.swift, BrowserEvent.swift, LossEvent.swift` | Event kinds |
| `Change.swift, ChangeSet.swift, Apply.swift` | Changes and applying them |
| `Connection.swift, Exchange.swift, Rule.swift` | Network records and rules |
| `Image.swift, ImageBuild.swift` | Images and builds |
| `Credential.swift` | A credential without its secret |
| `ContextUse.swift, AgentSessionId.swift` | Context use; agent session id |
| `IDs.swift, Timestamp.swift` | Ids and time |

## How to use it

```swift
let id = ULID(string: text)   // nil when the text is not a ULID
```

## Depends on / used by

Used by the daemon, the command line and the app.

## Rules here

- A secret is in the Keychain, never in a model.
- A timestamp is whole microseconds since the epoch, UTC.
- Event keys follow [the trace contract](../../../../../docs/trace-contract.md).

## Tests

```sh
swift test --filter AviaryKitTests
```
