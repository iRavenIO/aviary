# Shims

`aviary shims` installs small programs named after an agent, so that typing that name starts it in Aviary.

## What is here

| File | Content |
|---|---|
| `ShimsCommand.swift` | `shims install`, `check`, `remove` |
| `ShimInstaller.swift` | Writes the shims and the marked block in a shell startup file |

## How to use it

Check which program a name finds now:

```sh
~/.aviary-preview/bin/aviary shims check
```

`install` edits `.zshrc`, `.bash_profile` or `config.fish` in your home folder.

## Depends on / used by

Part of the `aviary` target ([`Package.swift`](../../../Package.swift)). See
[the command's README](../README.md).

## Rules here

- Only the marked block in a startup file is changed.

## Tests

```sh
swift test --filter AviaryCLITests
```
