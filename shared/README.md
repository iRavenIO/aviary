# shared

Swift code that more than one program of Aviary uses. There is one package target: `AviaryKit`.

## What is here

| Directory | Content |
|---|---|
| [`AviaryKit/`](AviaryKit/README.md) | Types, XPC protocol, guest messages, log records |

## How to use it

Add `AviaryKit` to a target's dependencies in [`Package.swift`](../Package.swift) and import it:

```swift
import AviaryKit
```

## Depends on / used by

`AviaryKit` depends on no other module of the repository. The daemon, the command line and the
app use it.

## Tests

```sh
swift test --filter AviaryKitTests
```
