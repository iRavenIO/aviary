# M5 wave 6 plan: diffs, file history, the session page, the terminal and sessions

Status: plan, 3 December 2026. Base: main at c9d2a56. Builders follow `docs/plans/builder-rules.md`.
Each task below stands alone: a builder reads only this file, the rules file and the files the task names.

## 1. Findings

The preview data was read read-only (structure, counts, kinds and paths only).

### Point 6: Changes missed a file the agent changed (fault)

- State: the wave 5 daemon ran. For run `run_01M8YBJ...` it saw one `end_turn` event (+74 s) and stored the
  live change set `live-<runId>` at +75 s with 2 rows (one edited `.md`, one `.env.example` deleted by Bash).
  The daemon side worked.
- Cause, app side: `RunChangesTabModel.sync(endedTurns:)` (`apps/Aviary/Core/Sources/RunChangesTab.swift`)
  reloads as soon as the `end_turn` event reaches the trace, then records `lastEnded`. The daemon diffs only
  after the same batch is written (`RecordSink.turnEnds`, `daemon/aviaryd/Gateway/RecordSink.swift:239`, wired
  at `daemon/aviaryd/Daemon/Service/LiveServeServices.swift:260`; `ChangeService.refreshLive`,
  `daemon/aviaryd/Changes/Service/ChangeServiceLive.swift:22`, stores at `:94`). The app reads before the set
  is stored and never reads again. The trailing refresh is never seen either.
- Memory: memory files in the guest home (`~/.claude/...`) are not in the shared workspace. Only tool calls
  and the end-of-run state show them.

### Point 8: Files and Memory lanes missing (fault)

- Cause: gateway tool call events carry no `input` attribute. Attribute keys are origin, phase, thread, tool,
  turn and durationMs. The input JSON is in the `text` blob, and the summary is `name + " " + input` cut to
  200 runes (`gateway/internal/anthropic/decoder.go:747`). In the preview the summary starts
  `Edit {"file_path":...`.
- `FileWrites.inputText(of:)` (`apps/Aviary/Core/Sources/FileWrites.swift`) reads only `attrs.input`, so
  `parse` finds no path and `writes(from:)` skips every call. `RunTimelineTab.extraLanes`
  (`apps/Aviary/Features/Runs/RunTimelineTab.swift:388-403`) draws Files and Memory only when they have marks,
  so both lanes vanish.
- Read calls are not counted. Writes made by Bash (the deleted `.env.example`) can never show from tool calls.

### Point 1: diffs and history

- `DiffHunksView` (`apps/Aviary/Features/Review/ReviewWindow.swift:504-555`) draws `@@ -a,b +c,d @@` and
  coloured lines with no line numbers and no file header. It is used at `ReviewWindow.swift:493` and
  `apps/Aviary/Features/Runs/MemoryTabView.swift:67`.
- `DiffHunk(baseStart, baseLines, headStart, headLines, lines)` and `FileDiffReply`
  (`shared/AviaryKit/Sources/AviaryKit/XPC/ChangeTypes.swift:266-371`) hold all that a numbered view needs.
- No per-file history exists. The share `vms/<vm>/share/workspace` is a host folder, so the host can watch it
  without touching the project folder or its `.git`.

### Points 2, 3, 4 and 5: the app shell

- The menu bar is a `MenuBarExtra` with `.window` style (`apps/Aviary/App/AviaryApp.swift:60-66`). It cannot
  tell a left click from a right click.
- `AppNavigation.page` defaults to `.dashboard` (`apps/Aviary/Features/Shell/RootView.swift`).
- `RunsPage` (`apps/Aviary/Features/Runs/RunsPage.swift`) has a list mode, `tracing`, a "Back" button (line 99)
  and the panel toggle `IconButton("sidebar.right")` in its own header.
- `RunSummary` (`shared/AviaryKit/Sources/AviaryKit/XPC/RunTypes.swift`) has no title and no pin. There is no
  login item and no Dock setting.

### Point 7: the terminal

- The guest keeps no scrollback. A late leg of `TerminalFanOut` (`daemon/aviaryd/Telemetry/TerminalFanOut.swift`)
  gets only new output. When the last leg closes, `handlers.clientClosed()` ends the run as a Stop
  (`legGone`, lines 221-242). `CastRecorder` writes `runs/<id>/terminal.cast`.
- XPC `attachRun(runId) -> FileHandle` and the `TerminalFrame` codec
  (`shared/AviaryKit/Sources/AviaryKit/Terminal/TerminalFrame.swift`) exist. The CLI `TerminalSession` already
  has a `.detached` result. `aviary run` always attaches (`cli/aviary/Run/RunCommand.swift`).

### Point 9: sessions

- Events, the hash chain and `events_fts` are keyed per run (`PRIMARY KEY (runId, id)`), so a whole run can be
  deleted without breaking another run's chain.
- `VMDriver.pause()` and `resume()` exist (`daemon/aviaryd/VM/VMDriver.swift:31,33`), with `VMPauseReason`
  disk, sleep and checkpoint (`daemon/aviaryd/VM/VMManager.swift:231`) and `RunState.paused`.
- Agent state is stored per project and agent (`daemon/aviaryd/Workspace/AgentStateStore.swift`) and restored
  per run. The agent definition has no resume arguments, and its key list is strict
  (`daemon/aviaryd/Images/AgentDefinition.swift:42,57`).
- Pause keeps the VM's memory. Saving the VM state to disk is not built and is not verified with virtio-fs and
  vsock.

## 2. Rulings

- **E62** In the same write as `replaceLiveChangeSet`, the daemon appends a host event: kind `checkpoint`,
  source `host.share`, attrs `live: "true"`, `files`, `turn`. The app reloads Changes on the newest such event.
  Reason: the app read before the set was stored (fault 6). No protocol change.
- **E63** At start, the daemon removes live change sets of runs that are not running. Reason: E61 left this open.
- **E64** `FileWrites` reads the path from `attrs.input`, else from the summary after the tool name with
  `scanPath`. The full edit comes from the `text` blob, loaded on demand. Reason: fault 8. No gateway change.
- **E65** File activity has five kinds: read, create, write, edit, delete. Read comes from `Read`; edit from
  `Edit`, `MultiEdit` and `NotebookEdit`; write from `Write`; create, change and delete from the host watcher
  (E70). The Files and Memory lanes are always drawn, and each kind has its own mark and a legend.
- **E66** One diff view, `DiffFileView`, serves Review, Changes, Memory and history. It shows a header (path,
  kind badge added, changed, deleted or renamed, and +n and -m counts) and hunks with old and new line
  numbers. A Core helper computes the numbers. Reason: point 1; one view keeps the four places alike.
