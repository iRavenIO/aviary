# App map

Folder: `apps/Aviary`. The macOS app (SwiftUI). Logic sits in `Core` (SwiftPM `AviaryAppCore`,
depends on AviaryKit); views sit in `App` and `Features`, built by Xcode from `project.yml`
(`xcodegen generate`). `DesignSystem` is SwiftPM `AviaryDesignSystem`.

## Folders

| Folder | Holds |
|--------|-------|
| `App` | `AviaryApp.swift` (entry), `StatusItemController.swift` (menu bar item) |
| `Core/Sources` | Models, daemon client, view-free logic (target AviaryAppCore) |
| `Core/Tests` | Tests of Core (target AviaryAppCoreTests) |
| `DesignSystem` | Tokens, colors, `Components/` (meter, tables, tab bar), `Colors.xcassets` |
| `Features` | Views by page: Runs, Dashboard, Images, Review, Settings, Setup, Shell, ... |
| `Resources` | `agents/claude-code.json`, `rules/*.json`, `Assets.xcassets`, `Brand` |
| `Tests/AviaryAppTests` | Render tests of the views (Xcode test bundle) |

## Where things are

- `Features/Runs/RunTracePage.swift`: enum `TraceTab`, the run detail tabs: Terminal, Timeline,
  Network, Changes, Memory, Context, Settings.
- `Features/Runs/RunsPage.swift`: the Runs page. One view per tab: `RunTerminalTab.swift`,
  `RunTimelineTab.swift`, `RunNetworkTab.swift`, `RunChangesContent.swift`,
  `MemoryTabView.swift`, `RunContextTab.swift` (with `ContextSplitView.swift`),
  `RunSettingsTab.swift`.
- `Features/Runs/RunSessionPanel.swift`, `RunEventDetail.swift`, `RunListColumn.swift`,
  `RunSettingListEditor.swift`.
- `Features/Shell/RootView.swift`: root. `Features/Sidebar/SidebarView.swift`.
- `Core/Sources/DaemonClient.swift`: the app's XPC client (each protocol method).
- `Core/Sources/AppModel.swift`: the app model. `DaemonSupervisor.swift`: daemon start.
- `Core/Sources/RunSettingsModel.swift`, `RunSettingsLists.swift`, `ContextSettings.swift`:
  the Settings tab model and the context setting rows (use of `RunSettingKey`).
- `Core/Sources/ContextAdviceModel.swift`, `ContextCommands.swift`, `ContextSeries.swift`:
  the Context tab: suggestions, Compact now and Clear, the chart.
- `Core/Sources/RunTraceModel.swift`, `RunTimelineModel.swift`, `TraceLanes.swift`,
  `EventFeed.swift`, `EventRows.swift`, `EventDetail.swift`: the trace events.
- `Core/Sources/RunChangesModel.swift`, `ReviewModel.swift`, `ReviewListModel.swift`.
- `Core/Sources/RunNetworkModel.swift`, `NetworkMap.swift`, `GeoMap.swift`.
- `Core/Sources/AgentModelCatalog.swift`: the agents and models the app lists.
- `DesignSystem/Tokens.swift`, `Color+Aviary.swift`, `Components/ContextMeter.swift`.
- `Resources/agents/claude-code.json`: the agent definition; steps in `docs/adding-an-agent.md`.
- `project.yml` (repo root): Xcode targets Aviary and AviaryAppTests, and the build script.

## How to add

Setting key in the app (example `contextWarnAt`): `Core/Sources/ContextSettings.swift` (row
text and checks), `Core/Sources/RunSettingsModel.swift`, `Core/Sources/ContextSeries.swift`;
tests `Core/Tests/ContextAdviceModelTests.swift` and `Core/Tests/ContextSeriesTests.swift`.

XPC method in the app (example `typeContextCommand`): `Core/Sources/DaemonClient.swift` (the
call), `Core/Sources/ContextCommands.swift` (the logic), a view in
`Features/Runs/RunContextTab.swift`; tests `Core/Tests/ContextStage2Tests.swift` and
`Tests/AviaryAppTests/RunContextTabRenderTests.swift`.

New tab: add a case to `TraceTab` in `Features/Runs/RunTracePage.swift`, a view file in
`Features/Runs/`, and a render test in `Tests/AviaryAppTests/`. Render names are listed in
`RENDER_NAMES` in the `Makefile`.

## Tests

- Core: `apps/Aviary/Core/Tests`, target AviaryAppCoreTests,
  `swift test --filter AviaryAppCoreTests`.
- Design system: `apps/Aviary/DesignSystem/Tests`, target AviaryDesignSystemTests.
- Views: `apps/Aviary/Tests/AviaryAppTests`, Xcode target AviaryAppTests, `make test-xcode`.
