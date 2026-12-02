# M2b survey

Read-only survey for the M2b plan. Written 2 December 2026 from the tree at commit 3295769.
`S` means `.build/spec.txt` (text copy of `docs/agentbox-build-specification-r2.pdf`, 8031
lines). `A` means `docs/v1-amendments.md`. The spec uses old names (`agentbox`, `ab-`, port
1025); the code uses Aviary names and the ports of amendment A1 (control 1020, terminal 1021,
events 1022, bulk 1023, in `shared/AviaryKit/Sources/AviaryKit/Guest/GuestPorts.swift`).

ADR 0006 has no row for the CLI, the terminal or the daemon form, so those items are in v1
through the roadmap and amendment C2. ADR 0006 cuts only what its table says: Direct mount,
other agents, root and declared users, automatic apply, the sandboxed record parts, the New
Run sheet, the Files and Logs tabs and the like.

Facts that hold for several items:

- The daemon API is the `@objc` protocol in
  `shared/AviaryKit/Sources/AviaryKit/XPC/AviaryDaemonProtocol.swift:1-109`. It declares only
  `hello`, the four config methods, `startRun`, `stopRun`, `listRuns`, `getRun`, `listImages`
  (lines 22-98). Its header comment (lines 11-21) lists what each later milestone adds.
- The client side is `shared/AviaryKit/Sources/AviaryKit/XPC/DaemonConnection.swift:67-122`.
  The server side is `daemon/aviaryd/Daemon/Service/DaemonAPI.swift:12-337`. The peer check is
  `shared/AviaryKit/Sources/AviaryKit/XPC/PeerPolicy.swift:7-70` (Release: signing
  requirement; Debug: same user id).
- A new XPC method needs four edits: the protocol, `DaemonAPI`, `DaemonConnection`, and the
  `ServeServices` struct (`daemon/aviaryd/Daemon/Service/ServeTypes.swift:34-53`) with its
  live wiring in `daemon/aviaryd/Daemon/Service/LiveServeServices.swift:76-207`. Fakes for
  tests plug in through `ServeServices`.
- Requests are bounded in `DaemonAPI.parse(startRequest:)` (`DaemonAPI.swift:270-325`). New
  requests need the same care.
- Integration runner facts are in the last section.

---

## 1. `aviary attach` and the terminal fan-out

**a. Specification.**
- 3.4 "While it runs": S:706-714 (Attach opens a second view; the run ends when its last
  attached terminal closes).
- 3.12 "When things go wrong": S:837 on (Stop or the last terminal closed = Interrupted).
- 14.1 XPC: S:5999-6003 (`attachRun(runId) -> FileHandle`).
- 14.2 CLI: S:6096 (`agentbox attach <run-id>`); exit codes S:6118-6127.
- 14.3 vsock: S:6160-6193; the fan-out sentence is S:6190-6193. Frame types S:6183-6189.
- 16.3 M2: S:6690 ("The terminal relay with fan-out and recording").

**b. Amendments and ADRs.**
- A: B1 pipe mode `A:85-89`; B10 filter `A:139-143`; C2 `A:223` puts the terminal relay in
  M2 (no word on fan-out).
- `docs/plans/m2-plan.md:20` (R1) moves attach and fan-out to M2b. R5 `m2-plan.md:24`: in M2a
  one client holds the terminal, and when it closes the run ends as a Stop does.
- ADR 0006: keeps it. No ADR narrows it.

**c. What exists.**
- One relay per run, one client socket: `daemon/aviaryd/Telemetry/TerminalRelay.swift:45-217`
  (`receive` at 112, `writeClient` at 140, `readClient` at 169, handlers at 17-34). The relay
  buffers up to 4 MiB and fails the run if the client is too slow (line 46).
- `GuestChannels` has one `terminalReceiver` slot:
  `daemon/aviaryd/Telemetry/GuestChannels.swift:452`, `attachTerminal` at 541. A frame with no
  receiver closes the channel (776-777).
- The coordinator makes one relay at run start and stores it as `s.terminal`:
  `daemon/aviaryd/Runs/RunCoordinator.swift:290-303`. `clientClosed` ends the run as a Stop
  does (`RunCoordinator.swift:397-398`, `534`). Relay factory with the socket pair:
  `daemon/aviaryd/Runs/LiveRunParts.swift:303-319`. Protocols `RunRelay`, `RunTerminal`,
  `RunRelayFactory`: `daemon/aviaryd/Runs/RunParts.swift:283-310`.
- Frames: `shared/AviaryKit/Sources/AviaryKit/Terminal/TerminalFrame.swift` (data, resize,
  signal, exit, endOfInput, stderr).
- The guest has one host connection and a hub that queues output, so it needs no change for
  fan-out: `guest/linux/internal/run/hub.go:17-145`.
- The CLI terminal loop is reusable: `cli/aviary/Run/TerminalSession.swift:1-323`;
  `RunCommand.attach(...)` (`cli/aviary/Run/RunCommand.swift:99-146`) already takes a
  `FileHandle` and a run id. `aviary ps` and `aviary stop` exist
  (`cli/aviary/Run/PsCommand.swift`, `StopCommand.swift`). Subcommands are listed at
  `cli/aviary/AviaryCLI.swift:100-108`; there is no `attach`.
