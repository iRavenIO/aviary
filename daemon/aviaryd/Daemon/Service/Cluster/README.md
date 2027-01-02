# Cluster

The runs that go on in a cluster, for the app and the command line of this Mac. Part of [`Service`](../README.md).
A cluster run has the same calls as a run on the Mac. What a cluster does not have is refused by name.

## What is here

| File | Job |
|---|---|
| `ClusterService.swift` | Start, list, stop and delete a run; its copy or live folder, its sign-in, and its changes at the end |
| `ClusterControl.swift` | The controls of a run that goes on: network rules, mode, permissions and access requests |
| `ClusterQuestions.swift` | What a run asks its Mac: a signature, an access, a sign-in. The person answers in the same dialog as for a local run |
| `ClusterSettings.swift` | Which settings of the files of this Mac go to a cluster, and which have no effect there |
| `ClusterRecords.swift` | The records of cluster runs, in a database of their own |
| `LiveClusters.swift` | Puts the real parts together |

## How to use it

`ServeServices.cluster` holds it. `DaemonAPI` asks `holds(run)` and swaps the services of a call when the run is in a cluster:

```swift
let launch = try await services.cluster?.start(request) { progress in … }
```

`StartRunRequest.place` names the cluster. Without it the run starts on the Mac.

## Depends on / used by

- Uses [`Remote`](../../../Remote/README.md) for the connection, [`Changes`](../../../Changes/README.md) for the copy and the review,
  [`Runs`](../../../Runs/README.md) for the sign-ins and the SSH key, [`Storage`](../../../Storage/README.md) for the records.
- Used by `DaemonAPI.swift`, `LiveServeServices.swift` and `ServeCommand.swift`.

## Rules here

- A cluster gets no file, key or setting of this Mac that the start did not name.
- The private SSH key and a sign-in of another program stay on this Mac. A key for the model is sealed to the gateway of that one run.
- A change of a rule holds for the run only. It never goes into a file of this Mac.
- The files of a cluster run lie below `<data>/places`, apart from those of local runs.
- A second shell and the file browser are off, and the refusal says why.

## Tests

From the repository root:

```sh
swift test --filter 'ClusterServiceTests'
```

The cluster is played by [`FakePlace`](../../../Remote/TestSupport/README.md). A test against a real cluster is not there yet.
