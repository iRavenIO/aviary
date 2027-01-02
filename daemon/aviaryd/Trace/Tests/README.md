# Tests

Tests of the spans and of the sending. They test [`Trace`](../README.md).

## What is here

| File | What it covers |
|---|---|
| `AviaryTraceTests/TraceSpansTests.swift` | No text of a run at `facts`, the numbers of a call, a tool call in two parts, the ids, the JSON form |
| `AviaryTraceTests/TraceSenderTests.swift` | Against a stand-in of the server: a day offline, a refusal, too much that waits, switching off, another address |

## How to use it

From the repository root:

```sh
swift test --filter '^AviaryTraceTests\.'
```

## Depends on / used by

- The test target `AviaryTraceTests` in [`Package.swift`](../../../../Package.swift).
