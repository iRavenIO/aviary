# Logging plan

Owner's request, 8 December 2026: every change, at every level, is logged, so a fault can be
traced to the level where it happened.

## Rules

- One subsystem, `com.iraven.aviary`, one category per level. The helper is `AviaryLog`
  (`shared/AviaryKit/Sources/AviaryKit/AviaryLog.swift`).
- A change is a `notice` line and stays in the log. A read that worked is a `debug` line. A
  failure is an `error` line with the error's code and sentence.
- No line holds a secret, a credential, a file's content or a file name (ruling L11). A run
  id, a VM id, a host, a port, a mode and an error sentence are allowed.
- Every line is public (`privacy: .public`), so it can be read without a profile.

## Levels

| Level | Category | Where | What one line says |
|---|---|---|---|
| App page | `app` | `AppLog` (Core); the error fields of each page model | The sentence a page showed, with the page's name |
| App panel | `session-settings` | `SessionSettingsModel.confirmNetworkMode` | A network switch skipped, sent or failed |
| App to daemon | `client` | `DaemonConnection.call` | Each call: name, ms, outcome |
| Daemon API | `api` | `DaemonAPI.respond` | Each call received: name, ms, outcome or refusal |
| Run | `runs` | `StoredRunRecords.move` | Each run state move, `from -> to`, or why it failed |
| VM | `vm` | `VMManager.updateVM`, `stop(_:fault:)`, `pauseAll`, `resumeAll` | Each VM state, a stop for a fault, pausing and resuming all |
| Gateway | `gateway` | `RecordSink` (runs and build VMs), `HelperSupervisor` | Each refused connection and blocked request: host, port, reason |
| Config | `config` | `ConfigStore` | Each load and save (already in place) |
| Auto | `auto` | `RunCoordinator.start` | Each run start under Auto: model, reason, effort, context (C81) |
| Terminal | `terminal`, `clipboard` | `TerminalFanOut`, `TerminalClipboardGate` | Terminal attach faults; each clipboard refusal and its reason |

A call that reaches neither side shows as an `app` line with no `daemon` line. A call the
daemon refused shows on both sides with the same sentence.

## Reading the log

    scripts/collect-logs.sh 30m

It writes the last 30 minutes to a file in `$TMPDIR` and prints the refusals and errors.
By hand (in zsh `log` is a built-in, so use the full path): `/usr/bin/log show --last 30m --debug --predicate 'subsystem == "com.iraven.aviary"'`.

## Not covered

- The guest (inside the VM) logs to its own console, kept in the run's folder, not here.
- Each allowed network request stays in the run's events, not in the system log.
