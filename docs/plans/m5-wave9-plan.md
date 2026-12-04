# M5 wave 9: files into the VM by drop and paste, and the model list from the agent itself

Asked by the owner on 4 December 2026, after wave 8. Builders follow
`docs/plans/builder-rules.md` and use the stronger model at medium effort. One owner per file.
The managing session runs the checks after each task.

## What the owner said

1. Deleting images stays on the Images page (wave 8, H6 stands).
2. A file dropped on the Aviary page, or on the terminal, must go into the VM and be given
   to the agent. A copied file that is pasted must do the same. In the app and in a terminal.
3. The list of models must come from Claude Code itself, not from a list Aviary keeps.
   And: why are the Mythos and other models he has outside the VM, with the same account,
   not offered inside the VM?

## What was found (4 December 2026, on the owner's Mac, Claude Code 2.1.326)

- Claude Code answers a control request `initialize` on `claude -p --input-format
  stream-json --output-format stream-json --verbose` with `models` (each `value`,
  `displayName`, `description`) and `account` (`subscriptionType`, `apiProvider`), with no
  model call. On the Mac it gave 16 models, Mythos 5.2 and 5.1 among them.
- The same request with an empty configuration folder and only `CLAUDE_CODE_OAUTH_TOKEN`
  set gives exactly the five the VM shows: Default, Sonnet, Fable, Opus, Haiku, and
  `subscriptionType` is empty. The long list is a catalogue of the account that Claude Code
  fetches after a full login and keeps under the account's id
  (`~/.claude/cache/model-catalog`). A run in the VM uses the token of `claude setup-token`,
  which carries no account, so Claude Code there shows only its built-in five. Aviary does
  not filter anything. Not verified: whether the provider lets that token use each of the
  16 models; that shows only in a real run.
- The project reaches the guest as one read-write virtiofs share: `vms/<vm>/share/` on the
  Mac is `/mnt/share` in the guest, and `share/workspace` is bound to the project's own
  path. Nothing writes a file or runs a command in a live run. The terminal is a socket of
  frames (`TerminalLink`); the app has no drop target and pastes text only.

## Rulings

- **I1** Models. The picker's list comes from Claude Code on the Mac, asked with the
  `initialize` request above: once per start of the app, when a picker first needs it, and
  again on "Refresh". The agent definition names the reader (`modelList`); the hand-kept
  `models` list of wave 8 stays only as the fallback when the Mac has no `claude`, the call
  fails or takes more than 20 seconds. Each value is checked against the pattern of
  amendment C33 and dropped when it does not match; at most 64 entries; labels and
  descriptions are untrusted text, cut to 80 characters, shown as plain text. The program
  is looked for in a fixed list of places (`~/.local/bin`, `/opt/homebrew/bin`,
  `/usr/local/bin`), never through a path from a project. It runs in an empty temporary
  folder, with the person's own environment minus every Aviary variable, and is ended at
  the time limit. "Other" stays. The caption says where the list came from. The VM's own
  `/model` list is Claude Code's and is not changed.
- **I2** Files into a run. A new daemon call takes files for a run that is Running and
  copies them into `vms/<vm>/share/inbox/`, which the guest sees as `/mnt/share/inbox/`. It
  answers with the guest paths. Rules: regular files only (no folder, no link, no device);
  the caller hands over open file handles, not paths; at most 20 files a call, 100 MB a
  file, 1 GB in the inbox; the free-disk thresholds of ADR 0007 hold; the name is the last
  part of the given name reduced to letters, digits, `.`, `-`, `_` (at most 100
  characters) behind a counter, created exclusively and without following links, mode 0644;
  nothing outside `share/inbox` is ever written. The inbox goes when the run is deleted.
  If the agent's user cannot read `/mnt/share/inbox` in the guest as it is built today,
  the files go to `<project path>/.aviary-inbox/` inside the workspace instead, and that
  folder is left out of the changes. No change to the guest and no new image. Protocol 13,
  amendment C34.
- **I3** Drop and paste in the app. The open run's page (every tab) takes a drop of files.
  The Terminal tab also takes Paste when the pasteboard holds files or an image; a picture
  with no file becomes `pasted-image.png`. The app hands the files to the daemon (I2) and
  types the guest paths into the run's terminal as one pasted text, separated by spaces,
  with no line end, so the person sends it. A file that lies inside the run's project
  folder is not copied: its own path is typed, since the guest has it at the same path.
  Text on the pasteboard pastes as before. A refusal (not running, too large, a folder)
  shows as one line on the page.
