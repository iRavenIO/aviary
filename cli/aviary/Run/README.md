# Run

The commands about runs: start, attach, stop, list, review, export and connect.

## What is here

| File | Content |
|---|---|
| `RunCommand.swift, PsCommand.swift, StopCommand.swift` | `run`, `ps`, `stop` |
| `TaskRun.swift` | `run --task`: waits for the end of a task, prints its result as text, a patch or JSON, and gives the exit status. It tells a pause, looks for the daemon again without opening the app, and lets Control-C end it while it prints |
| `PatchWriter.swift` | `--output patch`: a unified diff of the changed files that `git apply` takes |
| `KeepRunningCommand.swift` | `keep-running`: keep a live run up, or end that; `ps` also lists runs that wait to come back |
| `AttachCommand.swift, TerminalSession.swift, DetachKey.swift` | `attach`; Ctrl-] detaches. A task with nobody there is shown only: nothing is sent, and Control-C leaves the view |
| `PasteFilter.swift, PasteImport.swift` | Files pasted into the terminal go into the run |
| `ReviewCommand.swift, ReviewListing.swift, ReviewMacSync.swift` | `review` |
| `ContextUseCommand.swift, ContextReading.swift, ContextExport.swift, ContextFilesCommand.swift` | `context` |
| `ActivityCommand.swift, NetworkCommand.swift, ListSupport.swift` | `activity`, `network` |
| `AccessCommand.swift` | `access`: access requests, also for the SSH key |
| `ContainersCommand.swift` | `containers` |
| `SettingsCommand.swift` | `settings` |
| `SSHConfigCommand.swift, SSHProxyCommand.swift` | `ssh-config`, `ssh-proxy` |
| `RunExportCommand.swift, LogExportFile.swift, ExportProjections.swift` | `run export`, the export file and its check |
| `DaemonLauncher.swift, RunSupport.swift` | Reaching the daemon; test seams |
| `SafeText.swift` | Makes daemon text safe to print |

## How to use it

With the app running the preview, list its active runs:

```sh
~/.aviary-preview/bin/aviary ps
```

## Depends on / used by

Part of the `aviary` target ([`Package.swift`](../../../Package.swift)). See
[the command's README](../README.md).

## Rules here

- The daemon is not trusted for terminal output: its text passes `SafeText`.
- A run id is checked before the daemon sees it.

## Tests

```sh
swift test --filter AviaryCLITests
```
