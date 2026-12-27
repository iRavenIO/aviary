# Core

The part of the Mac app that is not a view. It is the Swift library `AviaryAppCore`, which the app
target and the tests use.

## What is here

| Folder | Content |
|---|---|
| [`Sources/`](Sources/README.md) | Daemon client, daemon supervisor, one model per screen |
| [`Tests/`](Tests/README.md) | Unit tests with fake daemon clients |

## Depends on / used by

Depends on [`AviaryKit`](../../../shared/AviaryKit/README.md)
([`Package.swift`](../../../Package.swift)). Used by the app target and by the app tests.

## Tests

```sh
swift test --filter '^AviaryAppCoreTests\.'
```
