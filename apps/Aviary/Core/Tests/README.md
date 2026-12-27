# Core tests

The unit tests of [`AviaryAppCore`](../Sources/README.md). They run models against fake daemon
clients and temporary folders. They open no window and start no daemon.

## What is here

| Files | Content |
|---|---|
| `*Tests.swift` | One test file per model or group of rules |
| `MemoryDefaults.swift` | `UserDefaults` that stays in memory |

## How to use it

From the repository root:

```sh
swift test --filter AviaryAppCoreTests
```

## Depends on / used by

The `AviaryAppCoreTests` target in [`Package.swift`](../../../../Package.swift) depends on
`AviaryAppCore`. `make m6-gate` runs these tests too.

## Rules here

- No test reads or changes the real `~/.aviary` or `~/Library/Application Support/Aviary`.
- A test uses `MemoryDefaults()`, never `UserDefaults(suiteName:)`, which leaves files in
  `~/Library/Preferences`.
- A test does not depend on the wall clock or on the load of the Mac.

## Tests

```sh
swift test --filter AviaryAppCoreTests
```