- `attachRun` is only named in the protocol's header comment (`AviaryDaemonProtocol.swift:13`).

**d. Missing.**
- `attachRun(runId:reply:)` in the protocol, `DaemonAPI`, `DaemonConnection`, and
  `ServeServices` (`RunControlling` at `ServeTypes.swift:13-26` gains `attach(_:)`).
- A fan-out layer between `GuestChannels` and N client sockets: one receiver that copies each
  guest frame to every attached client with its own buffer and slow-client rule, and merges
  client input. Likely a new `TerminalFanOut` in `daemon/aviaryd/Telemetry/`, or
  `TerminalRelay` split into a hub plus legs.
- Rulings the spec leaves open: whose resize wins (last writer is the plainest); who may send
  `signal` and `endOfInput`; what a late client sees (the guest hub keeps no scrollback, so
  nothing); `exit` goes to all; the run ends when the last leg closes; a slow client fails its
  own leg only, not the run; a cap on legs per run.
- Coordinator change: `RunSession.terminal` (`RunSession.swift:165`) becomes a set, and the
  `.clientClosed` event (`RunSession.swift:23`) fires only when the last leg closes.
- CLI: `AttachCommand` in `cli/aviary/Run/`, reusing `TerminalSession`, no banner, exit status
  as for `run` (R15). Add it to `AviaryCommand.subcommands`.
- Attach to a run that is not Running returns `invalidState`.

**e. Dependencies.** None on M3 to M5. Item 2 hooks into the same relay, so plan them
together. Testable with fakes (the relay takes a socket descriptor and a `TerminalGuestLink`;
relay tests live in `daemon/aviaryd/Telemetry/Tests/`). One real-VM scenario proves two
terminals share a shell.

**f. Size.** Large (about 900 to 1200 lines with tests).

**g. Trust boundary.** Partly. Frames from the guest are already validated before they reach
the receiver (`GuestChannels.swift:771-780`). New: a second XPC peer gets a terminal handle for
a run. The peer check is the same as for a start. The client-to-guest direction must keep the
frame whitelist of `TerminalFrame.isAllowed`. Per-leg resource limits are needed.

---

## 2. `terminal.cast`

