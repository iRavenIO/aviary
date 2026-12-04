# M5 wave 12: the run's Settings tab, CLI flags and reference, further folders, notice of a changed Mac copy

Second wave of `docs/plans/roadmap-after-wave10.md`. Asked by the owner on 4 December 2026.
Builders follow `docs/plans/builder-rules.md` and use the stronger model at medium effort.
One owner per file. The managing session runs the checks after each task.

## What the owner said

- A Settings tab per run. In it later: ports, further folders of the Mac in the VM at
  exactly the Mac's path (chosen with a folder picker), and a notice when the Mac's copy
  changed (the code and the further folders; there may be no git).
- All of it as CLI flags, short and long (`-p`, `--port`), with full documentation in the CLI.
- Settings per project.

## What exists (from `.build/w11-find-config.md`, 4 December 2026)

- Four levels (G, A, P, R); keys and their levels in `schemas/defs-v1.schema.json`; the run
  level goes through `StartRunRequest` (`LiveRunParts.swift:738-779`).
- Each saved setting has its own XPC call today (model, effort, permissions: C33).
- The CLI has long flags only, except `-i`, `-f` and `-h`; no cpus, no memory, no reference.
- One virtiofs share per VM (MC-2); the workspace is a clone bound onto the Mac's path;
  forbidden roots A8; the guest refuses system mount roots.
- Nothing watches the Mac's project folder; a change there is seen only at Apply.
- No folder picker in the app.
- The app does not read `images.autoRebuild` (left open by wave 11).

## Rulings

- **L1 Settings tab.** The run page gets a sixth tab, Settings, after Memory. It lists the
  run's settings in groups: Agent (model, effort, permissions), Virtual machine (profile,
  CPUs, memory), Network (mode, allowed hosts), Folders (the project folder and further
  folders), Image (the image in use). Each row shows the value, the level it came from
  (Default, Global, Agent, Project, This run) and, where it can be changed, a control. A
  change is saved for the project and holds from the next start or Resume; the tab says so
  in one line. Settings that already change a running run (network mode, permissions,
  model) keep their own calls and their place in the session panel; the tab shows them too.
  Ports and the firewall get their groups in wave 13, not empty groups now.
- **L2 One call for saved settings.** Two XPC calls: `runSettings(runId)` answers the rows
  (key, value, level, whether it can be saved for the project), and
  `setProjectSetting(runId, key, value)` saves one key in the project file. Only keys of a
  fixed list are accepted (those the tab shows and that have level P in the schema); the
  value is checked against the schema before the file is touched; the file is edited as
  text, as C33 does. Anything else is refused. Protocol 16, amendment C37.
- **L3 CLI flags.** Every `run` option has a long name; the often used ones get a short one:
  `-a --agent`, `-P --profile`, `-n --net`, `-A --allow`, `-V --vm`, `-c --cpus`,
  `-m --memory`, `-v --volume`, `-M --model`, `-e --effort`, `-i --interactive` (as today).
  `-p` is kept for `--port` (wave 13), so `--prompt` has no short form. `--cpus` and
  `--memory` are new and go into the request (the daemon already takes them). `--model` and
  `--effort` hold for that run only: `agent.model` and `agent.effort` gain level R
  (amendment C37). Other commands get short forms only where an option is used often; the
  builder lists them in its report.
- **L4 CLI reference.** `aviary reference` prints the whole reference: every command and
  subcommand with its help text, in one text, made from the same strings as `--help`
  (`aviary reference <command>` for one). `make cli-reference` writes it to
  `docs/cli-reference.md`; `make cli-reference-check` fails when the file is out of date
  and is part of lint. Every option and command has a help text that says what it does,
  its values and its default.
