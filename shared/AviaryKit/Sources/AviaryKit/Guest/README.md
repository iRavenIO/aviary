# Guest

The messages between the Mac and `aviary-guest` in the VM, over vsock (a socket between a VM
and its host).

## What is here

| File | Content |
|---|---|
| `Frame.swift` | The frame: length, type, payload |
| `ControlMessage.swift` | Control messages, with the SSH agent frames of protocol 17, and `GuestProtocol` |
| `EventMessage.swift, SiftReport.swift` | Events and reports from the guest |
| `BulkFrame.swift, PersistEntry.swift` | Bulk transfer of saved agent state |
| `GuestPorts.swift` | The port of each channel |
| `PortForwardFrame.swift` | Port forwarding |
| `BrowserMessage.swift` | The browser channel |

## How to use it

```swift
// The number this build speaks and the oldest guest it takes.
let now = GuestProtocol.current
let oldest = GuestProtocol.oldestAccepted
```

## Depends on / used by

`Foundation`. The Go side is `guest/linux/internal/proto`.

## Rules here

- A missing field, an unknown field or an unknown type is refused.
- The host writes canonical JSON (RFC 8785).
- The fixtures in `tests/fixtures/vsock/` bind the Swift and Go sides.

## Tests

```sh
swift test --filter Guest
cd guest/linux && go test ./internal/proto
```
