# aviaryd

`aviaryd` is the daemon of Aviary. It runs as the person, not as root. It owns the run virtual machines,
the network gateway processes, the stored runs and events, and the credentials of a run.
The app and the `aviary` command ask it for work over XPC (the message system between programs of macOS).

## Who starts it

- The app registers it with launchd, the service manager of macOS, as a job that runs
  `aviaryd serve` (`DaemonSupervisor` in [`apps/Aviary/Core`](../../apps/Aviary/Core/README.md)).
  The `aviary` command opens the app when the daemon does not answer.
- `aviaryd image build` and `aviaryd base build` run it in the foreground, without a service. The
  integration runner uses `base build`. `aviary image build` asks the running daemon instead.

## How a run goes

1. A client calls the XPC API ([`Daemon/Service`](Daemon/Service/README.md)).
2. [`Config`](Config/README.md) reads the files and the policy and freezes the settings of the run.
3. [`Runs`](Runs/README.md) checks the request, picks an image ([`Images`](Images/README.md)) and writes
   the run row ([`Storage`](Storage/README.md)).
4. [`Workspace`](Workspace/README.md) finds the project and makes the baseline and the shared copy.
5. [`Gateway`](Gateway/README.md) prepares the network helpers. They hold the real credentials
   ([`Credentials`](Credentials/README.md)); the VM gets placeholders.
6. [`VM`](VM/README.md) boots the virtual machine. [`Telemetry`](Telemetry/README.md) carries the
   terminal and the events.
7. While the run lives, gateway and guest records go to the database.
8. At the end the daemon saves the agent's state, takes a checkpoint, stops the VM and releases the
   gateway. [`Changes`](Changes/README.md) then makes the change set for the person to review.

## What is here

| Module | Content |
|---|---|
| [`Daemon/`](Daemon/README.md) | Target `aviaryd`: command line, startup, XPC API |
| [`Runs/`](Runs/README.md) | `AviaryRuns`: life of a run |
| [`Changes/`](Changes/README.md) | `AviaryChanges`: checkpoints, diffs, apply and undo |
| [`Images/`](Images/README.md) | `AviaryImages`: base, project and custom images |
| [`VM/`](VM/README.md) | `AviaryVM`: virtual machines and disks |
| [`Workspace/`](Workspace/README.md) | `AviaryWorkspace`: project copy and saved agent state |
| [`Gateway/`](Gateway/README.md) | `AviaryGateway`: the network helper processes |
| [`Remote/`](Remote/README.md) | `AviaryRemote`: the client of a cluster run. Not used yet |
| [`Telemetry/`](Telemetry/README.md) | `AviaryTelemetry`: channels to the guest, terminal, events |
| [`Trace/`](Trace/README.md) | `AviaryTrace`: the steps of a run as OpenTelemetry spans |
| [`Credentials/`](Credentials/README.md) | `AviaryCredentials`: secrets and placeholders |
| [`Storage/`](Storage/README.md) | `AviaryStorage`: database, blobs, local log |
| [`Config/`](Config/README.md) | `AviaryConfig`: configuration files and policy |

## How to use it

```sh
swift build --product aviaryd                 # from the repository root
swift test --filter '^AviaryRunsTests\.'       # one module
```

The other test targets are `AviaryChangesTests`, `AviaryConfigTests`, `AviaryCredentialsTests`,
`AviaryGatewayTests`, `AviaryImagesTests`, `AviaryStorageTests`, `AviaryTelemetryTests`,
`AviaryVMTests`, `AviaryWorkspaceTests` and `AviarydTests` (the daemon target).

## Depends on / used by

- Order of the libraries, lowest first, from [`Package.swift`](../../Package.swift). All use
  `AviaryKit`.
- `AviaryConfig` (Yams), `AviaryStorage` (GRDB), `AviaryTelemetry`.
- `AviaryCredentials` uses Storage. `AviaryGateway` uses Credentials and Storage.
- `AviaryWorkspace` uses Config and Storage. `AviaryChanges` uses Storage and Workspace.
- `AviaryVM` uses Storage, Telemetry and Gateway. `AviaryImages` uses Config, Storage, VM and Gateway.
- `AviaryRuns` uses all of the above. The `aviaryd` target sits on top.

## Rules here

- Configuration root: `~/.aviary`. Data folder (database, images, runs): `~/Library/Application
  Support/Aviary`, or the `storage.root` setting.
- A Debug build of `aviaryd serve` refuses to start without `--root <dir>`. Pass `--data-root <dir>`
  as well, so a trial run does not use the real data folder. Release builds take neither.
- For the `aviary` command of a Debug build, set `AVIARY_ROOT` to the same folder.
- Tests pass temporary folders as the home folder.
- What the guest VM sends is untrusted. Check it on the host.
- Record format of the log: [ADR 0010](../../docs/adr/0010-local-log-record-format.md).
- Policy files: [ADR 0011](../../docs/adr/0011-policy-document.md). Run traces: [trace
  contract](../../docs/trace-contract.md).

## Tests

Run the tests of the module you changed, as above. A few tests need the Go helpers built first
(`make build-go`).