- **L5 Further folders (volumes).** A new key `run.filesystem.volumes`, a list of absolute
  Mac paths, levels P and R; CLI `-v --volume <path>` (repeatable); at most 8.
  - The VM keeps its one share (MC-2 unchanged). Each folder is cloned into the run's share
    folder beside the workspace (`volumes/<n>`), with the same clone walk, and the guest
    binds it onto exactly the Mac's path.
  - In this wave a further folder is read-only in the VM. Writing back needs a baseline and
    Apply per folder; that is recorded as open and not built.
  - The same checks as for the project folder: forbidden roots A8 by identity, the scan
    limit, the guest's refused mount roots. A folder that is refused stops the start with a
    message that names the folder and the reason. A folder inside the project folder, or
    one that holds it, or two that overlap, is refused.
  - `.git` and the exclusions of `run.security.exclude` are left out, as for the workspace.
  - Guest protocol 4 (the mount list in the run message). The guest binary changes, so the
    base image is built again by itself (wave 11). Amendment C38.
- **L6 Folder picker.** The Folders group has "Add folder…" (an open panel for one or more
  folders) and a remove control per row. The daemon, not the app, reads the folder; the app
  passes only the path. The row shows a refusal from the daemon in plain words.
- **L7 Notice of a changed Mac copy.** While a run is active the daemon watches the Mac's
  project folder and the run's further folders (FSEvents, as `ShareWatcher` does for the
  share) and compares what changed with the run's baseline by size and time, then by
  content for small files; no git is needed. Excluded paths and `.git` are ignored. When
  something differs, it sends an event with the count and at most 20 paths, at most once
  per 2 seconds. The run page shows a notice: "The Mac's copy changed after this run
  started: N files", with the list. It does not bring the change into the VM: that would
  change the baseline Apply trusts, and is recorded as open. Apply's own conflict check
  stays as it is. Amendment C39.
- **L8 `images.autoRebuild` in the app.** The image list answer carries the key's value;
  the app starts a base build by itself only when it is true (part of protocol 16).

## The faults of the owner's real run of the preview (4 December 2026)

The owner ran the build of waves 9 and 10 and reported five faults. Causes with file and
line: `.build/w12-find-ui.md` (not committed). They are fixed in this wave.

- **L9 Copy from the terminal.** Claude Code turns mouse reporting on, so the drag goes to
  it and the Mac selects nothing; its own copy (OSC 52) is removed by ruling E75. Two parts:
  - Option-drag makes a selection of the Mac's own, which Cmd+C and a right-click "Copy"
    copy. A hint under the terminal says so. The same in the shell terminals.
  - The agent's terminal may set the Mac's clipboard through OSC 52, under these limits:
    set only, never the query; plain text, valid UTF-8, at most 1 MiB decoded, control
    characters other than tab and line break removed; only within 1 second after a mouse
    button was released or a key was pressed in that terminal view; the bytes never reach
    SwiftTerm. The shell terminals get the same. This changes E75 (amendment C40) and gets
    an independent review.
- **L10 Scrolling in the terminal.** The wheel does what iTerm2 does: with mouse reporting
  on it sends wheel reports to the program; on the alternate screen without mouse
  reporting it sends arrow keys; otherwise it moves the scrollback. Both kinds of terminal.
- **L11 File drop.** The terminal view itself takes dropped files, pictures and promised
  files and passes them to the existing drop path (inbox, then the path typed to the
  agent). The page's drop target also takes picture data. The daemon writes one log line
  per import (run, count, bytes, outcome; no names).
- **L12 Map contrast.** New map tokens (`mapLand`, `mapBorder`, `mapDot`) so the land's
  border and the dots have at least 3:1 against what is behind them in both modes, with a
  contrast test. The token table of the specification gains them (amendment C40).
- **L13 Newest first with a time rail.** Timeline and Network show the newest row on top,
  ordered by time then id, so a network row no longer sits below a later row. The time
  stands in a rail at the left. The list follows at the top and keeps the reading place
  when rows arrive while the person has scrolled down. Turn dividers, the new-row count,
  Previous and Next in the detail window and the "dropped" note follow the new order.

