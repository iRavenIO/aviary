# Telemetry

The host end of the channels to a VM over vsock (a socket between a Mac and its VM): control, events,
terminals, shells and port forwards. It is the library `AviaryTelemetry`.

## What is here

| Files | Job |
|---|---|
| `GuestChannels.swift`, `EventIngest.swift`, `Heartbeat.swift`, `RateLimit.swift` | Control and events channels, with their limits |
| `TerminalRelay.swift`, `TerminalFanOut.swift`, `ShellRelay.swift`, `ScrollbackSanitizer.swift`, `CastRecorder.swift` | Terminals and the run recording |
| `PortRelay.swift`, `SSHOpening.swift`, `BrowserOpening.swift` | Forwarded ports and further channels |
| `SiftReportRoom.swift` | Keeps Sift reports from filling the inbound buffer |
| [`Tests/`](Tests/README.md) | Tests |

## How to use it

```swift
var sanitizer = ScrollbackSanitizer()
```

From the tests. It removes unsafe terminal control sequences from stored output.

## Depends on / used by

- Uses `AviaryKit` and the Virtualization framework.
- Used by `AviaryVM`, `AviaryRuns`, the daemon and the integration runner.

## Rules here

- The guest is untrusted: sizes and rates are limited for each VM.
- The host connects in; the events channel is port 1022.
- Heartbeat age uses a clock that stops while the Mac sleeps.

## Tests

From the repository root:

```sh
swift test --filter '^AviaryTelemetryTests\.'
```