- **I4** Drop and paste in a real terminal. `aviary run` and `aviary attach` cannot see a
  drop; the terminal types the file's path as pasted text. When a bracketed paste is
  nothing but one or more paths of existing regular files on the Mac (as Terminal and
  iTerm write them), the CLI hands them to the daemon (I2) and passes the guest paths on in
  their place; paths inside the project folder and every other paste go through untouched.
  A picture on the pasteboard cannot be taken this way.
  Changed after the review (4 December 2026): a terminal cannot tell a dropped file from
  pasted text, so the CLI never takes a path with a hidden part (a part that starts with
  `.`, such as `~/.ssh`), a path under `~/Library`, a symbolic link, or a file the person
  cannot read; such a paste goes through untouched. `--no-paste-files` and
  `AVIARY_NO_PASTE_FILES=1` turn the whole behaviour off. The keyboard stays live during a
  hand-over: Ctrl-C or the detach key cancels it. The limit of a hand-over is 30 seconds.

## Tasks and owners

| Task | Owner files | After |
|---|---|---|
| W9-DAEMON-1 (I2), boundary | `AviaryDaemonProtocol.swift`, `ProtocolVersion.swift`, `DaemonAPI.swift`, a new `daemon/aviaryd/Runs/RunInbox.swift`, the lines of `RunCoordinator`/`VMManager` it needs, `apps/Aviary/Core/Sources/DaemonClient.swift`, amendment C34, tests | |
| W9-APP-2 (I1) | new `apps/Aviary/Core/Sources/AgentModelCatalog.swift`, `SessionSettings.swift`, `SessionSettingsView.swift`, `claude-code.json`, `AgentDefinition.swift` (the new key only), tests | |
| W9-APP-1 (I3) | `RunTerminalTab.swift`, `RunTracePage.swift`, `RunsPage.swift` (drop only), a new Core model, tests | DAEMON-1 |
| W9-CLI-1 (I4) | the CLI's attach input path, tests | DAEMON-1 |

W9-DAEMON-1, W9-APP-1, W9-CLI-1 and the reader of W9-APP-2 get one independent review
before the commit.

## Checks

Per task: the package's own tests and lint. Per group: the full gate. The owner's steps go
into `docs/owner-test-plan.md`, section 19.

## Result (4 December 2026)

All four tasks are built. Gate (second run, after the fixes): Go with the race detector,
build, twelve Swift suites, Config, lint, Xcode tests and the app build pass. Under load
two `DiffRunnerTests` and the Go test `TestSetModeClosesOpenConnectionsTheRulesDoNotAllow`
failed on timing; each passed alone. None is in code this wave changed.

Two independent reviews (`.build/w9-review-1.md`, `.build/w9-review-2.md`, not committed):

- Daemon and model reader: 1 High, 2 Medium, 9 Low. Fixed: the inbox size sum could
  overflow on sparse files the guest made (High); parallel imports could pass the limits
  together (Medium, now one import at a time); the reader ended only its direct child
  (Medium, now its own process group, ended as a group).
- App and CLI: 1 High, 3 Medium, 11 Low. Fixed: a pasted path uploaded silently in the CLI
  (High, now the refusals and the option of ruling I4); the CLI followed links (Medium);
  the keyboard was dead during a hand-over (Medium). Kept: "inside the project" is judged
  by the run's working folder, because the run's record carries no project root (Medium;
  the safe side is a copy).

The managing session read the main fixes itself; they had no second independent review.
Open points are in `docs/owner-test-plan.md`, section 19.

Decisions taken while building:

- I1: the reader is `AgentModelCatalog`; the definition's key is `launch.modelList`. The
  program's place is skipped unless it and its folder belong to the person or root and
  others cannot write there. `CLAUDE_CONFIG_DIR` stays in the environment, because the
  login lives there; `ANTHROPIC_AUTH_TOKEN`, `ANTHROPIC_BASE_URL` and `NODE_OPTIONS` go.
  The app knows Claude Code by its `models` list, since the policy reply names no agent.
- I2: the inbox is `share/inbox`; spike 2 shows the guest's user can read it. A copy must
  leave 2 GB free. The inbox holds at most 4096 entries. The type is `RunFileInbox`.
- I3: a drop on another tab switches to Terminal and types the paths when the terminal
  shows output; text that waits is dropped after 30 seconds or when the run changes. The
  daemon's answer is checked against the inbox path form before it is typed.
- I4: see the ruling's change above. The error line is written only when standard error
  is not a terminal.
