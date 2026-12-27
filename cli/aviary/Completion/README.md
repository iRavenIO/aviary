# Completion

Shell completion for zsh, bash and fish.

## What is here

| File | Content |
|---|---|
| `CompletionCommand.swift` | `aviary completion` and `completion install` |
| `CompletionValues.swift` | The live values completion offers |

## How to use it

Print the script for zsh:

```sh
swift build --product aviary
"$(swift build --show-bin-path)/aviary" completion zsh
```

## Depends on / used by

Part of the `aviary` target ([`Package.swift`](../../../Package.swift)). See
[the command's README](../README.md).

## Rules here

- Live values come from an injected daemon, so tests need none.

## Tests

```sh
swift test --filter AviaryCLITests
```
