# Terminal

The frames of a run's terminal channel and a filter for what a terminal may be sent.

## What is here

| File | Content |
|---|---|
| `TerminalFrame.swift` | Frame types of the terminal channel |
| `TerminalFilter.swift` | The filter |

## How to use it

```swift
var filter = TerminalFilter()
let decoder = TerminalFrame.makeDecoder()
```

## Depends on / used by

`Foundation`. Used by the command line (`cli/aviary/Run/TerminalSession.swift`), the daemon and the app.

## Rules here

- Output from a VM is not trusted; it is filtered before it reaches the terminal.

## Tests

```sh
swift test --filter AviaryKitTests
```
