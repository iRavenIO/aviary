# M5 wave 8: the owner's look at wave 7 in the real app

Asked by the owner on 4 December 2026, with pictures of the preview. Builders follow
`docs/plans/builder-rules.md` and use the stronger model at medium effort. One owner per file.
The managing session runs the checks after each task.

## What the owner said

1. The Model picker shows Default, fable, opus and sonnet. Claude Code in the VM offers also
   Haiku, and his own Claude Code offers many more. Why are not all models there?
2. The terminal should be a little more transparent.
3. The Dashboard does not fill the page and has too little detail.
4. Settings must be able to clear the data that is on the machine.
5. The Context part of the panel is nearly empty (he showed a context view with a split by
   kind: messages, tools, system prompt and so on).
6. The right panel belongs to the Runs page only and must not show elsewhere. Its height
   should be like the run list's. The run list should open and close too. This takes back
   his earlier wish for the right panel on every page (finding F4).

## Rulings

- **H1** Right panel and run list. The right panel is a column of the Runs page, not of the
  window: it starts below the top row, at the same height as the run list, and no other page
  shows it or its toggle. The window's inspector goes. On Runs the top row holds, from the
  left: the sidebar's toggle, a toggle for the run list, and at the right end the toggle for
  the right panel. Hiding the run list keeps the open run. Both choices are remembered. This
  changes F4 and E100 in these points.
- **H2** Models. The list of models is Claude Code's own and depends on its version and on the
  account; Aviary does not filter it, and `/model` in the terminal still works. The picker
  offers the names the definition lists: now also `haiku` and the full names of the current
  models, each with a readable label. A last entry, "Other", takes any name the daemon's
  pattern allows (amendment C33), so a model not in the list can be chosen. A stored name
  that is not in the list shows as itself.
- **H3** Terminal. The terminal's background is more transparent: the window shows through
  a little more. Text contrast stays at or above the design system's rule.
- **H4** Dashboard. The page uses the whole width (so do Images and Settings: the page
  layout has no fixed greatest width; long text lines keep a readable limit). The Dashboard
  shows more of what the app already knows, with no new protocol call: the stat tiles; the
  recent runs with project, state, age, size, changes to review; for the newest runs their
  token total and model when the list already carries them (else left out); the base image;
  disk use; the background service; the start command.
- **H5** Context split. The gateway already reads each request's `system`, `tools` and
  `messages`. The `context` event gets the sizes of these parts in bytes (system prompt,
  tool definitions split into the agent's own and `mcp__` tools, messages split into the
  person's text, the agent's text, tool calls and tool results, and reminders). The panel
  shows them under the meter as shares of the reported context tokens, marked "estimated",
  with a coloured bar. No content is added to the event, only sizes. Events of older runs
  have no sizes; the panel then shows the meter alone.
- **H6** Clear data. Settings gets a Data card: the number of ended runs and the space they
  use, and "Delete all ended runs". A window asks first and says what goes (the record,
  changes not yet applied, checkpoints) and that it cannot be undone. It uses the existing
  delete call for each ended run; runs that are active are left. Images are deleted on the
  Images page, as now. Nothing outside the app's data folder is touched.

## Tasks and owners

| Task | Owner files |
|---|---|
| W8-APP-1 (H1) | `Features/Shell/RootView.swift`, `ShellPanels.swift`, `Features/Runs/RunsPage.swift`, `RunTracePage.swift` (panel placement only), navigation state, shell render tests |
| W8-APP-2 (H2, H3) | `Resources/agents/claude-code.json`, `Core/Sources/SessionSettings.swift`, `Features/Runs/SessionSettingsView.swift`, the terminal tab's view files, their tests |
| W8-APP-3 (H4) | `Features/Dashboard/*`, the design system's `PageLayout`, their render tests |
| W8-GW-1 (H5) | `gateway/internal/anthropic/*`, the event keys, `Core/Sources/SessionUse.swift`, the context meter in `Features/Runs/RunSessionPanel.swift`, tests |
| W8-APP-5 (H6) | `Features/Settings/SettingsPage.swift`, a new Core model and its tests |

W8-GW-1 reads untrusted input and gets an independent review before its commit.

## Checks

Per task: the package's own tests and lint. Per group: the full gate. The owner's steps go
into `docs/owner-test-plan.md`, section 18.

## Result (4 December 2026)

All five tasks are built. Gate: Go with the race detector, build, twelve Swift suites,
Config, lint, Xcode tests and the app build pass. Under load `TestFullRun`,
`TestSetModeClosesOpenConnectionsTheRulesDoNotAllow`, two `DiffRunnerTests` and the
ten-thousand-files timing test failed; each passed alone. None of them is in code this wave
changed.

The independent review of W8-GW-1 (`.build/w8-gw1-review.md`, not committed) found 0 High,
1 Medium and 9 Low. The Medium is fixed: blocks of no counted kind (images, documents,
redacted thinking, unknown types) have their own size, `otherBytes`, and their own row
"Images and other", so their tokens are no longer spread over the other rows. Fixed Lows:
the keys are in `docs/trace-contract.md`; the rows never add up to more than the window;
the rows add up exactly to the reported tokens; tool results no longer count joiners and
marks; tests for a request with every kind of part and for "sizes only". The managing
session read the fix itself; it had no second independent review.

Decisions taken while building:

- H1: the right panel is a fixed column of 240 points on Runs; it cannot be dragged wider.
- H2: the labels of the models are made in the app from the names; the definition lists
  names only. The cause of the shorter list in the VM's own `/model` was not found out.
- H3: the terminal's background has opacity 0.7.
- H4: the page layout has no greatest width; text lines keep 720 points. The recent runs
  are a table; token total and model are left out because the run list does not carry them.
- H5: nine sizes, all or none; an event with the older eight still shows the split. The
  rows "Your text", "Agent text" and "Latest answer" (the output of the call) are the
  app's names. The split is for display only and must never decide anything.
- H6: the delete runs one ended run after the other with the existing call and stops on
  the first error with the count done so far. Cancel is the default button.
