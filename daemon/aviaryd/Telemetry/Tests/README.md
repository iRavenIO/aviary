# Tests

Tests of the guest channels and terminals against a fake guest. They test [`Telemetry`](../README.md).

## What is here

| Files | What they cover |
|---|---|
| `AviaryTelemetryTests/FakeGuest.swift` | The stand-in for a VM |
| `AviaryTelemetryTests/Guest*`, `EventIngestTests.swift`, `HeartbeatTests.swift`, `RateLimitTests.swift` | Channels and limits |
| `AviaryTelemetryTests/Terminal*`, `Shell*`, `Scrollback*`, `CastRecorderTests.swift` | Terminals and recording |
| `AviaryTelemetryTests/PortRelayTests.swift`, `SSHGateOpenTests.swift`, `BrowserChannelOpenTests.swift` | Further channels |

## Depends on / used by

- The test target `AviaryTelemetryTests` in [`Package.swift`](../../../../Package.swift).

## Rules here

- The tests speak the protocol the way the guest does; a change of the protocol needs both sides.

## Tests

From the repository root:

```sh
swift test --filter '^AviaryTelemetryTests\.'
```
