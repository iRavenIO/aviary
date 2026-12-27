# Tests

The tests of the shared library [`AviaryKit`](../README.md).

## What is here

| Folder | Content |
|---|---|
| `AviaryKitTests/` | Encoding and decoding of the shared types, and their checks |
| `AviaryKitTests/Fixtures/log-v*` | Logs written by the versions 0.5.4 and 0.11.1, read by `OldLogTests.swift`. Never make them again with newer code: they show that old logs keep their verdict |

## How to use it

```sh
swift test --filter '^AviaryKitTests\.'
```

## Rules here

Both sides of a connection use these types. A change to the XPC surface or to a guest message
raises the matching protocol number.
