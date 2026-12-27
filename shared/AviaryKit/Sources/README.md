# Sources

The source folder of the package target `AviaryKit`.

## What is here

| Folder | Content |
|---|---|
| [`AviaryKit/`](AviaryKit/README.md) | XPC protocol and types, guest messages and shared types |

`AviaryKit/Generated/` holds types made from [`schemas/`](../../../schemas/README.md) by
`make schemas-write`. Do not edit them.

## Depends on / used by

The daemon, the command and the app use the library ([`Package.swift`](../../../Package.swift)).
See [the library's README](../README.md).

## Tests

```sh
swift test --filter '^AviaryKitTests\.'
```