- **E67** The Runs page is always the session page: the run list column plus the run's page. The Back button,
  `tracing` and the list mode go. Search and filters move to the top of the list column. Reason: point 4.
- **E68** The right panel toggle moves to the window toolbar, top right, in the row of the sidebar toggle.
- **E69** Runs get `title` (text, at most 200 characters, control characters removed) and `pinned`. New XPC
  `setRunLabel`. Protocol 6. The list sorts by date, name or project path; pinned runs form a section on top.
  The sort choice is kept in UserDefaults.
- **E70** The daemon watches `vms/<vm>/share/workspace` with FSEvents (file events), debounced 500 ms per path.
  It opens each path below the share root with `O_NOFOLLOW` on every part, takes regular files only, and skips
  `Exclusions` (`daemon/aviaryd/Workspace/Exclusions.swift:26`). It stores text up to 1 MiB in the blob store;
  above that, or for binary content, it stores hash and size only. Limits per run: 5,000 versions and 256 MiB;
  past them it writes one `gap` event and stops recording. Each version is a row in `file_versions` and a host
  event (kind `file`, source `host.share`, attrs `op`, `path`, `seq`). Needs independent review.
- **E71** New XPC `fileHistory(runId, path?)` and `fileVersionDiff(runId, path, seq)`, protocol 7. The diff
  copies the two versions into a temporary folder under `runs/<id>/`, runs `av-diff file`, and removes the
  folder. The first version diffs against the run's `baseline`. Nothing is written to the project or its `.git`.
- **E72** A memory file in the workspace (`CLAUDE.md`, `MEMORY.md`, `AGENTS.md`, `.claude/**/memory/**`) gets
  history from the watcher. A memory file in the guest home gets history from tool calls only (E64).
- **E73** Menu bar: an `NSStatusItem` replaces `MenuBarExtra`. A left click opens the main window on the Runs
  page at the newest run (by `startedAt`), sidebar collapsed. A right click, Control-click or two-finger click
  shows `MenuBarPopover` in an `NSPopover`. Opening the app goes to the same page and layout. Reason: point 3.
- **E74** Settings, General: "Open at login" (`SMAppService.mainApp`, default off) and "Hide from the Dock when
  no window is open" (activation policy `.accessory`, default on). Tests never register a login item.
- **E75** The Terminal tab is first and default. It uses SwiftTerm 1.21.0 (MIT, exact version, app target
  only) through `NSViewRepresentable`, attached with `attachRun` and the `TerminalFrame` codec.
  Approval point: the download.
  Changed on 3 December 2026: the build uses SwiftTerm 1.11.2 (tag v1.11.2, commit b1262db5, MIT). Version
  1.21.0 compiles a Metal shader, which needs Apple's Metal Toolchain installed into Xcode, a change to the
  Mac that no plan names. 1.11.2 has no shader. The app and its test target link it, and `XCODEBUILD` skips
  package plugin validation for its build-info plugin.
- **E76** The daemon keeps the last 1 MiB of output per run in memory and sends it to each new leg first; the
  leg's first resize makes the program redraw. Reason: the guest keeps no scrollback.
- **E77** Closing the last terminal no longer stops a run. A run ends when the agent exits or on Stop.
  `StartRunRequest.detached` starts a run with no terminal (120 x 40). Protocol 8. Needs independent review.
- **E78** `aviary run` starts in the background by default, prints the run id and `aviary attach <id>`, and
  returns 0. `-i` (`--interactive`) attaches as before. `--prompt <words...>` must come last; it joins all
  words after it with spaces and adds them as the last agent argument. `--prompt` with `--` agent arguments is
  refused with a message.
- **E79** Play attaches to a running run; for an ended run it resumes it (E81). Stop calls `stopRun`. Pause
  stays disabled until step 6.
- **E80** Delete works on ended runs only and is refused while an apply is interrupted. It removes the run's
  rows (events, `events_fts`, exchanges, connections, changesets, changes, applies, checkpoints,
  `file_versions`, blob refs with `deleteIfUnreferenced`) and the run folder. The app asks first and says that
  undecided changes go too. The project folder is not touched. XPC `deleteRun`, protocol 9.
- **E81** Resume starts a new run of the same project and agent with `resumeOf`. The agent state is restored as
  now. The daemon adds `launch.resumeArgs` with the stored agent session id, else `launch.continueArgs`, else
  refuses. The session id is the UUID name of the newest changed `~/.claude/projects/*/<uuid>.jsonl` in the
  collected state; it is guest data and must match `^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$`. Resume is
  refused while the old run is running or has undecided changes. Title and pin carry over. Needs independent
  review.
  Changed on 3 December 2026, after the review: the newest session file is the one whose last line has the
  latest `timestamp`; if that is a tie or missing, no id is stored. A resumed run starts with its source's
  session id. `continueArgs` is refused when a later run of the same project and agent exists, because the
  newest conversation would then be that run's. Delete renames the run folder to `runs/.deleting-<id>` inside
  its transaction; the start sweep removes only such marked entries.
- **E82** Standby: after 60 s with no terminal input or output and no open model exchange, the daemon pauses
  the VM with `VMPauseReason.standby`; the run shows `paused`. Any frame to the guest (data, resize, signal),
  an attach or a Stop resumes it first; the frame is then delivered. Pause frees CPU, not memory. Needs
  independent review.
- **E83** Manual Pause is standby now: XPC `pauseRun(runId)`, protocol 11. Resume works as in E82.
- **E84** Protocol numbers: step 2 is 6, step 3 is 7, step 4 is 8, step 5 is 9, step 5c is 10, step 6 is 11 (changed on 3 December 2026 by step 5c, E93). Schema: step 2
  adds `Migration0003`, step 3 `Migration0004`, step 5 `Migration0005`. New fields are optional so older peers
  decode.

## 3. Steps

Each step builds, passes its gate and is committed alone. Gate for every step: `scripts/test-wrap.sh make lint`,
`scripts/test-wrap.sh make test-swift`, `scripts/test-wrap.sh make test-xcode`. Steps with daemon changes also
run `scripts/test-wrap.sh make m4-gate` when a VM image is present.

