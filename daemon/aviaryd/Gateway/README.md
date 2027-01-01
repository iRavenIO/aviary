# Gateway

Starts and drives the Go programs that carry the network of a VM, and stores what they report. It is the
library `AviaryGateway`. The helpers themselves are in `gateway/`.

## What is here

| Files | Job |
|---|---|
| `HelperSupervisor.swift`, `RunGateway.swift`, `RegistryHelper.swift` | Start and watch the helpers of a VM and the registry cache |
| `GatewayWire.swift`, `GatewayBrowserCookie.swift`, `GatewayBrowserSecret.swift`, `GatewayKeyQuestion.swift` | Messages to and from the helpers, with their limits |
| `AllowRules.swift`, `GatewayBypass.swift`, `FirewallRanges.swift` | Rules the daemon sends to a gateway |
| `RecordSink.swift`, `CaptureJoin.swift` | Write connections, exchanges and events to the database |
| [`Tests/`](Tests/README.md) | Tests |

## How to use it

The tests use a stand-in when no gateway should start:

```swift
store: fixture.services.config, root: root, gateways: NoRunGateway(),
```

## Depends on / used by

- Uses `AviaryKit`, `AviaryCredentials`, `AviaryStorage`, GRDB.
- Used by `AviaryVM`, `AviaryImages`, `AviaryRuns` and the daemon.

## Rules here

- Helpers get their sockets as inherited descriptors. No socket file exists that another process could
  open.
- The limits in `GatewayWire.swift` are the same numbers as `gateway/internal/wire/limits.go`.
- The `ssh-stream` record of `av-proxy` is live state only: `RecordSink.openSSHHosts(run:)` lists the
  hosts of the open SSH streams. The `ssh-session` record adds the server's host key and signature
  to an open stream; `openSSHSessions(run:)` returns those, and both go when the stream ends. When a helper's record channel ends, `RunGateway` ends the
  streams it left open.
- With `run.network.recordBodies: false` `RecordSink` lets each body part go as it arrives, before a
  spool file is made. Headers, metadata and the events of the conversation are still stored.
- A crashed gateway ends the run.

## Tests

From the repository root:

```sh
swift test --filter '^AviaryGatewayTests\.'
```
