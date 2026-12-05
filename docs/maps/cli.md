# CLI map

Folder: `cli/aviary`. SwiftPM executable target `aviary`, test target `AviaryCLITests`
(`cli/aviary/Tests`). Depends on AviaryConfig, AviaryKit, AviaryStorage, AviaryImages and
swift-argument-parser (`Package.swift`). The command talks to the daemon over XPC.

## Folders

| Folder | Holds |
|--------|-------|
| `cli/aviary` (top level) | Root command, config, image and credential commands |
| `cli/aviary/Run` | Run, ps, stop, attach, review, settings, context commands |
| `cli/aviary/Shims` | `aviary shims` and the shim installer |
| `cli/aviary/Tests/AviaryCLITests` | All CLI tests and the fake daemon |

## Where things are

- `AviaryCLI.swift`: `AviaryCommand` (the `subcommands` list), `CLIContext`, `ContextCommand`
  protocol, `AviaryCLI.run`, exit codes (0, 78, 64, 70).
- `main.swift`: process entry. `AgentForm.swift`: rewrites `aviary <agent> run` to the run form.
- `ConfigCommand.swift` (`config show`, `validate`), `ImageCommand.swift`,
  `ImageBuildCommand.swift`, `CredentialCommand.swift`, `SecretInput.swift`,
  `EffectiveListing.swift`, `FileEditor.swift`.
- `ReferenceCommand.swift`: `aviary reference`, prints every command's help. Its output is
  checked in at `docs/cli-reference.md` (`make cli-reference`, `make cli-reference-check`).
- `Run/RunCommand.swift`: `run` and its options (for example `--mcp-allow`, `--context-size`).
- `Run/RunSupport.swift`, `DaemonLauncher.swift`, `TerminalSession.swift`, `DetachKey.swift`,
  `PasteFilter.swift`, `PasteImport.swift`, `SafeText.swift`: run support and the terminal.
- `Run/AttachCommand.swift`, `PsCommand.swift`, `StopCommand.swift`, `ReviewCommand.swift`,
  `SettingsCommand.swift`.
- `Run/ContextUseCommand.swift`: `aviary context <run>`, with `compact`, `clear` (uses
  `typeContextCommand`) and `export`. `ContextAdviceView.swift`, `ContextReading.swift`,
  `ContextExport.swift`: its text, numbers and export.
- `Shims/ShimsCommand.swift`, `ShimInstaller.swift`.
- Command list now: config, image, shims, run, ps, stop, attach, credential, review, settings,
  context, reference (from `AviaryCommand.configuration`).

## How to add

New command (example `ContextUseCommand`): create `Run/<Name>Command.swift` with a
`ContextCommand` struct; add `<Name>Command.self` to `subcommands` in `AviaryCLI.swift`; add a test
in `Tests/AviaryCLITests/`; run `make cli-reference` to rewrite `docs/cli-reference.md`.

New daemon call from the CLI (example `typeContextCommand`): the call is in
`Run/ContextUseCommand.swift`; the fake for tests is `Tests/AviaryCLITests/FakeDaemon.swift`
and `FakeDaemonContextStubs.swift`. The protocol side is in `aviarykit.md`.

Setting shown in the CLI (example `contextWarnAt`): `Run/ContextAdviceView.swift`.

## Tests

Folder `cli/aviary/Tests/AviaryCLITests`. Target `AviaryCLITests`.
Command: `swift test --filter AviaryCLITests`.
Context tests: `ContextCommandTests.swift`, `ContextCommandCLITests.swift`,
`ContextAdviceCommandTests.swift`. Reference: `RunFlagsAndReferenceTests.swift`.