| Task | Agent | Owner files |
|---|---|---|
| W12-UI-1 (L9, L10, L11) | builder-boundary | `Core/Sources/TerminalLink.swift`, `Features/Runs/RunTerminalTab.swift`, `RunShellPanel.swift`, `RunFileDrop.swift`, the drop parts of `RunTracePage.swift`, their tests |
| W12-UI-2 (L12, L13) | builder | `DesignSystem/*` (map, tokens, `TimelineRow.swift`), `NetworkTable.swift`, `RunTimelineTab.swift`, the timeline and network models, `RunEventDetail.swift`, their tests and render tests |

W12-UI-1 gets an independent review before the commit. The import log line goes with
W12-DAEMON-2.

## Tasks and owners

Daemon tasks touch shared files (`AviaryDaemonProtocol.swift`, `ProtocolVersion.swift`,
`RunCoordinator.swift`), so they run one after another.

| Task | Agent | Owner files | After |
|---|---|---|---|
| W12-CFG-1 (L3, L5 keys) | builder | `schemas/*`, generated config code, `daemon/aviaryd/Config/*` and its tests: `run.filesystem.volumes` (P, R), level R for `agent.model` and `agent.effort` | |
| W12-DAEMON-1 (L2, L8, all XPC shapes) | builder-boundary | XPC types and protocol 16 (settings calls, `StartRunRequest` fields for volumes, model, effort; the changed-copy event type; `autoRebuild` in the image list), `DaemonClient.swift`, fakes, the daemon's settings service and its tests | CFG-1 |
| W12-GUEST-1 (L5) | builder-boundary | `guest/linux/*` (mount list, read-only binds, guest protocol 4), `ControlMessage.swift`, `daemon/aviaryd/Workspace/*` except `FolderAccess.swift`, the run start's use of volumes, tests | DAEMON-1 |
| W12-DAEMON-2 (L7) | builder | a new watcher of the Mac's folders under `daemon/aviaryd/Changes/`, its wiring in the run's life, tests | GUEST-1 |
| W12-CLI-1 (L3, L4) | builder | `cli/aviary/*`, `Makefile` targets, `docs/cli-reference.md`, tests | DAEMON-1 |
| W12-APP-1 (L1, L6, L7 notice, L8) | builder | `Features/Runs/RunTracePage.swift`, a new `RunSettingsTab.swift`, `Core/Sources` model for it, the base build's start rule in `AppModel.swift`, render tests | DAEMON-2 |

W12-DAEMON-1 and W12-GUEST-1 get an independent review before the commit.

## Checks

Per task: the package's own tests and lint. Per group: the full gate. The owner's steps go
into `docs/owner-test-plan.md`, section 22.

## Result (4 December 2026)

Built: every task of both tables. Protocol 16, guest protocol 4, amendments C37 to C40.

Reviews, each by an agent that had not built the code (reports not committed):

- W12-DAEMON-1: the settings calls. Fixed after it: format characters in a value are
  refused except U+200C and U+200D; an invalid model or effort is refused at the request.
- W12-GUEST-1: the mounts. All findings fixed in W12-GUEST-1b. Left as it is: an excluded
  file is copied into the daemon's private staging and deleted there before the share
  sees it.
- W12-UI-1: the terminal. One high finding: the clipboard gate opened on any key press and
  allowed many writes, so a program could have set the clipboard while the person typed.
  Fixed in W12-UI-1b: only a left or middle mouse release that went to the program opens
  the gate, for 1 second and one write, and a write is refused when the pasteboard changed
  in between. One medium finding that predates this wave: after ESC and a C1 byte the
  output filter and SwiftTerm's parser disagreed; the filter now follows SwiftTerm's
  table. Six low findings fixed. The fixes were checked by tests and mutation checks, not
  by a second review.

Changes to the rulings while building:

- L9: a key press no longer opens the clipboard gate (review of W12-UI-1).
- L11: the shell terminals take no drops (ruling J3: the inbox belongs to the agent).
- L11: the import log line goes to the system log, category `api`.

Open, recorded in section 22 of `docs/owner-test-plan.md`: nothing ran in the real app or
a real VM; writing back from a further folder; bringing a change of the Mac's copy into
the VM; changes made before the watch starts.
