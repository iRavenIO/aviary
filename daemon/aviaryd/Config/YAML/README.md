# YAML

The first pass: from bytes to a document. Part of [`Config`](../README.md).

## What is here

| File | Job |
|---|---|
| `YAMLPass.swift` | YAML 1.2 core, UTF-8, at most 1 MiB, no duplicate keys, tags, anchors or aliases |
| `YamsParser.swift` | The parser built on Yams |

## Depends on / used by

- Uses `Document`, `AviaryKit`, Yams.
- Used by `Loader`, `Policy`, `AviaryRuns`, the daemon and the `aviary` command.

## Rules here

- A bad file is refused with every diagnostic.
- The size and depth limits are checked before the file is parsed.

## Tests

From the repository root:

```sh
swift test --filter '^AviaryConfigTests\.'
```
