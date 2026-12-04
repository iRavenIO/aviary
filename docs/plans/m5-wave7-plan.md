# M5 wave 7: the session panel grows, and the pages are redrawn

Asked by the owner on 4 December 2026. Builders follow `docs/plans/builder-rules.md`. Builder
agents use the stronger model at medium effort (project rule). One owner per file. The
managing session runs the checks after each task and reviews the rendered images itself.

## What the owner asked for

1. Change the agent's model and effort from the right panel.
2. See all tokens the run used, above the context meter, in detail: input, output, cache.
   The whole run, subagents included.
3. A Background tasks section. A click on a task opens a window with its whole log and the
   whole command. Where the command ran a file (for example a Python file), a click shows
   the file's content. "Not essential; bring what the data has."
4. Redesign the other pages, such as the Dashboard.

## What the data has (checked on 4 December 2026)

- Each model answer gives one `context` event with `model`, `inputTokens`, `outputTokens`,
  `cacheReadTokens`, `cacheWriteTokens`, `contextTokens`, `contextWindow` and `side` = 1 for a
  call with no tools (`gateway/internal/anthropic/decoder.go`, `finishMessage`). Subagent
  calls are events of the same run. `SessionUse` (`apps/Aviary/Core/Sources/SessionUse.swift`)
  already sums them, but joins cache read and cache write and shows no split.
- Tool calls are `tool` events with their input (`TraceKeys.input`, `EventDetail.toolInput`)
  and their result. A background command is a tool call whose input says so. No other record
  of background tasks exists.
- The agent's arguments come from `run.agent.args` (levels A, P, R) and from the agent
  definition (`daemon/aviaryd/Images/AgentDefinition.swift`). There is no model or effort key.
- The right panel is `RunSessionPanel`, inside `apps/Aviary/Features/Runs/RunTracePage.swift`.

## Rulings

- **G1** Tokens. The panel gets a Tokens section above the context meter: Input, Output,
  Cache read, Cache write and Total, summed over every model call of the run, side calls and
  subagents included. Below it one line per model with that model's total, when the run used
  more than one model. Numbers the agent did not report show "Not reported". No cost is
  invented: the cost line shows only what the events carry. App only, no protocol change.
- **G2** Background tasks. A task is a tool call of the trace whose input asks to run in the
  background (for Claude Code: the shell tool with `run_in_background` true; the builder
  reads the real trace contract and the fixtures, and adds the other agents only where their
  input says the same). The section lists each task with its command's first line, its state
  (running, ended, failed, unknown) and its time. A click opens a window in the style of the
  event detail window (ruling E28) with: the whole command, the whole log the trace holds
  (the call's result and the results of the later calls that read or stop that task), and
  the files the command names. A file opens with its content when the run's data holds it
  (a write of that file in the trace, or the file history of wave 6 step 3); else the window
  says the content was not recorded. All text is untrusted guest text: it goes through the
  same guards as the event detail window, and no path is opened on the Mac. With no task the
  section says "No background tasks." App only.
- **G3** Model and effort. The panel gets two pickers under the settings. The choice is saved
  for the project and holds from the next start or Resume of a run, as agent permissions do
  (wave 3): a running agent is not touched, and the panel says "From the next start". The
  daemon keeps the choice in the project file under `run.agent` as two new keys, `model` and
  `effort`, levels A and P, and passes them to the agent through the agent definition, which
  says how (`modelArgs`, and `effortArgs` or `effortEnv`); an agent whose definition names
  none offers no picker. The values are checked against a strict pattern (letters, digits,
  `.`, `-`, `_`, `[`, `]`, at most 64 characters) and the effort against the list the
  definition gives, so no value becomes an argument of its own. The builder reads the
  agent's own documentation for the real flag and the real effort levels and does not guess;
  if no documented way exists for effort, effort is left out and the report says so. This
  is a schema change: an amendment in `docs/v1-amendments.md`, protocol 12.
- **G4** Pages. Dashboard, Images, Settings and Review are redrawn with the design system's
  tokens and components only: a clear title row, cards with one subject each, the numbers
  that matter first, an empty state with one sentence. No new data, no new protocol call.
  The Dashboard shows: runs now (running, standby, waiting), the newest runs with their
  state and a click to open, changes waiting for review, disk use and free disk, the
  daemon's state. Each page has render tests in dark and light.

## Tasks and owners

| Task | Owner files | After |
|---|---|---|
| W7-APP-1 tokens (G1). Moves `RunSessionPanel` to its own file first. | `Core/Sources/SessionUse.swift`, its tests, new `Features/Runs/RunSessionPanel.swift`, the panel's part of `RunTracePage.swift`, panel render tests | |
| W7-APP-2 background tasks (G2) | new `Core/Sources/BackgroundTasks.swift` and tests, new `Features/Runs/BackgroundTasksSection.swift`, new `Features/Runs/BackgroundTaskDetail.swift`, one hook in `RunSessionPanel.swift` | APP-1 |
| W7-DAEMON-1 model and effort (G3), daemon, schema, protocol, CLI text | `schemas/`, generated config types, `AgentDefinition.swift`, run launch, `LiveServeServices.swift`, protocol files, amendment | |
| W7-APP-3 model and effort pickers (G3) | `Core/Sources/SessionSettings.swift`, `DaemonClient.swift`, `SessionSettingsView.swift`, tests | DAEMON-1, APP-2 |
| W7-APP-4 pages (G4) | `Features/Dashboard`, `Features/Images/ImagesPage.swift`, `Features/Settings/SettingsPage.swift`, `Features/Review/ReviewPage.swift`, their render tests | |

W7-DAEMON-1 gets an independent review before its commit (values reach a command line).

## Checks

Per task: the package's own tests and `make lint-swift`. Per group: the full gate
(`.build/w6-gate.sh`). The owner's steps go into `docs/owner-test-plan.md`, section 17.

## Result (4 December 2026)

All five tasks are built. Gate: build, eleven Swift suites, Config, lint, Xcode tests and
the app build pass. Under load one standby test, two `DiffRunnerTests` and the Go
`TestFullRun` failed on timing; each passed alone (the diff suite on its second run alone).
The independent review of W7-DAEMON-1 (`.build/w7-daemon1-review.md`, not committed) found
0 High, 0 Medium and 5 Low: a future definition with a bare `{model}`; a person's own
`--model` in `run.agent.args` wins without a warning; an older image without `--effort`;
the pattern refuses names with `@`, `:` or `/`; two test gaps (hand-edited file to launch,
a refused value stays out of the daemon log). All five stay open and are in the owner's
test plan, section 17.

Decisions taken while building: effort is a flag, so there is no `effortEnv`; a stored value
outside the schema pattern stops the run with a configuration error rather than being
skipped; the three token rows of the Agent group were removed because the Tokens group
shows them; the panel passes its blob loader so the task window shows whole text; the
background task type is `RunBackgroundTask`; the file history is not used for file content
(the panel has no client for it).