| Step | Points | Tasks | Protocol | Review |
|---|---|---|---|---|
| 1 Faults and quick wins | 6, 8, 4, 5, diff view of 1 | W6-DAEMON-1, W6-APP-1, then W6-APP-2 and W6-APP-3 | 5 | no |
| 2 Session page | 3, 2 | W6-DAEMON-2, W6-APP-4, then W6-APP-5 and W6-APP-6 | 6 | no |
| 3 File history | 1 | W6-DAEMON-3, then W6-DAEMON-4, then W6-APP-7 | 7 | yes (DAEMON-3, 4) |
| 4 Terminal | 7 | approval, W6-DAEMON-5 and W6-CLI-1, then W6-APP-8 | 8 | yes (DAEMON-5) |
| 5 Delete and resume | 9 | W6-DAEMON-6, then W6-DAEMON-7, then W6-APP-9 | 9 | yes (DAEMON-7) |
| 6 Standby and Pause | 9 | W6-DAEMON-8, then W6-APP-10 | 11 | yes (DAEMON-8) |

"Then" means the next task starts after the earlier one is gated. Tasks joined by "and" run in parallel.

## 4. Tasks

Shared rules for every task: edit only the files listed; follow `docs/plans/builder-rules.md`; send output to
`.build/test-logs/` through `scripts/test-wrap.sh`; run `scripts/test-wrap.sh make lint` last; report in under
200 words (files changed, tests added, commands run with their result, anything left). Stop at about 60 tool
calls and report.

### Step 1

**W6-DAEMON-1** (owner DAEMON, builder). Live-set event and left-over cleanup (E62, E63).
Files: `daemon/aviaryd/Storage/ChangeStore.swift`, `daemon/aviaryd/Changes/Service/ChangeServiceLive.swift`,
`daemon/aviaryd/Daemon/Service/LiveServeServices.swift`, `daemon/aviaryd/Storage/Tests/AviaryStorageTests/ChangeStoreTests.swift`,
`daemon/aviaryd/Changes/Tests/AviaryChangesTests/LiveChangesTests.swift`.
1. In `replaceLiveChangeSet` (`ChangeStore.swift:74`), inside its write transaction, call `appendEvent`
   (`daemon/aviaryd/Storage/EventAppend.swift:18`) with kind `.checkpoint`, source `host.share`, trust host,
   summary `Live changes: <n> files`, attrs `live: "true"`, `files: "<n>"`, `turn: "<turn>"` (omit when nil),
   `changeSet: <id>`.
2. Add `public func removeStaleLiveChangeSets(running: Set<RunID>) throws -> Int` to `ChangeStore.swift`. It
   deletes `live-*` change sets and their rows for runs not in `running`.
3. Call it once at daemon start in `LiveServeServices.swift`, after the run table is read; log the count.
Declarations: the event attrs above (the app reads `live` and `changeSet`). Protocol stays 5.
Tests: the event is written in the same transaction and has the attrs; a second replace writes a second event;
cleanup removes only sets of runs not running.
Commands: `scripts/test-wrap.sh swift test --filter 'ChangeStoreTests|LiveChangesTests'`.

**W6-APP-1** (owner APP, builder). Core: tool inputs, file kinds, live reload, diff rows (E62, E64, E65, E66).
Files: `apps/Aviary/Core/Sources/FileWrites.swift`, `apps/Aviary/Core/Sources/RunChangesTab.swift`,
`apps/Aviary/Core/Sources/TraceLanes.swift`, `apps/Aviary/Core/Sources/MemoryTab.swift`, new
`apps/Aviary/Core/Sources/DiffRows.swift`, `apps/Aviary/Core/Tests/FileWritesTests.swift`,
`apps/Aviary/Core/Tests/RunChangesTabTests.swift`, `apps/Aviary/Core/Tests/TraceLanesTests.swift`, new
`apps/Aviary/Core/Tests/DiffRowsTests.swift`.
1. `FileWrites.inputText(of:)`: when `attrs.input` is missing, take the summary after the first space when the
   text before it equals the tool name. `parse` then falls back to `scanPath`.
2. Add `Read` as a read tool. Add `public enum FileOp: String, Sendable, CaseIterable { case read, create,
   write, edit, delete }`. Add `public var op: FileOp` to the write record (rename the type only if needed;
   keep the old name as a typealias).
3. Add `public static func ops(from events: [Event]) -> [FileActivity]` with
   `public struct FileActivity: Sendable, Equatable { eventId: Int64; ts: Int64; path: String; op: FileOp;
   isMemory: Bool; hasTextBlob: Bool }`. Host events of kind `file` and source `host.share` map `op` attrs
   `create`, `change`, `delete` to create, write, delete.
4. `MemoryTabModel.load`: entries whose diff needs the blob load it as today; entries found through the summary
   say "content in the call's text" until the blob arrives.
5. `RunChangesTabModel`: replace the `endedTurns` trigger with `liveMarker(events:) -> Int64?` (id of the newest
   `checkpoint` event whose attrs `live == "true"`) and `sync(liveMarker:)`. Keep `endedTurns` for the note.
6. `TraceLanes`: Files and Memory marks carry `FileOp`. Add `public var alwaysShown: Bool` (true for files and
   memory).
7. `DiffRows.swift`: `public struct DiffRow: Sendable, Equatable { op: DiffLineOp; text: String; oldNumber: Int?;
   newNumber: Int? }`, `public enum DiffRows { static func rows(for hunk: DiffHunk) -> [DiffRow]; static func
   counts(_ hunks: [DiffHunk]) -> (added: Int, removed: Int) }`, and `public enum DiffBadge: String { case
   added, changed, deleted, renamed; init(kind: ChangeKind) }` (modified, mode-changed and type-changed map to
   changed).
Tests: a summary-only `Edit` event yields a path; a `Read` yields op read; a cut summary still yields the path;
the live marker picks the newest live event; line numbers across two hunks with removed and added lines.
Commands: `scripts/test-wrap.sh swift test --filter 'AviaryAppCoreTests'`.

**W6-APP-2** (owner APP, builder). The diff view (E66). After W6-APP-1.
Files: new `apps/Aviary/Features/Review/DiffFileView.swift`, `apps/Aviary/Features/Review/ReviewWindow.swift`,
`apps/Aviary/Features/Runs/MemoryTabView.swift`, `apps/Aviary/Features/Runs/RunChangesContent.swift`,
`apps/Aviary/Tests/AviaryAppTests/RunsTraceRenderTests.swift`.
1. `struct DiffFileView: View { let header: DiffFileHeader; let diff: FileDiffReply }` with
   `struct DiffFileHeader { path: String; badge: DiffBadge; oldPath: String? }`. Header: path, badge, +n and -m.
   Body: per hunk a `@@` row, then rows with two right-aligned number gutters in a monospaced font; added rows
   on a green tint, removed on a red tint, context plain. Binary, truncated and `reason` show one line.
