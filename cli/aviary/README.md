# aviary

The `aviary` command: start runs, look at them, review their changes and edit the settings from a
terminal. It asks the daemon over XPC, except where it reads the configuration files itself.

## What is here

| Path | Content |
|---|---|
| `main.swift`, `AviaryCLI.swift` | Entry point, exit codes, the list of commands |
| `*Command.swift` | One command group each: config, image, credential, mcp, memory, log and more |
| [`Run/`](Run/README.md) | Commands about runs |
| [`Terminal/`](Terminal/README.md) | Text output, tables, forms and the home screen |
| [`Completion/`](Completion/README.md) | Shell completion |
| [`Shims/`](Shims/README.md) | Commands that stand in for `claude` or `codex` |
| `Tests/AviaryCLITests/` | Tests against a fake daemon |

## How to use it

Build it, then point it at a trial configuration folder so that `~/.aviary` is not read or
written:

```sh
swift build --product aviary
AVIARY="$(swift build --show-bin-path)/aviary"
"$AVIARY" config path --root "$PWD/.build/trial/config"
```

`--root` exists only in Debug builds, and only on the `config` commands.

Commands that need the daemon are chosen by `AVIARY_ROOT` (Debug builds): they talk to the daemon
of that configuration root, which must already run. Without `AVIARY_ROOT` they use the release
service name and try to open the app. The app's preview root is `~/.aviary-preview`; its wrapper
`~/.aviary-preview/bin/aviary` sets this variable.

## Add a command

1. Write the command type in a new file here or in `Run/`.
2. Add it to `subcommands` in `AviaryCLI.swift`.
3. Write the reference again and check it:

```sh
make cli-reference
make cli-reference-check
```

Never edit [`docs/cli-reference.md`](../../docs/cli-reference.md) by hand. A command that calls a
new daemon method also needs the fake daemon in the tests extended.

## Exit codes

| Code | Meaning | Defined in |
|---|---|---|
| 0 | Success | `AviaryCLI.swift` |
| 64 | Wrong command line | `AviaryCLI.swift` |
| 65 | `aviary verify --file`: a deletion that nothing proves | `AviaryCLI.swift` |
| 70 | Internal error; for `aviary verify` also a fault or wrong keys | `AviaryCLI.swift` |
| 78 | Invalid configuration | `AviaryCLI.swift` |
| 69 | Image not built, or unavailable | `ImageCommand.swift`, `Run/RunSupport.swift` |
| 74 | Disconnected from the run | `Run/RunCommand.swift` |
| 75 | Daemon not available | `Run/RunSupport.swift` |
| 130 | Stopped | `Run/RunSupport.swift` |

## Depends on / used by

`AviaryKit`, `AviaryConfig`, `AviaryStorage`, `AviaryImages` and `ArgumentParser` in
[`project.yml`](../../project.yml); see also [`Package.swift`](../../Package.swift). The app
bundles the command.

## Rules here

- Text from the daemon is made safe before it is printed (`Run/SafeText.swift`).
- A secret comes from a prompt with no echo or from standard input, never from an argument.
- Tests use a temporary home folder and never the real `~/.aviary`.

## Tests

```sh
swift test --filter AviaryCLITests
```
