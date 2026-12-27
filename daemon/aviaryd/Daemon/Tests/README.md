# Tests

Tests of the command line, the XPC API and the serve path. They test [`Daemon`](../README.md).

## What is here

| Files | What they cover |
|---|---|
| `*APITests.swift` | One area of the XPC API each |
| `Live*Tests.swift` | The live services behind the API |
| `ForegroundRunnerTests.swift`, `ServeTests.swift`, `ServeWatchesTests.swift`, `StartGateTests.swift` | Commands and startup |
| `Policy*Tests.swift`, `RunPolicyTests.swift` | Policy at the API |
| Others | SSH relay, access answers, app waker, project settings |

## Depends on / used by

- The test target `AviarydTests` in [`Package.swift`](../../../../Package.swift). It reaches the daemon
  with `@testable import aviaryd`.
- Shares sandboxes with the CLI tests through `AviaryTestSupport` in `tests/support/`.

## Rules here

- Tests use temporary folders. They never use the real `~/.aviary` or data folder.

## Tests

From the repository root:

```sh
swift test --filter '^AviarydTests\.'
```