2. Remove `DiffHunksView` (`ReviewWindow.swift:504-555`); use `DiffFileView` at line 493 and in `MemoryTabView`.
3. `RunChangesContent`: use `.task(id: liveMarker)` instead of `endedTurns` (lines 39 and 62).
Renders: update `review-*`, `runs-memory-tab`, `runs-changes-tab`, `runs-changes-live`. In `RENDER_NAMES`
(`Makefile` lines 135-138, the only lines this task may edit there), add `runs-diff-numbers` (a hunk with
numbers) and remove `runs-list-mode` for W6-APP-3. This task is the only step 1 owner of the `Makefile`.
Commands: `scripts/test-wrap.sh make test-xcode`.

**W6-APP-3** (owner APP, builder). Runs page, panel toggle, lanes (E65, E67, E68). After W6-APP-1.
Files: `apps/Aviary/Features/Runs/RunsPage.swift`, `apps/Aviary/Features/Runs/RunListColumn.swift`,
`apps/Aviary/Features/Runs/RunTracePage.swift`, `apps/Aviary/Features/Runs/RunTimelineTab.swift`,
`apps/Aviary/Tests/AviaryAppTests/RunsRenderTests.swift`.
1. `RunsPage`: remove `tracing`, the list mode and the Back button (line 99). Always show `RunListColumn` plus
   `RunTracePage`; select the newest run when none is selected. Move the search field and filter chips into the
   top of `RunListColumn`.
2. Move the panel toggle to `.toolbar { ToolbarItem(placement: .primaryAction) }` with the same rule
   (`RunsLayout.panelMinimumPageWidth`).
3. `RunTimelineTab.extraLanes` (388-403): draw Files and Memory always; an empty lane shows "No file activity".
   Draw each `FileOp` with its own glyph and colour token; add a small legend.
Renders: update `runs-list`, `runs-selected`, `runs-trace-*`, `timeline-live`. Delete the `runs-list-mode`
render test; W6-APP-2 removes the name from the `Makefile`. Do not edit the `Makefile`.
Commands: `scripts/test-wrap.sh make test-xcode`.

### Step 2

**W6-DAEMON-2** (owner DAEMON, builder). Title and pin (E69). Protocol 6.
Files: new `daemon/aviaryd/Storage/Schema/Migration0003.swift`, `daemon/aviaryd/Storage/Schema/SchemaVersion.swift`,
`daemon/aviaryd/Storage/Migrations.swift`, `daemon/aviaryd/Storage/RunQueries.swift`, `daemon/aviaryd/Storage/Records.swift`,
`shared/AviaryKit/Sources/AviaryKit/XPC/RunTypes.swift`, `shared/AviaryKit/Sources/AviaryKit/XPC/AviaryDaemonProtocol.swift`,
`shared/AviaryKit/Sources/AviaryKit/XPC/DaemonConnection.swift`, `shared/AviaryKit/Sources/AviaryKit/XPC/ProtocolVersion.swift`,
`daemon/aviaryd/Daemon/Service/DaemonAPI.swift`, tests in `daemon/aviaryd/Storage/Tests/AviaryStorageTests/` and
`shared/AviaryKit/Tests/AviaryKitTests/XPCRunTests.swift`.
1. `Migration0003`: `ALTER TABLE runs ADD COLUMN title TEXT; ALTER TABLE runs ADD COLUMN pinned INTEGER NOT
   NULL DEFAULT 0`. `SchemaVersion.current = 3`.
2. `RunSummary`: `public var title: String?`, `public var pinned: Bool?`.
3. `public struct SetRunLabelRequest: Codable, Sendable { runId: String; title: String?; clearTitle: Bool;
   pinned: Bool? }`. Protocol method `setRunLabel(_ request: Data, reply: @escaping (Data?, Data?) -> Void)`
   in the style of the others. The daemon trims, removes control characters, caps at 200 characters, and
   treats an empty title as clear.
4. `ProtocolVersion.current = 6`.
Tests: migration from 2 to 3 keeps rows; label set, clear and pin; an older `RunSummary` JSON decodes.
Commands: `scripts/test-wrap.sh swift test --filter 'AviaryStorageTests|XPCRunTests|DaemonAPI'`.

**W6-APP-4** (owner APP, builder). Core for the session list, navigation and settings (E69, E73, E74). After
W6-DAEMON-2.
Files: `apps/Aviary/Core/Sources/DaemonClient.swift`, `apps/Aviary/Core/Sources/AppModel.swift`, new
`apps/Aviary/Core/Sources/RunListOrder.swift`, new `apps/Aviary/Core/Sources/AppPresence.swift`, tests
`apps/Aviary/Core/Tests/AppModelTests.swift`, new `apps/Aviary/Core/Tests/RunListOrderTests.swift`, new
`apps/Aviary/Core/Tests/AppPresenceTests.swift`.
1. `DaemonClient`: `setRunLabel(runId:title:pinned:) async throws`.
2. `RunListOrder`: `public enum RunSort: String, CaseIterable { case date, name, path }`, `public static func
   sections(_ runs: [RunSummary], sort: RunSort, query: String) -> (pinned: [RunSummary], others: [RunSummary])`.
   Name sorts by title, else agent name; path by `cwd`.
3. `AppModel`: `newestRunId: String?` and `rename(_:to:)`, `setPinned(_:_:)`.
4. `AppPresence`: `public protocol LoginItemControl { var isEnabled: Bool { get }; func setEnabled(_ on: Bool)
   throws }`, a live type over `SMAppService.mainApp`, and `public static func activationPolicy(hideFromDock:
   Bool, visibleWindows: Int) -> NSApplication.ActivationPolicy`. UserDefaults keys `openAtLogin` and
   `hideFromDockWhenClosed` (default true).
Tests: sort orders, pinned on top in every order, query filter; policy table; a fake login control.
Commands: `scripts/test-wrap.sh swift test --filter 'AviaryAppCoreTests'`.

**W6-APP-5** (owner APP, builder). Status item and opening page (E73, E74). After W6-APP-4.
Files: `apps/Aviary/App/AviaryApp.swift`, new `apps/Aviary/App/StatusItemController.swift`,
`apps/Aviary/Features/Shell/RootView.swift`, `apps/Aviary/Features/MenuBar/MenuBarPopover.swift`,
`apps/Aviary/Tests/AviaryAppTests/MenuBarRenderTests.swift`, `apps/Aviary/Tests/AviaryAppTests/ShellRenderTests.swift`.
1. Remove `MenuBarExtra`. `StatusItemController` (owned by `AppDelegate`) makes an `NSStatusItem` with the
   template image `MenuBarIcon`, `sendAction(on: [.leftMouseUp, .rightMouseUp])`. Left: open the main window and
   call `navigation.openNewestRun()`. Right, Control-click or two-finger click: show `MenuBarPopover` in an
   `NSPopover` (`.transient`).
