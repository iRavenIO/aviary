# M5 wave 10: shell terminals in the run's VM

Asked by the owner on 4 December 2026. Builders follow `docs/plans/builder-rules.md`. One
owner per file. The managing session runs the checks after each task.

## What the owner said

The Terminal page gets one more button, like the side bar toggles. A click opens a part with
a terminal inside the VM, so the person can look around, install or run something. That part
has its own tabs. The tabs are named `bash 1`, `bash 2` and so on, and the person can
rename a tab. Everything is done by clicks.

## What was found

- The guest has one pty, the agent's, on vsock port 1021; one host connection at a time
  (`guest/linux/internal/run/hub.go:90-97`). Ports: 1020 control, 1021 terminal, 1022
  events, 1023 bulk; any other port is refused (`internal/agent/agent.go:264-268`). There
  is no message that starts a second process (`proto/run.go:154-159`).
- The agent runs as the guest user in the working folder, in a new session, with a fixed
  environment (`run.go:246,310-321`, `process.go:60-96`, `env.go:27-45`).
- `aviary-guest` is part of the base image, and its hash is part of the project image key
  (`daemon/aviaryd/Images/ImageKey.swift:272,312`). A changed guest makes every project
  image out of date; the next start rebuilds it (minutes).
- The VM's only network device leads to the gateway, so a shell is under the same network
  rules as the agent. No document forbids a person's shell in the VM.
- The agent terminal's output is recorded (`terminal.cast`); its input never is.

## Rulings

- **J1** Guest. A new vsock port 1019 carries shell terminals (below 1024, as amendment A1 requires; the first draft said 1024, which an unprivileged guest process could bind). Each host connection to it
  is one shell. The frames are those of port 1021 (`proto/terminal.go`). The first frame
  from the host must be a resize (rows, columns); the guest then starts `/bin/bash -l` on
  a new pty, as the agent's user, in the run's working folder, in a new session, with the
  agent's environment (the same builder as the agent's, with TERM). Data and resize work
  as on 1021. When the shell ends, the guest sends the exit frame and closes. When the
  host closes the connection, the guest ends the shell's session (SIGHUP, then SIGKILL
  after 2 seconds) and closes the pty. At most 8 shells at once; a further connection gets
  one stderr frame with a plain sentence and is closed. A connection before the run is
  configured, or after the agent has exited, is refused the same way. All shells are ended
  before the flush at the end of the run starts, and no new one is taken after that. A
  first frame that is not a resize, an over-long frame or 10 seconds with no first frame
  closes the connection. The guest's protocol number goes from 2 to 3.
- **J2** Daemon. A new XPC call `openShell` (run id, rows, columns) answers with a socket
  that carries `TerminalFrame`s, as `attachRun` does. Running runs only; it wakes a run
  from standby first. The daemon opens one guest connection on port 1019 per shell and
  relays both ways with bounded buffers; a slow side never grows memory. A guest that
  speaks protocol 2 gets the error "This run's image is older than shell terminals.
  Start the run again to rebuild it." At most 8 shells a run on the daemon's side too.
  Closing the socket closes the guest connection, and the reverse. Shell terminals are
  not recorded: neither input nor output goes to `terminal.cast` or to the trace. While
  a shell is open the run does not go to standby by itself. Protocol 14, amendment C35.
- **J3** App. The Terminal tab's control row gets a toggle button after Pause, with the
  help text "Shell terminals". It opens a part below the agent's terminal, with a divider
  the person can drag (between a fifth and four fifths of the height). The part has its
  own tab row: one tab per shell, a "+" that opens a new shell, and a close mark on each
  tab. The first click on the toggle opens `bash 1` when no shell is open. New tabs are
  named `bash <n>` with the next unused number. A double click on a tab, or "Rename" in
  its context menu, lets the person type a name (1 to 40 characters, control characters
  removed); Return keeps it, Escape leaves it. Closing a tab ends its shell with no
  question. Hiding the part keeps the shells. A shell that ends by itself keeps its tab
  with the line "Shell ended." until it is closed. The shells and names of a run live as
  long as the app runs and the run is Running; they are kept when the person looks at
  another run and comes back. The toggle is off for a run that is not Running. Guest
  text is untrusted: the tab name never comes from the guest (no title escape is
  followed). The file drop of wave 9 keeps going to the agent's terminal.
- **J4** Not in this wave: shell terminals in the CLI, recording, a drop of files into a
  shell, tabs that survive a restart of the app.

## Tasks and owners

| Task | Owner files | After |
|---|---|---|
| W10-GUEST-1 (J1), boundary | `guest/linux/internal/proto/` (port, protocol number), `internal/agent/agent.go` (port routing), new `internal/run/shell*.go`, the lines of `run.go` it needs, Go tests | |
| W10-DAEMON-1 (J2), boundary | `daemon/aviaryd/Telemetry/GuestChannels.swift`, a new `daemon/aviaryd/Telemetry/ShellRelay.swift`, `RunCoordinator.swift` (open, limit, standby, end), the XPC files, `ProtocolVersion.swift`, the service files, the guest protocol number on the Swift side, `apps/Aviary/Core/Sources/DaemonClient.swift` (`ShellClient`), the fakes, amendment C35, tests | |
| W10-APP-1 (J3) | `apps/Aviary/Features/Runs/RunTerminalTab.swift`, a new `RunShellPanel.swift`, a new Core model `apps/Aviary/Core/Sources/RunShells.swift`, tests and render tests | DAEMON-1 |

GUEST-1 and DAEMON-1 get one independent review before the commit.

## Checks

Per task: the package's own tests and lint. Per group: the full gate. The owner's steps go
into `docs/owner-test-plan.md`, section 20.

## Result (4 December 2026)

All three tasks are built. Gate: Go with the race detector, build, eleven Swift suites,
Config, lint, Xcode tests and the app build pass. Under load two `DiffRunnerTests` failed on
timing; the suite passed alone. They are not in code this wave changed.

The independent review of GUEST-1 and DAEMON-1 (`.build/w10-review-1.md`, not committed)
found 0 High, 3 Medium and 9 Low. Fixed Mediums: fast output no longer ends a shell (the
daemon holds the guest back; a shell is closed only after 30 seconds with nothing read by
the app); the A1 probe covers port 1019 and its test is strict again; a closed app socket
is seen at once, also while a write to the guest waits. The Lows are fixed too (the guest's
refusal sentence and the exit frame reach the app, signals only to a live session, one time
limit for all shells at the flush, tests for groups and for 16 parallel connects, C35 says
what the code does). The fixes had no second independent review.

Decisions taken while building:

- J1: the port is 1019, not 1024 as first written: 1024 is the first port an unprivileged
  guest process can bind, which amendment A1 forbids. Found by the guest's builder.
- J1: rows or columns of 0 close the connection; values over 1000 are lowered to 1000. A
  write to the host that takes over 10 seconds drops the shell. At the flush the shells are
  killed at once, to keep within the host's 5 second wait.
- J2: the daemon parses the guest's frames and encodes them again, so the app only gets
  frames the daemon made. `ShellClient.openShell` answers with a `TerminalLink`.
- J3: a run on standby keeps its shells, with the part hidden and the toggle off. The part
  starts at 0.4 of the height; a shell opens at 24 by 80 until its view reports a size.
  The app tells the guest's refusal from output by its form (one short plain sentence, then
  the close). Leaving the rename field without Return keeps the old name.

Not proven: nothing ran on Linux or in a VM, and nothing in the real app. The owner's steps
are in section 20 of `docs/owner-test-plan.md`.
