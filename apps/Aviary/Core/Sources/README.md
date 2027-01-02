# AviaryAppCore

The part of the app that is not a view: the daemon client, the supervisor of the daemon and one
model per screen. Views in `Features/` read these models. Tests use fake clients, so no daemon and
no window is needed.

## What is here

| Files | Content |
|---|---|
| `AppModel.swift` | The one model of the app |
| `ActionLockModel.swift` | The lock, and the one place that asks for the password |
| `PlacesModel.swift`, `DaemonClient+Places.swift` | The clusters of the person, and the calls for them |
| `RunPlaceText.swift` | The words for a run on a cluster: level, notices, live folder, sign-in |
| `RunFolderModel.swift` | What the person decides about a live folder: one side of a file, or the undo |
| `SSHKeyModel.swift` | The SSH key chosen once for the runs |
| `KeysModel.swift` | The keys a person gives the runs, and the form that stores one |
| `KeepRunning.swift` | "Keep running": words, model and daemon calls |
| `AccountModel.swift` | The account of the server: what the section shows, and the calls to the daemon |
| `ClosedKeys.swift` | The configuration keys a policy closes, with the words of their value and who closed them |
| `DaemonClient*.swift`, `ConnectionLeases.swift`, `DaemonRetry.swift` | XPC calls to the daemon |
| `DaemonSupervisor.swift`, `LoginService.swift`, `PreviewRoots.swift` | Daemon job and folders |
| `Run*.swift`, `Event*.swift`, `Trace*.swift`, `Timeline` files | A run's page and its tabs |
| `Context*.swift`, `Memory*.swift`, `Subagent*.swift`, `SessionUse.swift` | Context and memory |
| `Review*.swift`, `DiffRows.swift`, `FileHistoryModel.swift` | Review of changes |
| `AllNetworkModel.swift`, `NetworkMap.swift`, `GeoMap.swift`, `CityTable.swift` | Network and map |
| `Browser*.swift` | The agent's browser: keys, secret typing, stored sign-ins |
| `Credentials*.swift`, `SignInSetup.swift`, `ClaudeDesktopModel.swift`, `LogMarksModel.swift` | Settings and sign-in |
| `SetupModel.swift`, `AccountInvite.swift`, `CommandSetup.swift`, `CommandWrapper.swift` | First-launch setup |
| `GoldenImagesModel.swift`, `ContainerImagesModel.swift`, `ImageSessionModel.swift` | Images |
| `WindowFrameStore.swift` | The saved size and place of the main window |
| `ProjectNames.swift` | A project's name without its code, unless two share it |
| `ErrorText.swift`, `Formatting.swift`, `AppLog.swift` and the rest | Words, numbers, log |

## How to use it

A test builds a model with a fake client. A live app calls:

```swift
let model = AppModel.live(bundle: .main, environment: ProcessInfo.processInfo.environment)
```

## Depends on / used by

Depends on [`AviaryKit`](../../../../shared/AviaryKit/README.md) only (see
[`Package.swift`](../../../../Package.swift)). Used by the app target and the render tests.

## Rules here

- No SwiftUI views here.
- `PreviewRoots` refuses the real `~/.aviary` and `~/Library/Application Support/Aviary`.
- Every error a page shows is also one line in the system log (`AppLog.swift`).

## Tests

```sh
swift test --filter AviaryAppCoreTests
```

The tests are in [`../Tests`](../Tests/README.md).