2. `AppNavigation`: default page `.runs`; `selectedRunId: String?`; `sidebarVisibility:
   NavigationSplitViewVisibility`; `openNewestRun()` sets all three (sidebar `.detailOnly`). `RootView` binds
   `columnVisibility`. Opening the app calls `openNewestRun()`.
3. Window open: keep an `OpenWindowAction` captured from `RootView`; fall back to the `NSWindow` with the main
   identifier. Watch window visibility and apply `AppPresence.activationPolicy`.
Renders: update `menubar`, `sidebar`.
Commands: `scripts/test-wrap.sh make test-xcode`.

**W6-APP-6** (owner APP, builder). List pin, rename, sort and the two settings (E69, E74). After W6-APP-4.
Files: `apps/Aviary/Features/Runs/RunListColumn.swift`, `apps/Aviary/Features/Settings/SettingsPage.swift`,
`apps/Aviary/Tests/AviaryAppTests/RunsRenderTests.swift`, `apps/Aviary/Tests/AviaryAppTests/SettingsRenderTests.swift`.
1. List column: "Pinned" section on top, then the rest; a sort menu (Date, Name, Project path); context menu
   Pin or Unpin, Rename (inline field, Return saves, Escape cancels).
2. Settings, General: the two toggles. A login error or `requiresApproval` shows one line with a button that
   opens Login Items settings (`SMAppService.openSystemSettingsLoginItems()`).
Renders: update `runs-list`, `settings`; add `runs-pinned` (needs `Makefile` line 135-138, this task only in
step 2).
Commands: `scripts/test-wrap.sh make test-xcode`.

### Step 3 (needs independent review: W6-DAEMON-3, W6-DAEMON-4)

**W6-DAEMON-3** (owner DAEMON, builder-boundary). Share watcher and version store (E70, E72).
Files: new `daemon/aviaryd/Changes/History/ShareWatcher.swift`, new `daemon/aviaryd/Changes/History/ShareFileReader.swift`,
new `daemon/aviaryd/Storage/FileVersionStore.swift`, new `daemon/aviaryd/Storage/Schema/Migration0004.swift`,
`daemon/aviaryd/Storage/Schema/SchemaVersion.swift`, `daemon/aviaryd/Storage/Migrations.swift`, `Package.swift`
(only if the new folder needs a target entry), new tests in `daemon/aviaryd/Changes/Tests/AviaryChangesTests/`.
1. `Migration0004`: `file_versions(runId TEXT, path TEXT, seq INTEGER, ts INTEGER, op TEXT, hash TEXT, size
   INTEGER, stored INTEGER, PRIMARY KEY(runId, path, seq))`, index on `(runId, ts)`. `SchemaVersion.current = 4`.
2. `ShareFileReader.read(root: URL, relative: String, cap: Int) throws -> ShareFile` with `enum ShareFile {
   case regular(Data?, hash: String, size: Int64), absent, skipped(String) }`. Walk with `openat` and
   `O_NOFOLLOW` per part; refuse `..`, absolute paths, symlinks and non-regular files; read at most `cap + 1`.
3. `ShareWatcher(root:runId:exclusions:sink:)` over `FSEventStreamCreate` with `kFSEventStreamCreateFlagFileEvents`,
   500 ms debounce per path, start and stop. Missing events (`MustScanSubDirs`) trigger a rescan by hash.
4. `FileVersionStore.record(...)` in one write: insert the row, store the blob with a ref, append the `file`
   event (E70). Enforce 5,000 versions and 256 MiB per run, then one `gap` event.
Tests: symlink, `..`, fifo and a file swapped for a link are refused; `.git` paths skipped; caps; debounce;
create, change, delete ops.
Commands: `scripts/test-wrap.sh swift test --filter 'AviaryChangesTests|AviaryStorageTests'`.

**W6-DAEMON-4** (owner DAEMON, builder-boundary). History XPC and wiring (E71). Protocol 7. After W6-DAEMON-3.
Files: new `daemon/aviaryd/Changes/History/FileHistoryService.swift`, `daemon/aviaryd/Runs/RunCoordinator.swift`,
`daemon/aviaryd/Daemon/Service/ChangeRequests.swift`, `daemon/aviaryd/Daemon/Service/DaemonAPI.swift`,
`shared/AviaryKit/Sources/AviaryKit/XPC/ChangeTypes.swift`, `shared/AviaryKit/Sources/AviaryKit/XPC/AviaryDaemonProtocol.swift`,
`shared/AviaryKit/Sources/AviaryKit/XPC/DaemonConnection.swift`, `shared/AviaryKit/Sources/AviaryKit/XPC/ProtocolVersion.swift`,
tests beside them.
1. Start the watcher when the share is ready and stop it when the run ends (`RunCoordinator`).
2. Types: `FileVersion { path, seq, ts, op, size, stored }`, `FileHistoryRequest { runId, path? }`,
   `FileHistoryReply { versions: [FileVersion], truncated: Bool }`, `FileVersionDiffRequest { runId, path, seq }`
   whose reply is `FileDiffReply`.
3. The diff writes the two versions into `runs/<id>/history-tmp/<random>/{a,b}`, runs `helper.file`
   (`daemon/aviaryd/Changes/Diff/DiffHelper.swift:100`), and removes the folder in `defer`.
4. `ProtocolVersion.current = 7`.
Tests: history order; first version against the baseline; the temp folder is gone after success and after an
error; paths from the request are checked against stored rows only.
Commands: `scripts/test-wrap.sh swift test --filter 'AviaryChangesTests|XPC|DaemonAPI'`.

**W6-APP-7** (owner APP, builder). History in Changes and Memory (E65, E66, E72). After W6-DAEMON-4.
Files: `apps/Aviary/Core/Sources/DaemonClient.swift`, new `apps/Aviary/Core/Sources/FileHistoryModel.swift`,
new `apps/Aviary/Features/Runs/FileHistoryView.swift`, `apps/Aviary/Features/Runs/RunChangesContent.swift`,
`apps/Aviary/Features/Runs/MemoryTabView.swift`, new `apps/Aviary/Core/Tests/FileHistoryModelTests.swift`,
`apps/Aviary/Tests/AviaryAppTests/RunsTraceRenderTests.swift`.
1. `FileHistoryModel`: loads versions for a path, merges tool-call entries for home memory files, links each
   version to the tool call whose span holds its `ts`.
