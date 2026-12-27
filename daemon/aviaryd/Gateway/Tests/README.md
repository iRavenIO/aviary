# Tests

Tests of the helper messages, rules and the record sink. They test [`Gateway`](../README.md).

## What is here

| Files | What they cover |
|---|---|
| `AviaryGatewayTests/*WireTests.swift` | Messages to the helpers |
| `AviaryGatewayTests/RecordSink*`, `CaptureJoinTests.swift`, `EventSinkTests.swift` | Storing what the helpers report, loss and back pressure |
| `AviaryGatewayTests/HelperSupervisorTests.swift`, `RunGatewayTests.swift`, `RegistryHelperTests.swift` | Starting and watching helpers |
| `AviaryGatewayTests/*ModeTests.swift`, `FirewallRangesTests.swift`, `RemoveRuleTests.swift` | Network rules |

## Depends on / used by

- The test target `AviaryGatewayTests` in [`Package.swift`](../../../../Package.swift).

## Rules here

- Tests use temporary folders. They never use the real `~/.aviary` or data folder.
- Wire limits must match `gateway/internal/wire/limits.go`.

## Tests

From the repository root:

```sh
swift test --filter '^AviaryGatewayTests\.'
```
