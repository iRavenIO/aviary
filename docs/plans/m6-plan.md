# M6 plan, part a: the app shell for the preview

Written 2 December 2026 by the managing session under the standing go-ahead.
Scope: amendment C4 (`docs/v1-amendments.md:246-274`). The rest of M6 (every screen of
ADR 0006) is part b and is planned after M3.

Result wanted: the owner opens `Aviary.app`, reads on the first screen what the preview does
not protect, builds the base image from the app, starts a run from a terminal with one
command the app shows, and sees that run in the app.

## 1. Rulings

| Id | Ruling |
|---|---|
| S1 | The sidebar of the preview has two groups. Real: Dashboard, Runs, Images, Settings. "COMING SOON": Review, Timeline, Gateway. C4 is later than ADR 0006 and wins where they differ (ADR 0006 defers the Dashboard). The Projects page of M0 stays in the tree and is not in the preview's sidebar; it returns in part b. |
| S2 | Dashboard is the first screen. It is not the per-run Dashboard tab of spec 5.6 (that needs metrics, M5). It shows, top to bottom: the preview notice (S3); the background service state; the base image state with the action it needs; the count of active runs with the newest three; "Start a run" with the command of S7 and a Copy button. |
| S3 | The preview notice is always visible on the Dashboard and cannot be closed. Text, exactly: title "Preview build"; body "This build does not keep Aviary's main security promise. The network of a run is not controlled, and your keys are not kept out of the VM. Use it only with projects and keys you would give the agent directly." The README gets the same words. |
| S4 | A "Coming soon" page shows a title, the words "Coming soon", what the feature will do in two or three sentences, and what the preview does instead. It has no button, field, toggle, list row or tab. Review: "changes leave as an output folder" with no path control (the Runs page shows the folder). Timeline: nothing is recorded. Gateway: traffic goes through the base network stack; no proxy, no credential injection, no network policy. |
| S5 | The preview is a Debug build (C4: no signing; ruling R4 of M2 makes an unsigned Release build refuse every connection). It never uses the real `~/.aviary` or `~/Library/Application Support/Aviary`. Its configuration root is `~/.aviary-preview` and its data folder is `~/Library/Application Support/Aviary Preview`. The variables `AVIARY_ROOT` and `AVIARY_DATA_ROOT` replace them (trials and tests use folders under `~/Library/Caches/aviary-m6-*` or a temporary folder). |
| S6 | The app owns the daemon in the preview. At launch it registers `aviaryd serve --root <root> --data-root <data> --app-contents <bundle>/Contents` with `launchctl bootstrap gui/<uid>` from a plist written inside the root, exactly as the integration runner does (M2 ruling R3; label `com.iraven.aviary.preview.<8 hex>`, service `ServiceName.debug(root:)`). It waits for `hello` (10 s). At quit it runs `launchctl bootout` and waits until the label is gone (the daemon holds the data folder until it exits); a build child still running is cancelled and the daemon is not registered again. If the label is already loaded at launch (a crash left it), it boots it out first. The plist is built with `PropertyListSerialization`. `SMAppService` stays M2b. |
| S7 | The command of the preview is a wrapper script the app writes at launch: `<root>/bin/aviary` (mode 0755), content `#!/bin/sh` and `AVIARY_ROOT='<root>' exec '<bundle>/Contents/Helpers/aviary' "$@"` with single quotes escaped. The Dashboard shows `~/.aviary-preview/bin/aviary run` (the real path, with `~` for the home folder) as the command to type in a project folder. The app changes no shell file and no `PATH`. |
| S8 | Base image build from the app. The daemon holds the data folder, and `aviaryd base build` needs it (M2 ruling R13), so the app: refuses when a run is active; boots the daemon out; runs `<bundle aviaryd> base build --agent claude-code --root .. --data-root .. --app-contents ..` as a child and shows its output lines (last 500) and its exit status; then registers the daemon again, also after a failure or a cancel (SIGTERM to the child). The button shows the free disk space beside it. Project images are built by the daemon at run start (R13). Moving this behind XPC stays M2b. |
| S9 | One new daemon method: `listImages` -> `[ImageSummary]` (read only). `ImageSummary`: `kind` (`base` or `project`), `agentId`, `projectId?`, `version`, `status` (a string enum in AviaryKit named `ImageDisplayState`, because `ImageState` already names the stored state, with the cases of spec 5.13: ready, building, outdated, buildFailed, missing, inUse), `digest?`, `sizeBytes?`, `builtAt?`. The daemon fills it from `ImageQueries` and the status logic it has. The protocol version stays 1: the method is additive and the app and the daemon ship in one bundle. The app never imports `AviaryImages`, so the `ImageStatus` name clash does not arise in part a; it stays open for part b. |
| S10 | No live events exist yet. The app polls: `listRuns` every 2 s and `listImages` every 10 s while the daemon is up, and at once after an action or Refresh. A failed poll sets the state "unreachable" with the error's message; the next poll tries a new connection. |
| S11 | Runs page: search (id, folder), chips All, Active, Completed, Failed (no Review chip), rows with the `RunRow` component, newest first. Row actions: Stop (active runs, with the confirmation text of spec 5.19 if it has one for stop, else "Stop this run? The agent's process ends and the VM is deleted."), Show Output Folder (when `outputFolder` exists on disk), Copy Run ID. Selecting a row shows a detail pane: the Info fields that `RunSummary` carries, in a `KeyValueTable`. No tabs, no New Run button (a run needs a terminal; S7). |
| S12 | Images page: the base image and the project images from `listImages`, with `ImageStatusBadge`, version, size, built time, short digest. Actions: Build Base Image or Rebuild Base Image (S8), with the log view. No action on project images. |
| S13 | Settings page, three groups. Files: the path of `config.yaml` with Open (the default editor; the file is created by the daemon's loader rules, not by the app; if it is missing the row says so) and the data folder with Show in Finder. Storage: free space of the data folder's volume and the ADR 0007 thresholds as text. About: app version, daemon version, protocol version, configuration root. One line under the groups: "Credentials and network settings arrive with the gateway." No control for them. |
| S14 | Menu bar popover: header "Aviary, n active", up to five active runs, Open, Refresh (polls now), Settings (opens the window on Settings), Quit. |
| S15 | Colours (plan M0 Q5, decided here): the 13 failing pairs are fixed by changing the light theme token values to the nearest colour of the same hue that reaches 4.5:1 for text and 3:1 for non-text marks (spec 4.8). The known-failure list in `ContrastTests.swift` is emptied. The new values go into amendment C5 with this reason. |
| S16 | Code layout. A new SwiftPM library `AviaryAppCore` in `apps/Aviary/Core/` holds everything that is not a view: roots, supervisor, wrapper, client, model, formatting. It depends on AviaryKit only and is tested by `swift test --filter AviaryAppCoreTests`. Views stay in `apps/Aviary/Features/` and are tested by render tests in `AviaryAppTests`. Every side effect in the core (process, file, clock, connection) goes through an injected protocol so tests need no launchd, no daemon and no home folder. |
| S17 | Gate: `make m6-gate` = lint, `swift build`, `swift test`, `make app`, `make test-xcode`, and every PNG of the render list present. A person (the managing session, then the owner) judges the PNGs. |
| S18 | Task 8's trial builds a base image in a fresh data folder under `~/Library/Caches/aviary-m6-trial`, so it makes the same downloads plan M1's B1 and B2 name: the Ubuntu image (592 MB) and the base build's apt, Node.js and Claude Code packages. One base build and one run boot; at least 13 GB free. The trial is driven by `LiveTrialTests` (the live model against the built bundle), because the managing session cannot click the app; the clicks stay in the owner's test plan. The trial folder is deleted afterwards. |

## 2. Tasks

Task 0 and 8 belong to the managing session. Order: 0; then 1, 2 and 3 together; then 4;
then 5, 6 and 7 together; then 8.

### Task 0. Skeleton (managing session)

- `Package.swift`: library `AviaryAppCore` (`apps/Aviary/Core/Sources`), test target `AviaryAppCoreTests` (`apps/Aviary/Core/Tests`), each with one placeholder file.
- `project.yml`: the app and `AviaryAppTests` depend on `AviaryAppCore` and `AviaryKit`.
- `Makefile`: `m6-gate` and the render list of task 5 to 7.

### Task 1. `listImages` (builder)

- Read: S9; `shared/AviaryKit/Sources/AviaryKit/XPC/AviaryDaemonProtocol.swift`, `DaemonConnection.swift`, `RunTypes.swift`; `daemon/aviaryd/Daemon/Service/DaemonAPI.swift:150-200`; `daemon/aviaryd/Storage/ImageQueries.swift`; `daemon/aviaryd/Images/ImageStatus.swift`; `cli/aviary/ImageCommand.swift` (how status and list are read today).
- Creates `shared/AviaryKit/Sources/AviaryKit/XPC/ImageTypes.swift` (`ImageSummary`, `ImageState`, `ImageKind`). Changes the protocol, `DaemonConnection` (`listImages()`), `DaemonAPI` and the services it needs in `daemon/aviaryd/Daemon/Service/`. Tests in the existing test targets of those folders.
- Acceptance: `swift build`; `swift test --filter AviaryKitTests`; `swift test --filter AviarydTests` with new tests: an empty store gives an empty list; a Ready base and a project image give two rows with the right kind, state, version and size; a failed build gives `buildFailed`.

### Task 2. Roots, supervisor, wrapper (builder; independent review before commit)

- Read: S5, S6, S7, S8, S16; `tests/integration/runner/RunHost.swift:95-125` and `:270-300` (the plist and the bootstrap as tested); `shared/AviaryKit/Sources/AviaryKit/XPC/ServiceName.swift`; `cli/aviary/Run/DaemonLauncher.swift:1-75`.
- Creates in `apps/Aviary/Core/Sources/`: `PreviewRoots.swift` (S5; refuses a root equal to or inside the two real folders), `ProcessRunning.swift` (protocols `ProcessRunning`: run to exit with status and output, and start a child with a line stream and a cancel; live versions over `Process`), `DaemonSupervisor.swift` (an actor: `start()`, `stop()`, `restart()`, `buildBase(lines:)` by S8; label, plist, bootstrap, bootout, stale job removal; never kills by pattern), `CommandWrapper.swift` (S7). Tests in `apps/Aviary/Core/Tests/` with fakes only.
- Acceptance: `swift test --filter AviaryAppCoreTests`: the plist has the arguments of S6 and the service name of `ServiceName.debug`; a loaded label is booted out before bootstrap; `stop` boots out once; a real folder as root is refused; the wrapper escapes a quote in the path and has mode 0755; `buildBase` restarts the daemon after a failing child and after a cancel; `buildBase` is refused while a run is active.

### Task 3. Colour pairs (builder)

- Read: S15; `apps/Aviary/DesignSystem/Tests/AviaryDesignSystemTests/ContrastTests.swift`; `apps/Aviary/DesignSystem/Tokens.swift`; `Colors.xcassets`.
- Changes those three. Dark theme values do not change unless a dark pair fails.
- Acceptance: `swift test --filter AviaryDesignSystemTests` with an empty known-failure list. Reply lists every changed token: old value, new value, ratio.

### Task 4. Client and model (builder)

- Read: S10, S11 to S14, S16; tasks 1 and 2 as built; `DaemonConnection.swift`; `cli/aviary/Run/DaemonLauncher.swift`.
- Creates in `apps/Aviary/Core/Sources/`: `DaemonClient.swift` (protocol `hello`, `listRuns`, `listImages`, `stopRun`; live version over `DaemonConnection` with `PeerPolicy.forThisBuild` and a 2 s limit per call), `AppModel.swift` (`@MainActor @Observable`: `service` state (starting, running with versions, unreachable with message, building), `runs`, `images`, `baseImage`, `activeRuns`, `buildLog`; `start()`, `shutdown()`, `refresh()`, `stop(run:)`, `buildBase()`, `cancelBuild()`; polling by S10 on an injected clock), `Formatting.swift` (durations, byte sizes, short digest, `~` paths, run filter and search of S11). Tests with fakes.
- Acceptance: `swift test --filter AviaryAppCoreTests`: a failed poll gives unreachable and the next good poll recovers; the filter and search cases; `stop` refreshes; `buildBase` sets building and returns to running; the active count.

### Task 5. Shell, Dashboard, Coming soon, menu bar (builder)

- Read: S1 to S4, S7, S14; spec 4.4, 4.8, 5.1, 5.17, 5.22; `apps/Aviary/App/AviaryApp.swift`, `Features/Shell`, `Features/Sidebar`, `Features/MenuBar`; task 4 as built.
- Changes those files; creates `Features/Dashboard/DashboardPage.swift`, `Features/ComingSoon/ComingSoonPage.swift`; `AviaryApp` creates the model, calls `start()` at launch and `shutdown()` at termination (an `NSApplicationDelegate`). Render tests in `apps/Aviary/Tests/AviaryAppTests/` for the sidebar, the Dashboard (no base image; ready with two runs; unreachable) and the three Coming soon pages, dark and light.
- Acceptance: `make test-xcode`; the PNGs exist; a test fails if a Coming soon page's view tree contains a `Button`, `Toggle`, `TextField` or `Picker` (checked through a flag-free structural rule the builder states).

### Task 6. Runs page and detail (builder)

- Read: S11; spec 5.2, 5.10, 5.19, 5.22; `Features/Runs/RunsPage.swift`; components `RunRow`, `KeyValueTable`, `FilterChips`, `StatusPill`; task 4 as built.
- Changes `Features/Runs/RunsPage.swift`; creates `Features/Runs/RunDetailPane.swift`. Render tests: empty, three runs of mixed state, one selected; dark and light.
- Acceptance: `make test-xcode`; the PNGs exist.

### Task 7. Images and Settings pages (builder)

- Read: S8, S12, S13; spec 5.13 (image card), 5.16 (intro), 5.22; `Features/Settings/SettingsPage.swift`; components `ImageStatusBadge`, `KeyValueTable`; task 4 as built.
- Creates `Features/Images/ImagesPage.swift`, `Features/Images/BuildLogView.swift`; changes `Features/Settings/SettingsPage.swift`. Render tests: Images with no base, with a Ready base and one project image, while building with log lines; Settings; dark and light.
- Acceptance: `make test-xcode`; the PNGs exist.

### Task 8. Real trial, review, records (managing session)

- `make app`; check the bundle against `--app-contents` (Helpers, Resources, `aviaryd` with its entitlements); fix `project.yml` if the daemon in the bundle cannot serve or boot a VM.
- Trial with `AVIARY_ROOT` and `AVIARY_DATA_ROOT` under `~/Library/Caches/aviary-m6-trial`: launch, daemon up, build base from the app, a run through the wrapper, the run in the list, stop, quit, nothing left (no job, no `aviaryd`). Screenshots of the real window, dark and light.
- Independent review of task 2 and of the app's launch and quit path.
- Amendment C5 (colours), README preview section (S3), `docs/owner-test-plan.md` section 5, handover, roadmap, ledger. `make m6-gate`. Commit and push.

## 3. Not in part a

New Run sheet and a terminal in the app; Projects, History, Agents and Virtual Machines pages;
run detail tabs; notifications; Setup window; settings controls that write `config.yaml`;
keyboard shortcut table; `SMAppService`; a signed or Release build; image actions behind XPC.

## 4. Risks

- The bundle's `aviaryd` has not served or booted a VM from inside `Aviary.app` yet. Task 8
  finds out; the fallback is `--app-contents` pointing at a folder of links as the runner uses.
- A crash of the app leaves the launchd job until the next launch or logout (S6 removes it at
  the next launch). The owner's test plan names the manual `launchctl bootout` line.
- Render tests show layout, not behaviour. Clicks are only exercised in task 8's trial.
