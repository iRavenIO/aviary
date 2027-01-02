# support

`AviaryTestSupport`: code that the tests of the `aviary` command and of the daemon share. Only
tests use it.

## What is here

| Path | Content |
|---|---|
| `TestSupport.swift` | `ConfigSandbox`: a temporary home with a copy of the valid loader fixture as `~/.aviary` and the two project folders it names |
| `OwnThreads.swift` | The trait `.ownThreads` for a test or suite that blocks a thread while it waits; `OwnThreads.executor` for a task beside it; `steadyPause`, a wait that a cancel does not shorten |
| `Timing.swift` | `checksTime`: whether a test also checks how long something took (`AVIARY_TIMING=1`) |

## How to use it

```swift
let sandbox = try ConfigSandbox()
defer { sandbox.remove() }
```

`write(_:to:)` and `read(_:)` work on paths inside the sandbox.

## Depends on / used by

- Target `AviaryTestSupport` in [`Package.swift`](../../Package.swift).
- Used by the `AviarydTests` target and the tests of the `aviary` command.
- Reads fixtures from [`tests/fixtures`](../fixtures/README.md).

## Rules here

- No test that uses it reads or writes the real `~/.aviary`.
- No test may hold one of Swift's shared threads while it waits: there are as many as the machine has cores, for all tests
  together. To find one that does, give the process a single thread. A target that hangs holds it, and the script prints where:

  ```sh
  LIBDISPATCH_COOPERATIVE_POOL_STRICT=1 scripts/ci-swift-test.sh 5 /tmp/one.log --filter '^AviaryKitTests\.'
  ```

## Tests

It is exercised by the tests that use it:

```sh
swift test --filter '^AviarydTests\.'
```