2. `FileHistoryView`: a list in time order (time, op, tool), each row expands to a `DiffFileView`.
3. A "History" control on each file in Changes and Memory.
Renders: add `runs-file-history` (`Makefile` line 135-138, this task only in step 3).
Commands: `scripts/test-wrap.sh swift test --filter AviaryAppCoreTests`, then `scripts/test-wrap.sh make test-xcode`.

### Step 4 (approval point first; needs independent review: W6-DAEMON-5)

Approval point: the managing session checks SwiftTerm's licence file (MIT) at tag v1.21.0 (commit 222bb3b) and
checks free disk, then lets W6-APP-8 add the package.

**W6-DAEMON-5** (owner DAEMON, builder-boundary). Scrollback, run lifetime, detached start (E76, E77).
Protocol 8.
Files: `daemon/aviaryd/Telemetry/TerminalFanOut.swift`, `daemon/aviaryd/Telemetry/TerminalRelay.swift`,
`daemon/aviaryd/Runs/RunCoordinator.swift`, `daemon/aviaryd/Runs/RunSession.swift`,
`shared/AviaryKit/Sources/AviaryKit/XPC/RunTypes.swift`, `shared/AviaryKit/Sources/AviaryKit/XPC/ProtocolVersion.swift`,
tests beside them.
1. `TerminalFanOut`: a 1 MiB output ring; a new leg gets the ring, then live output.
2. `legGone` (221-242): the last leg closing no longer calls `clientClosed()`; the run goes on.
3. `StartRunRequest.detached: Bool?`; when true, start with no stdio handles, 120 x 40.
4. `ProtocolVersion.current = 8`.
Tests: replay order; ring cap; closing all legs keeps the run; agent exit still ends it; detached start.
Commands: `scripts/test-wrap.sh swift test --filter 'Terminal|RunCoordinator|XPCRunTests'`.

**W6-CLI-1** (owner CLI, builder). Background run, `-i`, `--prompt` (E78). After W6-DAEMON-5's types land.
Files: `cli/aviary/Run/RunCommand.swift`, `cli/aviary/Run/RunSupport.swift`, tests in `cli/aviary/Tests/`.
1. Default: send `detached: true`, print the run id and `aviary attach <id>`, exit 0.
2. `@Flag(name: [.short, .long]) var interactive`: attach as today.
3. `@Option(parsing: .remaining) var prompt: [String]`; join with spaces; append as the last agent argument;
   refuse when agent arguments after `--` are also given.
Tests: parse cases, the refusal, help text.
Commands: `scripts/test-wrap.sh swift test --filter 'AviaryCLITests'`.

**W6-APP-8** (owner APP, builder). Terminal tab (E75, E79).
Files: `project.yml` (add `SwiftTerm` from `https://github.com/migueldeicaza/SwiftTerm`, `exactVersion:
1.21.0`, app target only), new `apps/Aviary/Core/Sources/TerminalLink.swift`, new
`apps/Aviary/Features/Runs/RunTerminalTab.swift`, `apps/Aviary/Features/Runs/RunTracePage.swift`,
`apps/Aviary/Core/Sources/DaemonClient.swift`, new `apps/Aviary/Core/Tests/TerminalLinkTests.swift`,
`apps/Aviary/Tests/AviaryAppTests/RunsTraceRenderTests.swift`.
1. `TerminalLink`: wraps the `attachRun` handle with the `TerminalFrame` codec; `send(_ bytes:)`,
   `resize(cols:rows:)`, `output: AsyncStream<Data>`, `close()`.
