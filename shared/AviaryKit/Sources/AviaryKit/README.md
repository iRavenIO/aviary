# AviaryKit sources

The code of the shared library. See [the library's README](../../README.md) for the protocol
numbers and how to change them.

## What is here

| File | Content |
|---|---|
| `AviaryError.swift, Diagnostic.swift` | The one error type; findings in a configuration file |
| `AviaryLog.swift` | The system log |
| `CanonicalEvent.swift, CanonicalJSON*.swift` | The exact bytes of an event record, and the strict reader ([record contract](../../../../docs/record-contract.md)) |
| `Seal.swift, LogVerifier.swift, InstallLogBody.swift, ContentHash.swift, UUIDv7.swift` | Seals, the check of a log, hashes and ids |
| `ShownText.swift` | A name that a stranger may have written, made safe to print: in quotes, cut, on one line |
| `DiskWork.swift` | Where a task runs that works on the disk, so that it holds none of Swift's shared threads |
| `GlobalLimits.swift` | Global limits read from the effective configuration |
| [`XPC/`](XPC/README.md) | Daemon protocol and its types |
| [`Guest/`](Guest/README.md) | Host and VM messages |
| [`Models/`](Models/README.md) | Stored and shown values |
| [`Terminal/`](Terminal/README.md) | Terminal frames and filter |
| [`SignIn/`](SignIn/README.md) | Token capture |
| [`Desktop/`](Desktop/README.md) | SSH setup for Claude Desktop |
| [`Geo/`](Geo/README.md) | Country of an IP address |
| `Generated/` | Types from `schemas/`; do not edit |

## How to use it

```swift
try ProtocolVersion.check(client: ProtocolVersion.current, daemon: info.protocolVersion)
```

## Depends on / used by

No module of the repository below it. Used by the daemon, the command line and the app.

## Rules here

- Every error that is thrown is an `AviaryError`.
- Records follow [ADR 0010](../../../../docs/adr/0010-local-log-record-format.md).

## Tests

```sh
swift test --filter AviaryKitTests
```
