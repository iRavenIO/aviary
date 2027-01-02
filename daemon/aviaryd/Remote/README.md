# Remote

The daemon's side of [`av-remote`](../../../go/client/cmd/av-remote/README.md), the client of a cluster run: the places that a
person has, the runs there, their terminal and their line to this Mac. It was never run against a real cluster.

## What is here

| File | Content |
|---|---|
| `RemoteHelper.swift` | Starts `av-remote` under [`sandbox/remote.sb`](../../../sandbox/README.md) with one socket and one folder |
| `RemoteConnection.swift` | The frames of [the protocol](../../../go/client/internal/remote/SPEC.md): requests, answers and the messages of open requests |
| `PlaceSession.swift` | One connection to a place, with a helper of its own |
| `ClusterPlace.swift`, `ClusterPlaces.swift` | The places of the person: read a place file, show it, keep its key in the Keychain |
| `ClusterRun.swift`, `ClusterRuns.swift` | The runs of the places: start, follow their log, stop, delete |
| `ClusterTerminal.swift` | The terminal of a run |
| `ClusterLine.swift` | The line of a run: what it may ask this Mac, and the check of each question |
| `KnownServers.swift` | What the person's list of SSH servers says about a key |
| [`TestSupport/`](TestSupport/README.md) | A cluster that a test plays |
| `Tests/` | A helper played by the test, and the real one |

## How to use it

```swift
let started = try await RemoteHelper.start(
    supervisor: supervisor, executable: helper, profile: profile, folder: folder)
let answer = try await started.connection.request("new-key", [String: String]())
```

## Depends on / used by

`AviaryKit` and the helper supervisor of [`Gateway`](../Gateway/README.md). Used by
[the service for cluster runs](../Daemon/Service/Cluster/README.md).

## Rules here

- Nothing from the helper is trusted: a frame has at most 1 MiB, what waits for one request at most 8 MiB, and a
  message that does not belong ends the connection and every open request.
- A request ends in time, and a helper that reads nothing holds up no caller.
- `message` of an error is text of the place. Show it as text and never give it to a terminal.

## How to test it

```sh
(cd go/client && GOWORK=off go build -o ../../.build/go/av-remote ./cmd/av-remote)
AV_REMOTE=$PWD/.build/go/av-remote swift test --filter AviaryRemoteTests
```

Without `AV_REMOTE` the test with the real helper is skipped.