2. `RunTerminalTab`: SwiftTerm `TerminalView` in `NSViewRepresentable`; sends a resize on first layout.
   Toolbar: Play (attach; disabled for ended runs until step 5), Stop, Pause (disabled, help "Comes with
   standby").
3. `TraceTab`: add `.terminal` first and default.
Renders: add `runs-terminal-tab` (`Makefile` line 135-138, this task only in step 4).
Commands: `scripts/test-wrap.sh make test-xcode`.

### Step 5 (needs independent review: W6-DAEMON-7)

**W6-DAEMON-6** (owner DAEMON, builder). Delete (E80). Protocol 9.
Files: new `daemon/aviaryd/Storage/RunDelete.swift`, `daemon/aviaryd/Storage/BlobRefs.swift`,
new `daemon/aviaryd/Storage/Schema/Migration0005.swift`, `daemon/aviaryd/Storage/Schema/SchemaVersion.swift`,
`daemon/aviaryd/Storage/Migrations.swift`, `shared/AviaryKit/Sources/AviaryKit/XPC/AviaryDaemonProtocol.swift`,
`shared/AviaryKit/Sources/AviaryKit/XPC/DaemonConnection.swift`, `shared/AviaryKit/Sources/AviaryKit/XPC/ProtocolVersion.swift`,
`daemon/aviaryd/Daemon/Service/DaemonAPI.swift`, tests.
1. `Migration0005`: `runs.resumeOf TEXT`, `runs.agentSessionId TEXT`. `SchemaVersion.current = 5`.
2. `deleteRun(id:)` in one write: refuse a running run or an interrupted apply; delete the rows of E80; then
   remove the run folder (`DataFolder`) after commit.
3. XPC `deleteRun`. `ProtocolVersion.current = 9`.
Tests: every table empty for the run afterwards; other runs untouched; shared blobs kept; refusals.
Commands: `scripts/test-wrap.sh swift test --filter 'AviaryStorageTests|DaemonAPI'`.

**W6-DAEMON-7** (owner DAEMON, builder-boundary). Resume (E81). After W6-DAEMON-6.
Files: `daemon/aviaryd/Images/AgentDefinition.swift`, `daemon/aviaryd/Runs/RunParts.swift`,
`daemon/aviaryd/Runs/RunCoordinator.swift`, `daemon/aviaryd/Workspace/AgentStateStore.swift`,
`daemon/aviaryd/Storage/RunQueries.swift`, `daemon/aviaryd/Storage/Records.swift`,
`apps/Aviary/Resources/agents/claude-code.json`,
`shared/AviaryKit/Sources/AviaryKit/XPC/RunTypes.swift`, tests.
1. `launch.resumeArgs` (with `{session}`) and `launch.continueArgs`; add both to `knownKeys`
   (`AgentDefinition.swift:57`). `claude-code.json`: `["--resume", "{session}"]` and `["--continue"]`.
2. At collect time, find the newest changed `projects/*/<uuid>.jsonl`, check the UUID pattern, store
   `agentSessionId`.
3. `StartRunRequest.resumeOf: String?`; the coordinator checks the rules of E81, adds the arguments, copies
   title and pin, stores `resumeOf`.
Tests: a bad name, a path with `/` or `..`, an overlong name are ignored; refusals; argument order.
Commands: `scripts/test-wrap.sh swift test --filter 'AgentDefinition|AgentStateStore|RunCoordinator'`.

**W6-APP-9** (owner APP, builder). Delete and Resume in the app (E79, E80, E81). After W6-DAEMON-7.
Files: `apps/Aviary/Core/Sources/DaemonClient.swift`, `apps/Aviary/Core/Sources/AppModel.swift`,
`apps/Aviary/Features/Runs/RunListColumn.swift`, `apps/Aviary/Features/Runs/RunTerminalTab.swift`, tests.
1. Context menu Delete with a confirm dialog (names the run, says it cannot be undone and that undecided
   changes go). Play on an ended run calls resume and opens the new run.
Renders: update `runs-list`, `runs-terminal-tab`.
Commands: `scripts/test-wrap.sh make test-xcode`.

### Step 6 (needs independent review: W6-DAEMON-8)

**W6-DAEMON-8** (owner DAEMON, builder-boundary). Standby and Pause (E82, E83). Protocol 11. It also names the runs with no terminal in the `capacity`
refusal (step 4 review M2).
Files: `daemon/aviaryd/VM/VMManager.swift`, `daemon/aviaryd/Runs/RunCoordinator.swift`,
`daemon/aviaryd/Telemetry/TerminalFanOut.swift`, new `daemon/aviaryd/Runs/StandbyClock.swift`,
`shared/AviaryKit/Sources/AviaryKit/XPC/AviaryDaemonProtocol.swift`, `shared/AviaryKit/Sources/AviaryKit/XPC/DaemonConnection.swift`,
`shared/AviaryKit/Sources/AviaryKit/XPC/ProtocolVersion.swift`, `daemon/aviaryd/Daemon/Service/DaemonAPI.swift`, tests.
1. `VMPauseReason.standby`. `StandbyClock` (injectable clock) fires after 60 s idle.
2. Every frame to the guest, an attach and a Stop wait for resume first; frames queue meanwhile.
3. Host lifecycle events `standby` and `wake`. XPC `pauseRun`. `ProtocolVersion.current = 11`.
Tests: idle fires once; output resets it; an open exchange blocks it; a queued frame arrives after resume.
Commands: `scripts/test-wrap.sh swift test --filter 'VMManager|RunCoordinator|Standby'`.

**W6-APP-10** (owner APP, builder). Pause button and the paused state. Files:
`apps/Aviary/Features/Runs/RunTerminalTab.swift`, `apps/Aviary/Core/Sources/DaemonClient.swift`,
`apps/Aviary/Tests/AviaryAppTests/RunsTraceRenderTests.swift`. After W6-DAEMON-8.
1. `DaemonClient.pauseRun(runId:) async throws`. Enable Pause; show "Standby" for a paused run; typing wakes it.
Renders: update `runs-terminal-tab`. Commands: `scripts/test-wrap.sh make test-xcode`.

### Step 5b: the owner's findings from the preview (3 December 2026)

The owner ran the preview with a real run and reported four points. They come after step 5 and before
step 6.

- **F1 Changes empty during a run.** The agent wrote `report.md` in turn 1 and the Files lane shows the write.
  The Changes tab says "2 files, checkpoint at 20:31:05" and then "This run has no such change set." with no
  file list. Find the cause (the change set id the app asks for against what the daemon stores for a
  checkpoint), write a test that fails, fix it.
- **F2 Detach from `aviary attach` without stopping the run.** Ctrl-C in an attached CLI session stopped the
  run (also in the app). An attached terminal needs a detach key that returns the shell and leaves the run
  going, and attach must print it. Ctrl-C goes to the agent, as now. Built as Ctrl-] (also in its kitty
  keyboard forms), with a reset of the agent's terminal modes on the way out. The daemon treats the `-i`
  starter's terminal like any other (E77): closing it does not stop the run, so Ctrl-] in `run -i` leaves the
  run going too; only `aviary stop`, Stop in the app or the agent's own exit ends it.
- **F3 Terminal background.** The terminal view in the Terminal tab draws black. It must be transparent, so the
  app's own background shows through, in light and dark.
- **F4 The right panel.** The right panel button sits next to the left one in the toolbar. Move it to the
  right edge. The right panel is always there (empty for pages that have no content for it yet) and mirrors
  the left sidebar exactly: same width, same show and hide animation, same icon (mirrored) and same button
  style.
- **F5 Ended runs look like 4.4 GB each, but share their blocks (found by the managing session).** On the
  owner's Mac `du` shows the preview's `runs` folder at 72 GB for 17 ended runs: each holds `baseline`,
  `checkpoints/1` and `workspace`, about 1.5 GB each, almost all of it 1.4 GB of video files in the project.
  A check of the first block's physical offset (`F_LOG2PHYS_EXT`) on every file over 5 MB, in the oldest run
  and a recent one, found all of them shared with the project's own files: the clones of `CloneWalk` work,
  and the runs hold close to no space of their own. `du` counts clones in full, so 72 GB is not real. The
  low free disk (2.3 GB at worst, 16 GB a little later) came from the rest of the volume (415 GB used of
  460 GB) and from temporary files of other work, not from runs. Real risk that remains: when the person
  changes or deletes a big file in the project, every ended run that cloned it keeps the old blocks, once
  per distinct version. The owner chose two fixes (real size, clean-up after the end): step 5c,
  `docs/plans/m5-wave6-step5c.md`.

### Step 6 review (3 December 2026)

Independent review of W6-DAEMON-8: no High, 3 Medium, 5 Low (`.build/w6-d8-review.md`, not kept). One fix
round, W6-D8-FIX, closed all of them.

- **E95** Standby never cuts a model request. The daemon cannot see an open exchange (the gateway writes a
  record only when one ends), so the standby clock is blocked while the agent's turn is in progress, from
  the first input or request after a turn end until the next turn end. With no turn end seen there is no
  standby by itself (E98 lets a Pause by hand through). Pause by hand during a turn is refused: "The agent is working. Pause when its turn ends."
  Reason: a frozen guest cannot answer the gateway's HTTP/2 PING, the connection is closed after about
  45 s, and the agent pays for the turn again.