**a. Specification.**
- 13.9 data folder layout: S:5755-5760 (`runs/<run-id>/ ... terminal.cast`).
- 13.13 Export: S:5956-5963 (asciicast v2 "with the escape-sequence filter of section 7.7
  applied").
- 14.3: S:6192-6193. 16.3 M2: S:6690. Filter rules: section 7.7, S:2860 on (about S:2940-2946).

**b. Amendments and ADRs.** `A` has no entry. m2-plan R1 and section 8 (`m2-plan.md:20`,
`270-275`) defer it. R14 (`m2-plan.md:33`): the filter runs in the CLI on what it writes to a
terminal. ADR 0006 does not name Export; the Record row keeps host-observed items, and a
recording made by the relay is host-observed. `exportRun` itself is M5.

**c. What exists.** Nothing named `cast` in code. `DataFolder.runFolder(_:)` is at
`daemon/aviaryd/Storage/DataFolder.swift:35`. The relay sees every frame in both directions
(`TerminalRelay.swift:112`, `169`). The filter is a pure state machine:
`shared/AviaryKit/Sources/AviaryKit/Terminal/TerminalFilter.swift:1-437`. There is no config
key for recording (the only `record...` key is `run.network.recordBodies`).

**d. Missing.**
- `CastRecorder`: writes the asciicast v2 header line (JSON: version, width, height,
  timestamp) then one JSON array per output frame `[seconds, "o", text]`. Input frames
  (typed passwords) should stay out; make that a plan ruling.
- A tap in the relay or fan-out that copies guest `data` and `stderr` frames to the recorder
  through a bounded queue that never blocks the guest.
- Binary safety: guest output is not always valid UTF-8, and asciicast needs JSON strings.
  Decide the replacement rule.
- Resize frames become asciicast `"r"` events.
- A size limit per run and a mark when the recording was cut (spec silent).
- File creation under `runs/<id>/` with mode 0600, opened by descriptor, no link following.
- The file holds raw guest bytes (the filter is applied at export). State that in the plan:
  guest-controlled bytes stored on the Mac, never opened or run there.

**e. Dependencies.** Shares the relay with item 1. The only consumer is export (M5) and maybe
the Timeline. Testable with fakes (feed frames, read the file). A real VM is needed only to
confirm the file replays in a player.

**f. Size.** Medium (about 300 to 500 lines with tests).

**g. Trust boundary.** Yes, input from the guest: the recorder writes guest-chosen bytes into
a file on the Mac. Keep it bounded, flat, under a fixed folder, escaped, never interpreted.

---

## 3. Pause on sleep (ADR 0007)

**a. Specification.** TODO table, TODO-3: S:7608-7620 (the section 18 table; 18.1 starts at
S:7560): "Behaviour across sleep is untested", later column "Sleep and wake handling". The
heartbeat is in the control messages of 14.3 (S:6195-6215). No spec section says how sleep is
detected.

**b. Amendments and ADRs.**
- ADR 0007 `docs/adr/0007-minimal-failure-behaviour.md`, table row "Sleep and wake": before
  the Mac sleeps every VM is paused and a host event records it; on wake the VMs resume,
  heartbeat timers reset and a host event records it; heartbeat age uses a clock that does not
  advance during sleep. The Consequences section puts the test in M2.
- A: Part D `A:303` (same, "The warning before shutdown stays TODO"); B18 `A:189-192` (a
  silent guest is reported, never stopped).
- ADR 0006: not mentioned; it is in v1 through ADR 0007.

**c. What exists.**
- The clock part is done: `SuspendingTelemetryClock`,
  `daemon/aviaryd/Telemetry/Heartbeat.swift:14-29`.
- VM pause and resume exist: `VMDriver.pause()/resume()`
  (`daemon/aviaryd/VM/VMDriver.swift:30-33`, real code 115-131); `VMManager.pauseAll(reason:)`
  (`daemon/aviaryd/VM/VMManager.swift:1137-1155`), `resumeAfterDiskPause()` (1157-1180, resets
  the heartbeat), `pausedTime(_:)` (1182). The flag on the entry is `pausedForDisk`.
- `DiskWatch` (`daemon/aviaryd/VM/DiskWatch.swift:12-84`) is built and unit-tested
  (`daemon/aviaryd/VM/Tests/AviaryVMTests/VMManagerTests.swift:320`), but nothing in
  `daemon/aviaryd/Daemon/` or `Runs/` starts it or calls `pauseAll`. So the ADR 0007 disk
  pause is not wired into `serve` either.
- `RunState.paused` exists (`shared/AviaryKit/Sources/AviaryKit/Models/Run.swift:5`) and the
  app draws it (`apps/Aviary/DesignSystem/Tokens.swift:145-185`), but the coordinator never
  sets it.
- No power notification code anywhere in `daemon/`.
- `pauseRun`/`resumeRun` are only named in the protocol's header comment.

**d. Missing.**
- A `SleepWatcher` in `aviaryd`: `IORegisterForSystemPower` (the daemon has no AppKit run
  loop, so `NSWorkspace` notifications are not a safe choice). On will-sleep: pause every VM,
  then `IOAllowPowerChange` inside the system's wait (about 30 s). On has-powered-on: resume,
  reset heartbeats, write events. Wrap the OS calls in a protocol so tests inject a fake.
- In `VMManager`, turn `pausedForDisk` into a set of reasons (disk, sleep), so a wake does not
  resume a disk pause and the reverse.
- In `RunCoordinator`: set `RunState.paused` and back, and record host events ("paused for
  sleep", "resumed after sleep"). `VMManager` already emits `.paused`/`.resumed` events; check
  how they reach the `events` table (`daemon/aviaryd/Storage/Records.swift:331`).
- Decide whether M2b also starts `DiskWatch` from `serve`.
- Optional: XPC `pauseRun`/`resumeRun` (named in spec 14.1, not required by the nine items).
- The CLI's exit wait (`services.exitWait`) must not fire while the VM is paused.

**e. Dependencies.** None on M3 to M5 (the gateway rule, TODO-8, is M3). Fakes cover the
logic. A real sleep cannot be automated: project rules forbid `sudo` and `pmset sleepnow`
needs a real, attended Mac. Plan: unit tests with a fake power source plus an owner step in
`docs/owner-test-plan.md`.

**f. Size.** Medium (about 400 to 700 lines with tests).

**g. Trust boundary.** No. No guest input and no new peer. It changes VM state and the run
record. Safety point: if a pause fails, the VM keeps running through sleep; decide on log and
continue.

---

## 4. Folder access (amendment B9)

**a. Specification.**
- 3.1 First launch (setup steps): S:613-647. Its list has no folder step; B9 adds one.
- 3.12 "When things go wrong": S:837-880; exit 69 "share refused": S:6125-6127.
- 9.3 finding the root and creating the workspace: S:3791-3812 (the daemon reads and clones
  the project root). 9.13 share boundary: S:4085.
- 6.1 components: S:2370-2397 (`agentboxd` runs as the user, registered with `SMAppService`).
- No spec text says who triggers a privacy prompt for project folders. (Full Disk Access at
  S:3586-3621 is for the macOS guest, not v1.)

**b. Amendments and ADRs.** B9 `A:133-137`: a Setup step "Folder access" that triggers the
prompts while the user is present; a denied folder refuses the run, names the folder and
where to grant access, "before any VM boots"; which process the prompt is attributed to is
verified in M2. `docs/HANDOVER.md:164` records the risk. `docs/installer-notes.md:98-100`
(FileVault, iCloud "Desktop and Documents": unknown). ADR 0006 keeps Setup in the Screens row.
The Setup window itself is M6b (`docs/plans/m6-plan.md:98`).

**c. What exists.** Nothing for B9 in code. The project is read by `WorkspaceBuilder`
(`daemon/aviaryd/Workspace/WorkspaceBuilder.swift:10-168`) and `CloneWalk`
(`daemon/aviaryd/Workspace/CloneWalk.swift:1-355`). No code maps `EPERM`/`EACCES` on the
project root to a named message. Share check: `daemon/aviaryd/Workspace/ShareRoot.swift:1-454`.
The preview app has no Setup window (`apps/Aviary/Features/` holds Dashboard, Runs, Images,
Settings, Sidebar, Shell, MenuBar). Which process macOS blames for a daemon started by
`launchctl bootstrap` has not been measured.

**d. Missing.**
- Daemon: before the workspace walk, a probe of the project root (open by descriptor, read
  the top level) that maps `EPERM`/`EACCES` to an `AviaryError` (`shareRefused`, exit 69) with
  the folder named and the System Settings path (Privacy and Security, Files and Folders).
  Needs the list of protected folders (Documents, Desktop, Downloads, iCloud Drive
  `~/Library/Mobile Documents/com~apple~CloudDocs`).
- A request path that makes macOS ask: the grant belongs to the responsible process, so the
  read must happen in the process that later reads projects (the daemon). Likely an XPC method
  such as `requestFolderAccess(folder)` that the app calls from Setup.
- App: the Setup step (done, needed, failed, Retry). That is M6b.
- The measurement itself: which process the prompt names. Needs a real Mac and a user at the
  screen, and probably a signed build.
- Owner-test-plan step and an installer-notes update.

**e. Dependencies.** The measurement depends on item 9: a daemon registered with `SMAppService`
from the bundle may be blamed differently from one loaded by `launchctl bootstrap`. The app
step depends on the M6b Setup window. The daemon refusal can be unit-tested with a fake file
system or a mode 000 folder (gives `EACCES`, not the macOS privacy `EPERM`).

**f. Size.** Small to medium for the daemon part (about 200 to 350 lines with tests).

**g. Trust boundary.** Yes, the macOS privacy boundary and the share boundary. The grant must
not widen what the VM reaches (the share stays `workspace/` only). The probe reads only the
top level of the root and takes nothing from the guest.

---

## 5. Image commands behind XPC

**a. Specification.**
- 14.1 "Images and builds" row: S:6031-6037 (`listImages`, `imageStatus`, `buildImage`,
  `buildBase`, `cancelBuild`, `listBuilds`, `subscribeBuild`, `deleteImageVersion`). Client
  sinks for progress: S:6055-6058.
- 14.2 CLI rows: S:6103-6114 (`image status`, `image build`, `image logs [-f]`,
  `image list`).
- 8.6 and 8.8 (image states and start): S:3517 on.

**b. Amendments and ADRs.**
- m2-plan R13 `m2-plan.md:32`: while `aviaryd serve` holds the data folder, `aviary image
  build` exits 75 "(it moves behind XPC in M2b)".
- `docs/plans/m1-plan.md:153` (Q2: XPC to amendment C2, M2). `docs/plans/m6-plan.md:98` and
  `docs/plans/roadmap.md:139` also list "image actions behind XPC" under M6 part b (overlap to
  settle). M6 ruling S8 (`m6-plan.md:22`) is the workaround: the app boots the daemon out, runs
  `aviaryd base build` as a child, registers again.
- ADR 0006 Images row keeps the base image and project image from `image.packages`,
  `image.steps`, `image.verify`.

**c. What exists.**
- XPC: only `listImages` (`AviaryDaemonProtocol.swift:92-97`; types
  `shared/AviaryKit/Sources/AviaryKit/XPC/ImageTypes.swift:1-44`; server `DaemonAPI.swift:
  190-195`; summaries `daemon/aviaryd/Daemon/Service/ImageListing.swift:1-107`).
- CLI today: `aviary image status/list/logs` read the database read-only and the live log from
  the data folder: `cli/aviary/ImageCommand.swift:1-527` (session 61-170, status 277, list
  377, logs 444). `aviary image build` starts `aviaryd` as a child in foreground mode:
  `cli/aviary/ImageBuildCommand.swift:34-271` (`DaemonProcess.run` 116-170, signal forwarding
  224-260).
- Daemon: foreground commands `image build` and `base build` in
  `daemon/aviaryd/Daemon/ForegroundCommands.swift` (`ForegroundCommand` 62-70, live
  `buildGolden`/`buildBase` 1048-1071, progress poller 892-950). Engine:
  `daemon/aviaryd/Images/BuildDriver.swift` (1869 lines), `BuildQueue.swift`, `ImageStore.swift`,
  `ImageStatus.swift`, `BuildLog.swift`.
- The conflict: `serve` holds the data folder lock (`ServeCommand.swift:46-58`;
  `DataFolderLock` `ForegroundCommands.swift:283-366`), so a child `aviaryd image build` gets
  exit 75.
- The run path already builds a project image inside `serve` when a run is Queued (R13), in
  `RunCoordinator`/`LiveRunParts.swift`. There is no base-image build path inside `serve`
  (`LiveServeServices.swift` has `listImages`, `recoverBuilds`, `sweepStaging` only).

**d. Missing.**
- Protocol methods: `imageStatus`, `buildImage`, `buildBase`, `cancelBuild`, `listBuilds`,
  `subscribeBuild(buildId, sink)` (a client sink like `RunProgressSink`), and a way to read a
  log (`aviary image logs -f`). `deleteImageVersion` is not needed by the CLI.
- New XPC types in `ImageTypes.swift` (status reply, build summary, log line).
- `ServeServices` entries and live wiring: build a project or base image from `serve` with the
  same `BuildDriver`/`BuildQueue` the runs use. `serve` already holds `BaseImageResources`.
- CLI: switch `image status/list/logs/build` to the daemon through `DaemonLauncher`
  (`cli/aviary/Run/DaemonLauncher.swift:1-129`), keep the exit codes (69, 75, 78). Remove the
  child path (it cannot work while `serve` holds the lock).
- Cancel on client disconnect (today SIGINT is forwarded to the child; it becomes
  `cancelBuild` or a connection-invalid handler).
- Bounds on the log sink (rate and size). The app's base-build workaround in
  `apps/Aviary/Core/Sources/DaemonSupervisor.swift` can then go; that is M6b.

**e. Dependencies.** None on M3 to M5 (the build network of M1 stays). Fakes cover XPC and
the CLI (CLI tests use an in-process fake daemon). One real build is needed for a scenario
(base build about 2 minutes); existing `build-base` and `golden` scenarios cover the engine.

**f. Size.** Large (about 1000 to 1500 lines: six methods, types, live wiring, rewrite of four
commands and their tests, one scenario).

**g. Trust boundary.** Partly. The same peer check. Builds run guest-side steps (VM boundary,
unchanged path). New client inputs (project path, agent id) must be bounded like `startRun`.
Log lines go to a terminal, so sanitise them (`cli/aviary/Run/SafeText.swift`).

---

## 6. `previewRun`

**a. Specification.** 14.1: S:5999-6000 (`previewRun(StartRunRequest) -> RunPreview`,
"effective configuration with origins, image resolution, posture, warnings"). Its consumer is
the New Run sheet (the views section, near S:1372-1380). No command in 14.2 uses it.

**b. Amendments and ADRs.** No amendment names it. m2-plan R1 and section 8 (`m2-plan.md:20`,
`274`) defer it. ADR 0006 lists the "New Run sheet" as deferred (Screens row), so its only
spec consumer is outside v1. It is the weakest of the nine; the plan may narrow or defer it
again.

**c. What exists.**
- `effectiveConfig(projectId, agentId, overrides)` over XPC returns the effective config with
  origins: `AviaryDaemonProtocol.swift:41-47`, `DaemonAPI.swift:49-76`,
  `daemon/aviaryd/Config/Effective/EffectiveConfig.swift`, `EffectiveConfigBuilder.swift`.
  Run overrides: `daemon/aviaryd/Config/Loader/RunConfigResolver.swift:1-199`.
- Image resolution at run start: `ImageStore.bootChoice` (R13; `daemon/aviaryd/Images/
  ImageStore.swift`, `ImageStatus.swift:1-317`).
- Posture line: `daemon/aviaryd/Runs/RunBanner.swift:1-90`.
- `StartRunRequest` and its bounds: `RunTypes.swift:6-69`, `DaemonAPI.swift:270-325`.
- There is no `RunPreview` type.

**d. Missing.**
- `RunPreview` Codable type in `RunTypes.swift`; `previewRun` in protocol, `DaemonAPI`,
  `DaemonConnection`, `ServeServices`.
- A "decide" function that runs the first half of `RunCoordinator.start`
  (`RunCoordinator.swift:91-250`: config, image choice, banner) without creating a run,
  workspace or VM. The current `start` mixes decide and do, so the split is the real work and
  must not change M2a behaviour.
- The same refusals as `startRun` (R2 texts).
- No CLI command (do not add `--dry-run` without a ruling).

**e. Dependencies.** M6b (New Run sheet) is the consumer. Item 8 warnings would show in it. No
VM needed; fully testable with fakes.

**f. Size.** Small to medium (about 250 to 450 lines).

**g. Trust boundary.** No VM boundary. Same peer check; the request is untrusted client input
bounded by `parse`. Files inside the project are never read for configuration (test FS-17).

---

## 7. Saved agent state (amendment A6)

**a. Specification.**
- 12.1 agent definition, `persist`: S:5011-5016 (saved to
  `<storage.root>/projects/<project-id>/agent-state/<agent-id>/` at run end, restored at the
  next start, never written into an image, never opened or run on the Mac). Layout S:5760.
- 8: S:3122 ("nothing a run does to its VM survives it"). 8.7 saved machine state (a different
  thing, not used): S:3481-3500.
- 14.3 bulk channel: S:6174-6176 ("saved agent state").
- 14.5 guest agent start sequence, step 3: S:6283-6285 ("restore saved agent state into that
  home").

**b. Amendments and ADRs.** A6 `A:57-61` (the wording; Info and the run banner show that saved
state is restored, with size and time; the run can be started without it). A2 `A:36` (files
received from the guest: flat list of relative path, mode and bytes; regular files only, below
a fixed folder opened by descriptor, no links, no `..`, per-run limit on count and bytes).
m2-plan R1 and section 8 defer it. ADR 0006 defers "import of host settings" and the Agent
configuration level but not `persist`; Claude Code's definition has it, so it stays.

**c. What exists.**
- Definition: `apps/Aviary/Resources/agents/claude-code.json:31` has
  `"persist": ["~/.claude/projects", "~/.claude/todos"]`. The loader lists `persist` as a known
  key (`daemon/aviaryd/Images/AgentDefinition.swift:32`) but nothing reads it.
- Host to guest for a few files exists: `configureRun.homeFiles`, at most 16 files and 256 KiB
  (`shared/AviaryKit/Sources/AviaryKit/Guest/ControlMessage.swift:155-158`, `457-516`); guest
  writer `guest/linux/internal/run/homefiles.go:1-175` (openat, O_NOFOLLOW, no `..`). The host
  sends an empty list (`RunCoordinator.swift:780`).
- Bulk channel: the guest opens it (`guest/linux/internal/vsock/vsock.go:22-57`,
  `guest/linux/internal/proto/limits.go:18-19`) but the host refuses frames on it: "this
  channel carries nothing in this version" (`GuestChannels.swift:763-764`).
  `guest/linux/internal/agent/agent.go:256-262` also treats it as empty.
- Storage: no `projects/<id>/agent-state` code. The `projects` table exists
  (`daemon/aviaryd/Storage/ProjectQueries.swift`). The banner has no line for it
  (`RunBanner.swift:60-72`).

**d. Missing.**
- Host: read `persist` into `AgentDefinition` (relative to the guest home, no `..`); an
  `AgentStateStore` that owns `projects/<project-id>/agent-state/<agent>/`; a reader for restore
  (a real `~/.claude/projects` will exceed the 16 files and 256 KiB of `homeFiles`, so the bulk
  channel is needed); a writer for save under the A2 rules and per-run caps.
- Protocol: a bulk frame format both ways in `shared/AviaryKit/Sources/AviaryKit/Guest/` and
  the Go mirror in `guest/linux/internal/proto/`; a host handler replacing the refusal in
  `GuestChannels.swift`.
- Guest: collect the `persist` folders at run end (after the agent exits, before the VM stops;
  the `flushed` control message of spec 14.3 fits here) and send them; restore at start in
  `guest/linux/internal/run/`.
- Coordinator: restore before the agent starts and save in the end path
  (`RunCoordinator.swift:427-460`); a failed save must not fail the run, only warn.
- Banner and `StartRunReply.warnings`: "saved agent state restored: size, time". A way to
  start without it: a `StartRunRequest` field and a CLI flag (spec 14.2 has none; the name is a
  plan ruling). The Info tab is M6b.
- A project id for each run (see `daemon/aviaryd/Workspace/ProjectCreation.swift`,
  `StoredProjectRecords.swift`).
- Retention and size caps (spec silent).

**e. Dependencies.** The guest half needs a real VM; the host store and protocol can be tested
with a fake guest (`guest/linux/internal/agent/agenttest/agenttest.go` exists for Go tests).
It shares the end-of-run path with pause and `terminal.cast` close. M5 would record restore
and save as events. M4 does not touch it.

**f. Size.** Large (about 1200 to 1800 lines across Swift and Go with tests).

**g. Trust boundary.** Yes, the largest of the nine. The guest sends files that the host writes
and `aviaryd` is unsandboxed (A2). Needs: strict path rules, no links or special files, caps
on count, bytes and depth, a fuzz target for the new frame parser (the M2 gate runs `FuzzFrame`,
`FuzzControl`, `FuzzTerminal`; add one), and an independent review before the commit (project
rule; a `builder-boundary` task). Restored text becomes model context in later runs (A6), a
stored prompt-injection path; the banner line is the mitigation.

---

## 8. Listing of tracked excluded files (amendment A5)

**a. Specification.** 9.1 modes compared: S:3683; 9.3 steps 3-4: S:3800-3808 (`.git` kept,
`.git/config` rewritten); 9.11 excluded files: S:3996-4012; 7.8 secrets: S:2957 on. The spec
does not say that history in `.git` still holds tracked secrets; A5 adds that.

**b. Amendments and ADRs.** A5 `A:51-55`: the engine reads `.git/index` itself ("no git on the
host, MC-8 holds") and lists tracked paths that match an excluded pattern before the run and
in Info; the config cleaning applies to every `config` under `.git` (done as R11,
`m2-plan.md:30`). A2 `A:29-38`. m2-plan section 8 (`m2-plan.md:270`) and R1 defer the listing.
ADR 0006 does not touch it. The Info tab is M6b.

**c. What exists.**
- Exclusion engine: `daemon/aviaryd/Workspace/Exclusions.swift:1-196` (`builtInReason` 41,
  `hasAuthToken` 63, `apply(to:)` 115, `matches` 183, `ExcludedFile` 6). It works on a
  directory walk, not on a list of paths.
- `.git` handling: `daemon/aviaryd/Workspace/GitCleanup.swift:1-632`. No code reads
  `.git/index`.
- Builder result and banner: `WorkspaceBuilder.swift:18`, `100-126`; `RunBanner.swift:65-68`
  (a count of removed files). `StartRunReply.warnings` carries strings to the CLI
  (`RunTypes.swift:70-`; printed at `RunCommand.swift:88-90`).

**d. Missing.**
- `GitIndexReader`: parser for the index file ("DIRC", versions 2, 3, 4 with prefix-compressed
  names, entry flags, extensions skipped). Sparse and split index: say "not listed", do not
  guess. Caps on entry count, name length and file size. A pure function over bytes, so it can
  be fuzzed.
- A step in `WorkspaceBuilder` that reads the index from the baseline copy by descriptor (not
  the live project, so a swap cannot matter), runs each path through the exclusion rules (an
  entry point that matches a path without a file on disk; the token-content rules for `.npmrc`
  need the blob, so list by name and say so) and returns the tracked excluded files.
- Output: a warning before the run ("n tracked file(s) match excluded patterns; their content
  stays readable in git history: ...", names capped) in `warnings`, and a stored field for the
  Info tab (a new migration after `Migration0001.swift`, or a field of the stored summary).
- Wording changes in the docs and a traceability row.
- Quiet handling for `.git` as a file, a missing index and a packed-refs-only repository.

**e. Dependencies.** The preview (item 6) would show it; the Info tab is M6b. No VM. Testable
with hand-made index files (`tests/fixtures`). M4's rule that excluded files are never applied
(9.11) is separate.

**f. Size.** Small to medium (about 350 to 600 lines with tests).

**g. Trust boundary.** Yes, untrusted input: `.git/index` can come from any cloned project and
`aviaryd` is unsandboxed (A2). Bound counts, lengths and offsets, never crash, read by
descriptor with no link following, add a fuzz test. Host only; no guest data.

---

## 9. Registration of the daemon with `SMAppService`

**a. Specification.**
- 3.1 step 2: S:620-623 (registers `agentboxd` as a login item; if turned off, the step says so
  and opens System Settings, Login Items and Extensions).
- 6.1: S:2392-2397. 14.1: S:5973-5975 (Mach service in the LaunchAgent's `MachServices`).
- 15.4 bundle layout: S:6517-6531 (plist names `BundleProgram Contents/MacOS/agentboxd` and the
  Mach service; "the app registers it with `SMAppService.agent(plistName:)`" at S:6529-6531).
- 15.5 signing and entitlements: S:6533-6560.

**b. Amendments and ADRs.** m2-plan R3 (`m2-plan.md:22`): nothing in M2a registers the real
service. R1 defers `SMAppService` to M2b. `docs/plans/m1-plan.md:153` points to C2 (M2).
`docs/plans/m6-plan.md:98` and `docs/plans/roadmap.md:139` list it under M6 part b too (an
overlap the plan must settle). `docs/installer-notes.md:62-77` (state "Unknown, not built";
what the installer must do: bundle plist in `Contents/Library/LaunchAgents`, handle "requires
approval", no `sudo`, bundle-relative paths, App Translocation check). ADR 0006 keeps Setup and
the minimal menu bar.

**c. What exists.**
- A plist: `packaging/com.iraven.aviary.daemon.plist` (Label, `BundleProgram`
  `Contents/MacOS/aviaryd`, `MachServices`). It has no `ProgramArguments`, so the daemon would
  start without a command and exit with "aviaryd needs a command"
  (`daemon/aviaryd/Daemon/ForegroundCommands.swift:134-136`). It needs `serve` as an argument.
- `project.yml` does not copy this plist into the bundle (no `LaunchAgents` in it; the
  post-build script at `project.yml:86-100` copies helpers and resources only).
- No `SMAppService` use anywhere in code. The preview uses `launchctl bootstrap` from a plist
  in its own root: `apps/Aviary/Core/Sources/DaemonSupervisor.swift:1-331` (plist text about
  100-130, bootstrap 159-175, bootout 317-331). The integration runner does the same
  (`tests/integration/runner/RunHost.swift:100-130`, `328`).
- Service names: `shared/AviaryKit/Sources/AviaryKit/XPC/ServiceName.swift`. The Release peer
  policy needs a team identifier (`PeerPolicy.swift:23-34`); without one the Release build
  refuses every connection.
- The CLI finds or starts the daemon through `cli/aviary/Run/DaemonLauncher.swift:1-129`.

**d. Missing.**
- Bundle: put the plist in `Contents/Library/LaunchAgents/` (copy step in `project.yml`), add
  `ProgramArguments`, check that `BundleProgram` and `ProgramArguments` together are accepted.
- App code: an `SMAppService.agent(plistName:)` wrapper behind a protocol (fake in tests):
  `register()`, `status` (`notRegistered`, `enabled`, `requiresApproval`, `notFound`),
  `unregister()`, `SMAppService.openSystemSettingsLoginItems()`; a state sentence for the
  Dashboard or Setup; how it sits beside `DaemonSupervisor` (Debug keeps `launchctl`, Release
  uses `SMAppService`).
- Re-register after an app update; App Translocation detection with a "move to Applications"
  sentence (installer-notes 3.4).
- Release signing: a Developer ID team id (owner decision, installer-notes section 1). Without
  it the Release path can be built but not run end to end.

**e. Dependencies.** Needs a signed app in `/Applications` to test for real; an unsigned build
from a build folder returns `.notFound` or fails. Only the wrapper and the plist content can be
tested with fakes and a plist check. Real registration adds a login item, a system setting, so
it is an owner step (stop and ask). Item 4's measurement depends on it. Overlap with M6b to
settle.

**f. Size.** Small to medium (about 250 to 450 lines plus owner test steps).

**g. Trust boundary.** Yes, the XPC peer check: a Release service accepts only peers that meet
the signing requirement, and an empty or malformed team id must refuse (already coded). The
registration itself changes login items.

---

## Cross-item notes

- An order that fits the dependencies: 8 and 6 (small, independent), then 1 and 2 together
  (same relay), then 3, then 5, then 7 (bulk protocol, needs review), then 9 and 4 (need the
  owner and a signed build for the real check).
- Items that need the owner or a login-session step: 3 (real sleep), 4 (privacy prompt), 9
  (login item), and the real-guest half of 7.
- Items that need an independent review under the project rules: 7, 8, 2, 1, 9.
- Rough total: 5000 to 7500 lines with tests.

---

## How integration scenarios are registered and run today

- Runner program: SwiftPM product `aviary-integration`, sources in
  `tests/integration/runner/` (`main.swift` calls `RunnerCommand.main`,
  `RunnerCommand.swift:1-134`). Options: `--list`, `--dry-run <name|all>`, `--self-test`,
  `<scenario name>`. A scenario that boots VMs refuses unless `AVIARY_ALLOW_VM=1` (`VMGate`;
  `Scenario.swift:60-110`).
- Registration: a scenario is a struct conforming to `Scenario` (`Scenario.swift:20-24`,
  `ScenarioInfo` 6-18). Add it to `Catalog.all` (`Scenario.swift:27-52`), put its name into
  `Catalog.m2Names` (`Scenario.swift:67-70`) and into `M2_SCENARIOS` in `Makefile:211-213`.
  The self-tests count names and must change with each addition:
  `tests/integration/runner/RunSelfTest.swift:29` (`m2Names.count == 8`) and
  `tests/integration/runner/SelfTest.swift:114`.
- Run-scenario support: `RunHost.swift:1-588` (writes a plist in the scenario root, `launchctl
  bootstrap gui/<uid>`, waits until `aviary ps` answers, boots out at the end),
  `RunPtyDriver.swift:1-343` (drives the CLI on a pty), `RunScenarioKit.swift:1-120`
  (`expect`, `finish`, `hashes`, `newWorkspace`). Scenario files:
  `RunTerminalScenarios.swift`, `RunFilesScenarios.swift`, `RunHandsOnScenario.swift`.
- Makefile targets:
  - `m2-gate` (`Makefile:192-198`): `m1-gate`, then `swift test --filter
    'TerminalFilterTests|GuestFrameFuzzTests|XPCRunTests'`, then `aviary-integration --dry-run
    all`. Boots nothing. `m6-gate` (200-207) is `m2-gate` plus `AviaryAppCoreTests`.
  - `m2-integration` (`Makefile:215-221`): needs `AVIARY_ALLOW_VM=1`; builds the runner
    (`integration-build`, `Makefile:63-66`) and runs each name of `M2_SCENARIOS` in turn.
  - `test-integration` (68-71) runs one scenario by `SCENARIO=<name>`. `m1-integration`
    (180-186) is the M1 list.
- Existing M2a scenarios (`Catalog.m2Names` and `M2_SCENARIOS`, 8 names): `run-version`,
  `run-shell`, `run-resize`, `run-pipe`, `run-workspace`, `run-boundary`, `run-stop`,
  `run-filter`. A ninth, `run-hands-on` (`RunHandsOnScenario.swift:13`), is in `Catalog.all`
  but not in `M2_SCENARIOS`. M1 scenarios: `smoke`, `build-base`, `boot-hello`, `stop-deletes`,
  `vsock-a1`, `two-boots`, `seal-digest`, `golden`, `failures`, `status-sequence`, `retention`,
  `rebuild-timing`, `rosetta`, `measure-boot`, plus `config-validate` (boots nothing).
- Known limits (`docs/HANDOVER.md:217`): each scenario builds the base image again (about 2
  minutes); `buildAndWait` has no deadline.
- Candidate M2b scenarios: `run-attach` (two terminals on one run), `run-cast` (file exists
  and replays), `run-state` (state saved and restored across two runs), `image-xpc` (build
  and status through the daemon while `serve` holds the lock). Sleep, folder access and
  `SMAppService` have no automated scenario (owner steps).

## Not found

- No spec text on how to detect sleep, who owns the folder-access prompt, or what a late
  terminal sees. These are plan rulings.
- No document records the result of the B9 measurement; only the risk row
  `docs/HANDOVER.md:164`.
- The nearest section header above the TODO table (S:7608-7620) is 18.1 at S:7560; I did not
  confirm the table's own section number.
- I did not read `RunCoordinator.start` line by line, so the "split decide from do" estimate
  for `previewRun` is from its structure (`RunCoordinator.swift:91-250`), not a full read.
