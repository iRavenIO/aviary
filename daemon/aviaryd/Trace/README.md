# Trace

Makes OpenTelemetry spans of the steps of a run, for a trace store such as Saga. It is the library `AviaryTrace`.
The sender is here too. The daemon does not run it yet, and there is no setting for it. That is issue 98.

## What is here

| File | Job |
|---|---|
| `TraceSpans.swift` | Which step becomes which span, and what each level says |
| `Span.swift` | A span and a request with spans, in the JSON form of OTLP |
| `TraceSender.swift` | Sends what waits to one server, and what happens when the server does not take it |
| [`Tests/`](Tests/README.md) | Tests |

## How to use it

```swift
let maker = TraceSpans(run: run, level: .facts)
var open: [String: Event] = [:]
let body = try JSONEncoder().encode(SpanBatch(run: run, spans: maker.spans(events, calls: &open)))
```

## Depends on / used by

- Uses `AviaryKit` for the events. The form of an event is in [the trace contract](../../../docs/trace-contract.md).
- Used by its tests only.

## Rules here

- `facts` has no text of a prompt, an answer, a command or a file, and no name of a file or of an MCP server.
  An event holds what an agent wrote, so each value has to fit a form that is written here.
- `content` has the short form of each text. The long texts stay on the Mac.
- The local log is the queue. A mark for each run says how far it was sent, and moves after the server took it.
- A key goes only to an `https` address, and only when that server says that it has Saga.
- The same step always has the same id, so that a store can see that it came twice.

## Tests

From the repository root:

```sh
swift test --filter '^AviaryTraceTests\.'
```