- **E96** The `capacity` hint of the step 4 review (M2) goes where it helps: a run waiting for memory shows
  progress that names up to five runs with no terminal, each with `aviary stop <id>`. Refusals that stopping
  runs cannot fix carry no hint.
- **E97** The run list keeps the word "Paused" (a run may be paused for sleep or low disk too); the Terminal
  tab says "Standby" and "Type to wake it."
- **E98** (two reviews of 4 December 2026) A turn whose end is never seen (the person interrupts it, a
  request fails, an answer stops for another reason than `end_turn`) stays open for the standby clock, as
  E95 says: the daemon cannot tell it from a long quiet request or a long quiet tool, and a run frozen in
  its work has nothing to wake it. What changes is Pause by hand: it is refused only for 5 minutes after
  the last model request (or the last submitted line); after that it works and ends the turn, because the
  person decided. Other traffic and terminal output do not move that limit. Reason: the first form of
  this ruling let the clock close a silent turn after 5 minutes; the independent review
  (`.build/w6-e98-review.md`, not kept) showed that it froze a live request or a quiet tool with no wake
  (M1, M2) and that any traffic kept a dead turn open (M3). Cost, accepted: after an interrupted turn the
  run does not go on standby by itself until a later turn ends. Left open: a gateway record at the start
  and the end of an exchange would let the clock know, with no guess (review M1, durable fix); an
  `end_turn` of a subagent with tools closes the turn (review L5, not verified on a real run).
- **E99** (owner, 4 December 2026) The main window has no toolbar. The two panel toggles are bare icons in
  a thin row under the page: the sidebar's at the left end, the right panel's at the right end. The page
  and the right panel go up to the window's top edge; with the sidebar hidden the page stays below the
  window's own buttons. This changes the place E68 and F4 gave the toggles. Reason: the owner found the
  dark bar at the top wasted space, and wanted the right panel's toggle on the right, with no circle.
  The Terminal tab attaches when the run becomes Running (it attached once, while the run was still
  starting, and the daemon refused), and a tab of the tab bar takes a click on its whole pill.
- **E100** (owner, 4 December 2026) The window shows its own close, minimise and zoom buttons again,
  with no title and no bar behind them, and the two panel toggles move from under the page to a thin
  row above it, level with those buttons. With the sidebar hidden the sidebar's toggle starts to the
  right of the window's buttons. The right panel's content starts below the top strip; only its
  background goes to the top edge. This changes E99 in these points only. Reason: the owner found the
  page went out of the frame at the top, missed the three window buttons, and wanted the toggles at
  the top.

## 5. Not in this wave

- TODO: save VM state to disk to free memory while in standby. `saveMachineStateTo` with virtio-fs and vsock
  needs a spike first.
- TODO: resume from a run with undecided changes. The new VM starts from the project folder; carrying the old
  workspace over is a separate design.
- TODO: memory writes in the guest home made other than by tool calls (for example by Bash). Only the
  end-of-run state holds them.
- TODO: a gateway change to send tool input as an attribute. E64 makes it unneeded now.
- TODO: diff between two arbitrary versions; history shows each change against the one before.

## 6. Owner test steps

Step 1: run a session that edits one file and deletes another with Bash. Expected: Changes shows both within
about 2 s of the turn's end. The timeline shows Files (and Memory when a memory file is touched) with read and
edit marks. Diffs show old and new line numbers, a header with the path and a kind badge. Runs opens the
session page; there is no Back button; the panel toggle sits top right.
Step 2: click the menu bar icon. Expected: the newest session opens with the sidebar collapsed. Right click or
two-finger click opens the menu. Pin a session and rename it; it stays on top in every sort. Turn on "Open at
login", log out and in: Aviary starts. Close all windows: the Dock icon goes.
Step 3: let the agent change a file three times. Expected: History lists three changes in order, each with its
diff. `git status` in the project shows nothing new.
Step 4: `aviary run --agent claude-code --prompt say hello`. Expected: it returns at once with a run id. The
app's Terminal tab shows the full output and takes typing. Closing the tab does not stop the run. Stop does.
Step 5: delete an ended session. Expected: it is gone from the list and its run folder is gone. Play on an
ended session starts a new one that remembers the conversation.
Step 6: leave a session idle for over a minute. Expected: it shows "Standby"; typing wakes it and the input
arrives. Pause does the same at once.

Not verified by the builders: real login items, real VM pause and resume, the real agent's resume flags.

## 7. Amendments needed

**C23 Run lifetime.** A run ends when the agent exits or on Stop. Closing the last terminal no longer stops it.
A run can start with no terminal. Reason: the app and the CLI attach and detach freely (E77).

**C24 CLI run.** `aviary run` starts in the background and returns. `-i` attaches. `--prompt` comes last and
takes all words after it as the first prompt. Reason: the person should not need a terminal per session (E78).

**C25 Terminal tab.** The run's page gets a Terminal tab, first and default, with Play, Stop and Pause. The
daemon keeps the last 1 MiB of output per run for new viewers. Reason: point 7 (E75, E76, E79).

**C26 Session page and menu bar.** Runs opens the session page; the separate list and Back go. A left click on
the menu bar icon opens the newest session with the sidebar collapsed; a right click opens the menu. Opening
the app goes to the same page. The panel toggle sits in the window toolbar. Reason: points 3, 4 and 5.

**C27 Login and Dock.** Settings gain "Open at login" (default off) and "Hide from the Dock when no window is
open" (default on). Reason: point 2 (E74).

**C28 Pin, rename and sort.** Runs gain a title and a pin. Pinned runs sit on top; the list sorts by date, name
or project path. Reason: point 3 (E69).

**C29 Diffs and file history.** Diffs show a file header with a kind badge and old and new line numbers. The
host watches the shared workspace and keeps each version of each file, with limits, outside the project and
its `.git`. The trace shows read, create, write, edit and delete. This replaces the part of C22 that says
writes made another way are not shown, for files in the workspace. Reason: points 1 and 8 (E65, E66, E70-E72).

**C30 Delete and resume.** An ended run can be deleted with all its data. A run can be resumed as a new run
with the agent's saved state and session; the agent definition gains `launch.resumeArgs` and
`launch.continueArgs`. Reason: point 9 (E80, E81).

**C31 Standby and Pause.** An idle run's VM pauses after 60 s and wakes on the next input. Pause does the same
by hand. Pause frees CPU, not memory. Reason: point 9 (E82, E83).
