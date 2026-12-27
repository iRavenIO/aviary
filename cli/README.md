# cli

The command line programs of Aviary. There is one: `aviary`.

## What is here

| Directory | Content |
|---|---|
| [`aviary/`](aviary/README.md) | The `aviary` command |

## How to use it

From the repository root:

```sh
swift build --product aviary
"$(swift build --show-bin-path)/aviary" --help
```

The full list of commands is in [the CLI reference](../docs/cli-reference.md).

## Depends on / used by

`aviary` uses [`AviaryKit`](../shared/AviaryKit/README.md) and daemon libraries such as
`AviaryConfig` (see [`Package.swift`](../Package.swift)). The app bundles it in
`Contents/Helpers/aviary`.

## Tests

```sh
swift test --filter AviaryCLITests
```
