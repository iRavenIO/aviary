# Runs

The Runs page: the list of runs and, for the open run, its tabs, panels and dialogs.

## What is here

| File | Content |
|---|---|
| `RunsPage.swift, RunListColumn.swift` | The page and its list with search and filters |
| `NewRunSheet.swift, DirectShareConfirmView.swift` | Start a run; confirm a Direct mount |
| `RunTracePage.swift` | The tabs of one run |
| `RunTimelineTab.swift, RunEventDetail.swift, TraceRangeLine.swift` | Timeline and its detail window |
| `RunNetworkTab.swift, RunRequestTable.swift, NetworkMapSection.swift` | Network tab, its table that fits every width, and the map |
| `RunTabParts.swift` | What the tabs Timeline, Network, Containers and Memory share |
| `RunContextTab.swift, Context*.swift, RunContextFiles.swift` | Context tab |
| `MemoryTabView.swift, FileHistoryView.swift` | Memory writes and a file's history |
| `RunChangesContent.swift` | Changes tab, over the Review model |
| `RunContainersTab.swift` | Containers tab |
| `RunBrowserTab.swift, RunBrowserConsole.swift, BrowserSheets.swift` | The agent's browser |
| `RunTerminalTab.swift, RunShellPanel.swift` | Terminal and shell terminals |
| `PixelTerminalView.swift` | A terminal whose letters and lines stand in the same columns on every screen |
| `RunSettingsTab.swift, RunSettingListEditor.swift` | Settings of one run |
| `RunSessionPanel.swift, SessionSettingsView.swift, TokenUseBar.swift` | Session panel |
| `RunPlaceViews.swift` | A run on a cluster: the notices above the tabs and the choice for files that wait |
| `KeepRunningGroup.swift` | "Keep running" switch, restart rule, waiting run and list mark |
| `BackgroundTasksSection.swift, BackgroundTaskDetail.swift` | Background tasks |
| `AccessRequestSheet.swift` | The dialog of one access request: a host, a port, a folder, root or the SSH key |
| `AccessRequestParts.swift` | What the request dialog and the request panel share: text from outside in a place of its own, the reason as a quote, the answers |

## How to use it

Build and open the app from the repository root; see [the app's README](../../README.md).

```sh
make app
```

Other suites cover single parts, such as `RunShellRenderTests` and `BrowserRenderTests`.

## Depends on / used by

Views only. The data and the words come from [`AviaryAppCore`](../../Core/Sources/README.md):
`RunTraceModel`, `RunNetworkModel`, `RunSettingsModel`, `RunTimelineModel`, `RunBrowserModel`
and the other `Run*` models.
Shared views come from [`AviaryDesignSystem`](../../DesignSystem/README.md). The app target and
the render tests compile this folder (see [`project.yml`](../../../../project.yml)).

## Rules here

- Text from a run, a VM or a file is shown as plain text.
- A view keeps no rule of its own that a Core model can hold and test.
- The terminal view is SwiftTerm, a dependency of the app target only (see `project.yml`).
- A terminal is dark in light and dark (`TerminalLook`, `terminalGround`). The colours a program writes
  with are not set here; the text, the caret, the selection, the ground and the frame are Aviary's.
- A terminal that cannot be reached says so in its middle (`TerminalUnreachable`), with "Try again"; the
  service's own words are under "Details". There is no caret before it is connected.
- "+" of the run list is filled only while the open tab has no main action of its own.
- Changes: ticks stand only in the file tree. The head of a file says in words what is not ticked.
- The Context tab shows the values of a chart in its head and its key; the pointer moves nothing.
- A question of a page in the browser covers the whole browser when the place of the page is low.
- The right panel has no cards: its groups stand on the ground, each under a `PanelGroupTitle`.
- The Timeline has one card with the lanes and one filter row. It has no key: a mark says what it means
  in its help and to VoiceOver.
- The order of a run's tabs is the order of the cases of `TraceTab`. The tab bar fits itself; do not put
  it in a view that scrolls.
- An access request: Return may give "Allow once" and nothing wider, and nothing at all for root, the
  SSH key and a request without "once" (`AccessRequestPanelText.mainAnswer`). An answer goes to the
  request its button shows, by id. One that allows counts only 0.7 s after the question appeared
  in a window that can be read (`ReadingGate`; hidden and shown again, the time starts again), and
  never from a held key or a second click. No key confirms a Direct mount.
- New Run asks for the task first. What makes the run less safe is said above the buttons,
  where nothing scrolls it away. Return is a new line, Command-Return starts. A task is sent as the run's prompt and is not kept for the folder.
- Option-Command-L closes and opens the run list. A row takes the arrow keys, Return and Space.
  The right and left arrows, or "Show Details" in its menu, open and close the open run's details.

## Tests

```sh
make test-xcode
```

Render suites in `apps/Aviary/Tests/AviaryAppTests`: `RunsRenderTests`, `RunsTraceRenderTests`,
`TimelineRenderTests`, `RunSettingsRenderTests`, `AccessRequestRenderTests`,
`AccessRequestDesignRenderTests`, `NewRunTests`, `NewRunDesignTests`, `DesignRunsRenderTests` (every
width), `DesignRunPartsRenderTests` (marks that touch, focus rings, a gap in the chart).
They write pictures to `.build/render/`.
