# M2b plan: the rest of the run path

Written by the managing session on 2 December 2026. M2b is the part of M2 that the preview
did not need (ruling R1 of `docs/plans/m2-plan.md`). The facts this plan rests on, with
`path:line` references to the specification, the amendments and the code, are in
`docs/plans/m2b-survey.md`. A task block points into that file instead of repeating it.

The rulings, layout and conventions of `docs/plans/m2-plan.md` (sections 1, 3 and 4) still
hold. Builders follow `docs/plans/builder-rules.md`.

## 1. Rulings

Each one is a reading of the specification, the amendments or an ADR, unless it says
"amendment".

| # | Ruling |
|---|---|
| T1 | M2b is built in three waves. **Wave A**: five parts that share no file (the git index reader, the cast recorder, the sleep watcher, the folder probe, the login service). **Wave B**: what joins them to the run path (the fan-out and `aviary attach`, then the coordinator wiring). **Wave C**: the image commands behind XPC and saved agent state. Wave C gets its task blocks when wave B is accepted. |
| T2 | `previewRun` is not built in v1. Its only consumer in the specification is the New Run sheet, which ADR 0006 defers. Amendment C6 records it. |
| T3 | Fan-out (spec 3.4, 14.3). At most 4 terminals on one run. Every terminal may send data, a signal and the end of input. The last resize that arrives wins. A terminal that joins late sees only output from that moment on (the guest keeps no scrollback). The exit frame goes to every terminal. A terminal that falls 4 MiB behind is closed alone, with a sentence on its line; the run goes on. The run ends as a Stop does when the last terminal closes. Attach to a run that is not Running is refused with `invalidState`. |
| T4 | `terminal.cast` (spec 13.9, 13.13) is asciicast version 2. It records output (`"o"`) and resizes (`"r"`), never input, so a typed password is not stored. Output in pipe mode (the stderr frames) is recorded as output. Guest bytes are decoded as UTF-8 across frame borders; a wrong byte becomes U+FFFD. The file holds unfiltered guest output; the filter of spec 7.7 is applied at export (M5). Nothing on the Mac renders the file before that. The file is created under the run folder by descriptor with `O_EXCL` and `O_NOFOLLOW`, mode 0600. At 64 MiB the recorder writes one last event that says the recording was cut, and stops. A write failure ends the recording and never the run. |
| T5 | Sleep (ADR 0007). `aviaryd serve` watches power events with `IORegisterForSystemPower` on its own thread and run loop. Before sleep it pauses every VM and then allows the sleep; it allows the sleep after 20 seconds at the latest, whatever the pauses did. A pause that fails is logged and that VM runs on. On wake it resumes the VMs it paused for sleep, resets their heartbeat timers and records a host event. A VM carries a set of pause reasons (disk, sleep); it runs only when the set is empty. The run state is Paused while the set is not empty. `serve` also starts the disk watch that M1 built and never started. `pauseRun` and `resumeRun` over XPC are not built here: no screen of v1 calls them before M6 part b. A real sleep cannot be automated (no `sudo`); it is a step for the owner. |
| T6 | Folder access (amendment B9). Before the workspace is made, the daemon opens the project root by descriptor and reads its first entries. `EPERM` or `EACCES` refuses the run with `shareRefused` (exit 69), names the folder, and says where to grant access (System Settings, Privacy & Security, Files and Folders). No VM boots. The Setup step that asks for access ahead of time is M6 part b; which process macOS names in its prompt is measured by the owner (owner test plan). |
| T7 | Tracked excluded files (amendment A5). The reader parses `.git/index` versions 2, 3 and 4 from bytes. It reads no extension. A split index (the `link` extension) and a sparse index (`sdir`) give "not listed", with the reason, and no guess. Limits: file size 128 MiB, 2,000,000 entries, 4,096 bytes per name; beyond a limit the answer is "not listed". The index is read from the baseline copy by descriptor, never from the live project. A tracked path is listed when its name matches an excluded pattern; rules that need the file's content (the token check) match by name only, and the warning says so. The warning before the run names at most 10 paths and the count. Storing the list for the Info tab is M6 part b. |
| T8 | Login service (spec 3.1 step 2, 15.4). The Release build registers the daemon with `SMAppService.agent(plistName:)` from `Contents/Library/LaunchAgents/com.iraven.aviary.daemon.plist`; the plist gains `ProgramArguments` (`aviaryd`, `serve`). The Debug build and the preview keep `launchctl bootstrap` (M6 ruling S6). M2b builds the wrapper, its states and sentences, and the plist; tests use a fake. Registering for real adds a login item, which is a system setting, and needs a signed build: it is a step for the owner and is not run by the managing session. The Setup screen that shows the state is M6 part b. |
| T9 | Where a rule above gives a number the specification does not (4 terminals, 4 MiB, 64 MiB, 20 seconds, the index limits, 10 names), it is a starting value in one named constant, in the manner of ADR 0007. |
| T10 | Review A (`docs/plans/m2b-review-a.md`) decisions. Index reader: a gitlink entry in the index adds one sentence to the warning, "Submodules were not checked." (their indexes are not read in v1); a path with more parts than the workspace can hold gives "not listed"; the reader keeps only matching paths; a listed file carries a printable form, and its raw path is marked untrusted; a printed name is cut at 200 characters; the warning says "tracked now". Recorder: C1 controls (0x80 to 0x9F) are escaped; a write that returns 0 is a failure; the write call can be injected for a test. Sleep: every driver pause and resume has its own limit of 15 seconds, and one that passes it counts as failed; a reason is recorded per VM as its own pause returns; a pause that lands late is resumed; a failed resume is tried again 3 times, 2 seconds apart, for sleep and for disk; the live source answers every open sleep notice at `stop()` and when it has no handler, tears down on its own thread, and refuses a second `start`. Accepted and left: no backstop timer outside Swift concurrency (3.5); a VM still booting at the sleep notice is not paused (3.6); the paused message names the first reason only (3.7). |
| T11 | Task 6 choices kept. With one terminal, a client 4 MiB behind is closed and the run then ends as Interrupted (before: Failed); this follows T3, where the run ends when its last terminal closes. A terminal cut for lag gets 1 second to read the sentence before the close. A fifth terminal is refused with `capacity`. A recording that cannot open or that stops does not fail the run; task 8 logs the reason. |
| T12 | Task 8 follow-up. The run state table gains Paused: Running may move to Paused and back, and a Paused run may end as Completed, Failed or Interrupted. A Paused run counts as active, so a daemon that restarts recovers it like a Running one. Task 8 choices kept: the folder access probe runs at both opens of a project; an unreadable disk is logged once; the tracked-and-excluded warning shows in the banner only; the watches stop when the daemon closes; a pause that arrives while a run starts is applied once the run is Running. The reason a recording stopped reaches the daemon log once, with the run id. |
| T13 | Review B (`docs/plans/m2b-review-b.md`) decisions. An attached terminal is a guest of the run: a hangup, a termination signal or the end of its input closes that terminal alone and is not sent to the agent; the terminal that started the run behaves as before (B-1). A terminal the daemon cut while the run goes on says so, and does not say the daemon went away (B-2). A pause reason carries a count of its pauses, so a resume that lands late clears only the pause it belonged to (B-3); a resume that failed late is tried again like any failed resume, and one that never returns is accepted and left, as 3.5 was (B-4); a failed undo of a late pause is recorded as a pause of that reason so the retry sees it (B-5); a late landing triggers a tick of the run states (B-6). Attach is refused once a Stop has begun; a Paused run may be attached, since it is live and T3 meant ended runs (B-7). A finished terminal forwards nothing more (B-8). The exit frame is never the frame that cuts a slow terminal (B-9). B-10 was real and is fixed: the coordinator waits until the recording is closed before it deletes the run folder. Exit codes: an attached terminal that leaves on a signal exits 128 plus the signal number, and 0 when its input ends; a terminal the daemon cut while the run goes on exits 74, and 75 stays the code for a lost daemon. B-9 holds for a run with one terminal too. When two sleep or wake requests overlap, the newest one wins. |
| T14 | Wave C, image commands behind XPC (spec 14.1, 14.2; survey section 5). The daemon gains `imageStatus`, `buildImage`, `buildBase`, `cancelBuild`, `listBuilds` and `readBuildLog`. Progress and the log are pulled, not pushed: `readBuildLog(buildId, offset)` returns at most 64 KiB, the next offset and whether the build has ended; the CLI asks once a second. `subscribeBuild` is not built (amendment C7). `deleteImageVersion` is not built here: nothing calls it before M6 part b. A build that a client asks for goes through the same build queue as a build that a run needs, so one build runs at a time, and a second request for a build that is queued or running joins it and gets its id. `aviary image build` follows the build; Ctrl-C, a termination signal and a hangup send `cancelBuild` and exit 130; a CLI that dies leaves the build running, and the next `aviary image build` joins it. Client input is bounded like `startRun`: the project path, the agent id, and a build id of the daemon's own form. Every log line passes `SafeText` before it reaches a terminal. The four `aviary image` commands reach the daemon through `DaemonLauncher` and keep exit codes 69, 75 and 78; they no longer start `aviaryd` as a child and no longer read the database. The foreground commands `aviaryd image build` and `aviaryd base build` stay: the preview app (M6 ruling S8) and the scenarios use them. The app's move to these methods is M6 part b. |
| T15 | Wave C, saved agent state (spec 12.1, 14.3, 14.5; amendments A2, A6; survey section 7). `persist` entries are paths below the guest home, written `~/...`, with no `..` and no empty part, at most 8. The state of one project and one agent is one file, `projects/<project-id>/agent-state/<agent-id>/state.bin`, mode 0600, written to a temporary name beside it and renamed. It holds the records the guest sent, after the daemon checked them; the Mac never unpacks it, so no path a guest chose ever becomes a path on the Mac. A record is a regular file: a relative path below one of the `persist` entries, a mode, its bytes. Links, devices, sockets and anything else are skipped by the guest and counted. Limits: 20,000 files, 64 MiB per file, 256 MiB together, 1,024 bytes per path; a save beyond a limit is refused as a whole and the earlier state stays. The records travel on the bulk channel in frames of at most 256 KiB, and an end record carries the count and the byte total; a total that does not match fails the transfer. Restore happens after `configureRun` and before the agent starts; the guest writes below the home with the rules of `homefiles.go`, owner `agent`, files with mode and 0600, folders 0700. Save happens after the agent has exited and before the VM stops, with a limit of 60 seconds; it is tried for a Stop too and skipped when the guest is gone. A failed restore or save never fails the run: it adds a warning, and a stored file that fails its check is renamed `state.bad` and the run starts without state. Two runs of one project at once: the save that ends last wins. `aviary run --no-saved-state` (and the same field of `StartRunRequest`) neither restores nor saves, and leaves the stored state as it is. The banner says "Saved agent state restored: <size>, saved <time>." There is one state per project and agent; no other retention rule in v1. The Info tab is M6 part b. |
| T16 | Rulings on review C (`docs/plans/m2b-review-c.md`). C-1: `cancelBuild` does not stop a build that a run waits for; the reply says so and `aviary image build` prints "the build goes on for a run" and exits 130. A cancel while only clients follow still cancels for all of them. C-2 and C-3: one check, `PersistEntry.check` in AviaryKit, is used by the definition loader, the wire check and the store; an entry may name a file or a folder, has at most 512 bytes after `~/`, no control character, and no entry may lie below another; a bad definition is refused at load with the entry named. C-4: a run whose restore was tried and did not end well does not save; the earlier state is kept and the run says so. A file set aside as `state.bad` and "no state yet" still save. C-5: the bulk channel does not use the terminal's rate limiter; its size limits bound it. C-6: loading and writing state run off the coordinator's actor. C-7, C-8: the registry has a closed flag, a starting build is cancelled too, and `close()` has one deadline of 30 seconds. C-9: the client reads on at once while a chunk holds more than half the limit. C-10, C-11: the guest skips files with more than one link, files not owned by the agent and other file systems, stops at 512 levels and reads names in batches. C-12: `serve` sweeps leftover temp files of every `agent-state` folder once at start. C-13, C-14: fixed as the review says. C-15: no change now; decided when `homeFiles` is used again. C-16 and point 4: save and restore notes go to the daemon log and into `RunSummary`, and `aviary run` and `aviary attach` print them before the result line. C-17: no change. Point 1: `buildImage` answers with a reply that holds no build and the sentence when nothing is to build; `aviary image build` prints it and exits 0. Point 2: modes stay as built. Point 3: `aviary image list` shows the current line of each project; every version waits for M6 part b with `deleteImageVersion` (noted in the owner test plan). Point 5: no change. Point 6: the virtio connect gets a limit of 30 seconds. |
| T17 | Rulings on the second pass of review C (`docs/plans/m2b-review-c2.md`), which checked the fixes of T16. D-1: a file that is the parent folder of an earlier record is refused at save (the paths are sorted at the end frame; a path plus `/` may not be a prefix of its neighbour). When the guest answers that a restore failed, the daemon sets `state.bin` aside as `state.bad`, as it does for a damaged file, so later runs start without a state and save again; a failure of the VM or of the channel does not set it aside. The note says that the state was set aside. This narrows C-4 of T16: the run whose restore failed still does not save. D-2: a client whose cancel was refused no longer counts as waiting; the last run to leave then cancels the build. D-3: a build that is being cancelled takes no new waiter; a run that asks in that window waits for its end and starts a new build. D-4: the count of files the guest left out goes into a note. D-5: the notes of a run are bounded where they are added; the first seven and the last one are kept. D-6 to D-12: no change now; each is a note in the review file. |
| T18 | Rulings on the third review (`docs/plans/m2b-review-c3.md`), which checked the fixes of T17. E-1: the stored state is set aside only when the guest says that its own work on the files failed. The guest answers a new status, `restoreIncomplete`, when the stream from the host ended early, was aborted or could not be read; that answer, like a time limit, keeps `state.bin`. The daemon also keeps it when its own writer failed or the time limit fired, whatever the guest answers; the watchdog posts the time limit before it closes the channel. E-2: the last rename of a save and the check with rename of a set-aside run one at a time for one project and agent. E-3: the CLI's wait for the end of a run is bounded by the clock (75 seconds), not by a count of attempts. E-4: when that wait runs out while the run is still ending, the CLI prints "this terminal was disconnected after <time>; the run is still ending" and exits 74. E-5: a cut terminal that finds the run Completed or Failed prints that result and exits with it, whether or not it saw the run ending first. E-6: the wait for a build that is being cancelled ends when the waiting run is cancelled. E-7: accepted; a cancel is not tied to a connection, the comment is corrected. E-8 to E-11: no change. |

## 2. Task table

| Task | What | Agent | Wave | After |
|---|---|---|---|---|
| 1 | Git index reader and path matching | builder-boundary | A | |
| 2 | Cast recorder | builder-boundary | A | |
| 3 | Sleep watcher and pause reasons | builder-boundary | A | |
| 4 | Folder probe | builder | A | |
| 5 | Login service wrapper and plist | builder | A | |
| 6 | Terminal fan-out, `attachRun`, recording tap | builder-boundary | B | 2 |
| 7 | `aviary attach` | builder | B | 6 |
| 8 | Coordinator wiring: probe, listing, pause state, watches in `serve` | builder-boundary | B | 1, 3, 4, 6 |
| 9 | Integration scenarios `run-attach`, `run-cast`; gate `m2b-gate` | managing session | B | 7, 8 |
| 10 | Independent review of tasks 1, 2, 3, 6, 8 | reviewer | B | 9 |
| 11 | Real boots of the new scenarios | managing session | B | 10 |
| 12 | Image methods: types, protocol, daemon API | builder-boundary | C | 11 |
| 13 | Image builds inside `serve` | builder-boundary | C | 12 |
| 14 | `aviary image` over the daemon | builder | C | 12 |
| 15 | Agent state store and `persist` | builder-boundary | C | 11 |
| 16 | Bulk frames and the guest half | builder-boundary | C | 11 |
| 17 | Restore and save in the run | builder-boundary | C | 13, 14, 15, 16 |
| 18 | Scenarios `image-xpc`, `run-state` | managing session | C | 17 |
| 19 | Independent review of tasks 12, 13, 15, 16, 17 | reviewer | C | 18 |
| 20 | Real boots | managing session | C | 19 |

One owner per file. A file named under "Creates" or "Edits" of a task belongs to that task
alone until the task is accepted.

## 3. Tasks

Every task: read the rulings above, then the survey section named, then the code it names.
Tests are Swift Testing, in the test target of the module. No test touches the real home
folders, the network or a VM. Acceptance commands run from the repository root.

### Task 1. Git index reader and path matching

- Read: ruling T7; `docs/plans/m2b-survey.md:445-490`; `daemon/aviaryd/Workspace/Exclusions.swift`.
- Creates: `daemon/aviaryd/Workspace/GitIndexReader.swift` (a pure function from bytes to a
  result: the tracked paths, or "not listed" with a reason; no file access in the parser),
  `daemon/aviaryd/Workspace/TrackedExcluded.swift` (opens `.git/index` below a folder
  descriptor with `O_NOFOLLOW`, applies the limits, matches each path against the exclusion
  rules, returns the listed paths and the warning sentence),
  `daemon/aviaryd/Workspace/Tests/AviaryWorkspaceTests/GitIndexReaderTests.swift`,
  `.../TrackedExcludedTests.swift`.
- Edits: `daemon/aviaryd/Workspace/Exclusions.swift` only to add an entry point that matches
  a relative path without a file on disk. Existing behaviour must not change.
- Tests must cover: versions 2, 3 and 4 built by hand in the test (version 4 with prefix
  compression), extended flags of version 3, the `link` and `sdir` extensions, a truncated
  file at every length of a small valid index, a wrong signature, a wrong version, an entry
  count larger than the data, a name without its terminator, a name over the limit, `.git`
  as a file, a missing index, an index that is a symbolic link. A loop over 2,000 random
  mutations of a valid index must never crash and never read out of bounds.
- Does not edit `WorkspaceBuilder.swift` (task 8).
- Acceptance: `swift build --build-tests`; `swift test --skip-build --filter AviaryWorkspaceTests`; `make lint`.

### Task 2. Cast recorder

- Read: ruling T4; `docs/plans/m2b-survey.md:106-146`;
  `shared/AviaryKit/Sources/AviaryKit/Terminal/TerminalFrame.swift`.
- Creates: `daemon/aviaryd/Telemetry/CastRecorder.swift`,
  `daemon/aviaryd/Telemetry/Tests/AviaryTelemetryTests/CastRecorderTests.swift` (use the
  folder the other tests of the target are in).
- The recorder takes a run folder descriptor or path, the first size and a clock. Its calls
  (`output(_:)`, `resize(cols:rows:)`, `close()`) never block the caller for file I/O longer
  than one write and never throw into the caller. It is safe to call from one serial context;
  say in a comment which.
- Tests must cover: the header line, an output event, a resize event, a multi-byte character
  split across two frames, a wrong byte, control bytes and quotes escaped as JSON, the size
  limit with its last event, a file that already exists (refused, recording off), a symbolic
  link at the file's name (refused), mode 0600, events after `close()` ignored, every line
  parses as JSON.
- Does not edit `TerminalRelay.swift` (task 6).
- Acceptance: `swift build --build-tests`; `swift test --skip-build --filter AviaryTelemetryTests`; `make lint`.

### Task 3. Sleep watcher and pause reasons

- Read: ruling T5; `docs/plans/m2b-survey.md:150-206`; `docs/adr/0007-minimal-failure-behaviour.md`;
  `daemon/aviaryd/VM/VMManager.swift:1100-1200`; `daemon/aviaryd/VM/DiskWatch.swift`.
- Creates: `daemon/aviaryd/VM/SleepWatch.swift` (a `PowerSource` protocol with will-sleep and
  did-wake callbacks and an acknowledge call; `SleepWatch`, which pauses, acknowledges within
  the limit and resumes; the live source over `IORegisterForSystemPower`),
  `daemon/aviaryd/VM/Tests/AviaryVMTests/SleepWatchTests.swift`.
- Edits: `daemon/aviaryd/VM/VMManager.swift` (the pause flag becomes a set of reasons;
  `pauseAll(reason:)` and a resume per reason; the existing disk calls keep their names and
  behaviour), `daemon/aviaryd/VM/Tests/AviaryVMTests/VMManagerTests.swift`.
- Tests must cover, with a fake source and fake VMs: sleep pauses all and acknowledges; a
  pause that hangs still acknowledges at the limit; a pause that fails is reported and the
  others are paused; wake resumes and resets the heartbeat; a VM paused for disk stays paused
  after a wake; a VM paused for sleep stays paused when the disk recovers during the pause
  for sleep, and the reverse; two sleeps without a wake; a wake without a sleep.
- The live source is not exercised by a test. Keep it small and say so in a comment.
- Does not edit anything outside `daemon/aviaryd/VM/` (task 8 wires it).
- Acceptance: `swift build --build-tests`; `swift test --skip-build --filter AviaryVMTests`; `make lint`.

### Task 4. Folder probe

- Read: ruling T6; `docs/plans/m2b-survey.md:210-259`; `daemon/aviaryd/Workspace/ProjectRoot.swift`;
  how `AviaryError` and `shareRefused` are used in `daemon/aviaryd/Workspace/ShareRoot.swift`.
- Creates: `daemon/aviaryd/Workspace/FolderAccess.swift` (a probe that opens the folder by
  descriptor and reads up to 16 entries; a function from the `errno` to the error with its
  sentence; a helper that says whether a path lies in a folder macOS protects: Desktop,
  Documents, Downloads, iCloud Drive, removable and network volumes, used only to choose the
  sentence), `daemon/aviaryd/Workspace/Tests/AviaryWorkspaceTests/FolderAccessTests.swift`.
- The system calls go through a small protocol so a test can return `EPERM`.
- Tests must cover: a readable folder passes; `EPERM` and `EACCES` give `shareRefused` with
  the folder named and the Settings path; a real mode 000 folder is refused; a missing folder
  keeps the error it has today; another `errno` is not turned into a privacy message.
- Does not edit `WorkspaceBuilder.swift` or the coordinator (task 8).
- Acceptance: `swift build --build-tests`; `swift test --skip-build --filter FolderAccessTests`; `make lint`.

### Task 5. Login service wrapper and plist

- Read: ruling T8; `docs/plans/m2b-survey.md:494-551`; `docs/installer-notes.md` section 3;
  `apps/Aviary/Core/Sources/DaemonSupervisor.swift:1-80`.
- Creates: `apps/Aviary/Core/Sources/LoginService.swift` (a protocol over the four states and
  `register`, `unregister`, `openLoginItems`; the live type over `SMAppService`; a pure
  function from a state to the sentence the app shows; a pure check that says whether the
  bundle path is a translocated or read-only place, with its sentence),
  `apps/Aviary/Core/Tests/LoginServiceTests.swift`.
- Edits: `packaging/com.iraven.aviary.daemon.plist` (add `ProgramArguments`), `project.yml`
  (copy the plist to `Contents/Library/LaunchAgents/` in the post-build script; the managing
  session allows this edit).
- Nothing calls the live type yet, and no test may call `SMAppService`. Do not change
  `DaemonSupervisor` or `AppModel`.
- Tests must cover: each state's sentence; register and unregister through a fake; the
  translocation check on sample paths; a test that reads the plist from `packaging/` and
  checks the label, `BundleProgram`, `ProgramArguments` and the Mach service name against
  `ServiceName`.
- Acceptance: `swift build --build-tests`; `swift test --skip-build --filter LoginServiceTests`; `make lint`.

### Task 6. Terminal fan-out, `attachRun`, recording tap

- Read: rulings T3 and T4; `docs/plans/m2b-survey.md:34-102`; the files it names.
- Creates: `daemon/aviaryd/Telemetry/TerminalFanOut.swift` and its tests.
- Edits: `daemon/aviaryd/Telemetry/TerminalRelay.swift`, `daemon/aviaryd/Runs/RunParts.swift`,
  `RunSession.swift`, `RunCoordinator.swift`, `LiveRunParts.swift`, the XPC protocol,
  `DaemonConnection.swift`, `DaemonAPI.swift`, `ServeTypes.swift`, `LiveServeServices.swift`,
  `cli/aviary/Tests/AviaryCLITests/FakeDaemon.swift`, and the tests of these.
- The M2a behaviour with one terminal must not change: the eight scenarios stay as they are.
- Acceptance: `swift build --build-tests`; `swift test --skip-build --filter 'AviaryTelemetryTests|AviaryRunsTests|XPCRunTests|AviarydTests'`; `make lint`.

### Task 7. `aviary attach`

- Read: ruling T3; `docs/plans/m2b-survey.md:68-90`; `cli/aviary/Run/RunCommand.swift`.
- Creates: `cli/aviary/Run/AttachCommand.swift` and its tests. Edits: `cli/aviary/AviaryCLI.swift`.
- Acceptance: `swift build --build-tests`; `swift test --skip-build --filter AviaryCLITests`; `make lint`.

### Task 8. Coordinator wiring

- Read: rulings T5, T6, T7; the results of tasks 1, 3, 4.
- Edits: `daemon/aviaryd/Workspace/WorkspaceBuilder.swift`, `daemon/aviaryd/Runs/RunCoordinator.swift`,
  `RunBanner.swift`, `LiveRunParts.swift`, `daemon/aviaryd/Daemon/ServeCommand.swift`,
  `LiveServeServices.swift`, and their tests.
- Acceptance: `swift build --build-tests`; `swift test --skip-build --filter 'AviaryWorkspaceTests|AviaryRunsTests|AviarydTests'`; `make lint`.

### Wave C

Tasks 12, 15 and 16 share no file and start together. Task 13 and 14 follow 12. Task 17
follows 13 to 16, because it edits the coordinator and the run request.

### Task 12. Image methods: types, protocol, daemon API

- Read: ruling T14; `docs/plans/m2b-survey.md:263-328`; the files its part c names.
- Creates: tests beside the existing XPC and `DaemonAPI` tests.
- Edits: `shared/AviaryKit/Sources/AviaryKit/XPC/ImageTypes.swift`, `AviaryDaemonProtocol.swift`,
  `DaemonConnection.swift`, `daemon/aviaryd/Daemon/Service/DaemonAPI.swift`, `ServeTypes.swift`
  (new entries of `ServeServices`, with a fake for tests),
  `cli/aviary/Tests/AviaryCLITests/FakeDaemon.swift`.
- In `LiveServeServices.swift` add only what makes the build pass: each new entry answers
  "not available" until task 13.
- Tests must cover: every new request refused when a field is too long, empty, or not of the
  daemon's form; `readBuildLog` never returns more than 64 KiB and refuses a negative offset;
  an unknown build id; the peer check still applies to the new methods.
- Acceptance: `swift build --build-tests`; `swift test --skip-build --filter 'AviaryKit|AviarydTests|AviaryCLITests'`; `make lint`.

### Task 13. Image builds inside `serve`

- Read: ruling T14; the result of task 12; `daemon/aviaryd/Daemon/ForegroundCommands.swift:892-1071`;
  how a run builds a project image in `daemon/aviaryd/Runs/LiveRunParts.swift`.
- Creates: `daemon/aviaryd/Daemon/Service/LiveImageServices.swift` and its tests.
- Edits: `daemon/aviaryd/Daemon/Service/LiveServeServices.swift` only to hand the new entries
  to the new file.
- A build asked by a client and a build a run needs use one queue. Cancel reaches the driver
  the way the foreground command's signal does. The log is read by descriptor from the build's
  own log file, never by a path a client gave.
- Tests must cover: a second request joins the first; cancel of a queued and of a running
  build; a log read at an offset past the end; a build that ends while a client reads.
- Acceptance: `swift build --build-tests`; `swift test --skip-build --filter 'AviarydTests|AviaryImages'`; `make lint`.

### Task 14. `aviary image` over the daemon

- Read: ruling T14; the result of task 12; `cli/aviary/ImageCommand.swift`,
  `cli/aviary/ImageBuildCommand.swift`, `cli/aviary/Run/DaemonLauncher.swift`,
  `cli/aviary/Run/SafeText.swift`.
- Edits: `cli/aviary/ImageCommand.swift`, `cli/aviary/ImageBuildCommand.swift` and their tests.
- The text each command prints stays as it is where the daemon gives the same facts.
- Tests must cover, against the fake daemon: each command's output and exit code; `logs -f`
  ends when the build ends; Ctrl-C during `image build` sends one `cancelBuild` and exits 130;
  a log line with escape sequences is printed made safe; a daemon that cannot start gives 75.
- Acceptance: `swift build --build-tests`; `swift test --skip-build --filter AviaryCLITests`; `make lint`.

### Task 15. Agent state store and `persist`

- Read: ruling T15; `docs/plans/m2b-survey.md:374-432`; `daemon/aviaryd/Images/AgentDefinition.swift`;
  `daemon/aviaryd/Storage/ProjectQueries.swift`.
- Creates: `daemon/aviaryd/Workspace/AgentStateStore.swift` (the folder, the temporary file and
  the rename, the check of a stored file, `state.bad`, size and time for the banner; every
  open by descriptor with `O_NOFOLLOW`), `daemon/aviaryd/Workspace/AgentStateRecords.swift`
  (a pure checker of a stream of records against the `persist` entries and the limits), and
  their tests.
- Edits: `daemon/aviaryd/Images/AgentDefinition.swift` (read and check `persist`) and its tests.
- Tests must cover: a path with `..`, an absolute path, a path outside every `persist` entry,
  an empty part, a path of 1,025 bytes; each limit at its edge and one past it; a total that
  does not match; a link in place of the folder or the file; a save that fails half way
  leaves the earlier state; a damaged stored file becomes `state.bad`.
- Acceptance: `swift build --build-tests`; `swift test --skip-build --filter 'AviaryWorkspaceTests|AviaryImages'`; `make lint`.

### Task 16. Bulk frames and the guest half

- Read: ruling T15; `docs/plans/m2b-survey.md:393-420`; `guest/linux/internal/run/homefiles.go`,
  `walk.go`; `guest/linux/internal/proto/`; `shared/AviaryKit/Sources/AviaryKit/Guest/`.
- Creates: `shared/AviaryKit/Sources/AviaryKit/Guest/BulkFrame.swift` and its tests;
  `guest/linux/internal/proto/bulk.go`, `guest/linux/internal/run/agentstate.go` and their tests.
- Edits: `shared/AviaryKit/Sources/AviaryKit/Guest/ControlMessage.swift` and
  `guest/linux/internal/proto/control.go`, `run.go` (the `persist` list in `configureRun`, the
  messages that start and end a restore and a save), `guest/linux/internal/agent/agent.go`.
- The Swift and the Go encoders must agree: shared fixtures, as the control messages have.
- Tests must cover, in Go: a link, a device and a socket are skipped and counted; a file that
  grows while it is read; a restore record that would leave the home or pass through a link;
  modes on restore; each limit. In Swift: every malformed frame is refused.
- Acceptance: `swift build --build-tests`; `swift test --skip-build --filter AviaryKit`;
  `cd guest/linux && go test ./... && go vet ./...`; `make lint`.

### Task 17. Restore and save in the run

- Read: ruling T15; the results of tasks 15 and 16; `daemon/aviaryd/Runs/RunCoordinator.swift`
  (the start and the end of a run); `daemon/aviaryd/VM/GuestChannels.swift:740-780`.
- Edits: `daemon/aviaryd/VM/GuestChannels.swift` (the bulk channel carries the frames of task
  16 and nothing else), `daemon/aviaryd/Runs/RunCoordinator.swift`, `RunParts.swift`,
  `LiveRunParts.swift`, `RunBanner.swift`, `shared/AviaryKit/Sources/AviaryKit/XPC/RunTypes.swift`,
  `cli/aviary/Run/RunCommand.swift`, and their tests.
- Tests must cover: a guest that sends frames when none was asked for; a save that passes 60
  seconds; a save after a Stop; a guest that is gone; `--no-saved-state`; the banner line; two
  runs of one project; a failed restore starts the run with a warning.
- Acceptance: `swift build --build-tests`; `swift test --skip-build --filter 'AviaryRunsTests|AviaryVMTests|AviarydTests|AviaryCLITests'`; `make lint`.

### Tasks 18 to 20. Scenarios, review, real boots

- 18, managing session: scenarios `image-xpc` (`aviary image build`, `status`, `list`, `logs`
  and a cancel, all while `serve` runs) and `run-state` (a run writes below a `persist` folder
  and a link beside it; the next run of the project finds the file and not the link; a run
  with `--no-saved-state` finds nothing and changes nothing). Both join `M2B_SCENARIOS`.
- 19, reviewer: tasks 12, 13, 15, 16 and 17, findings in `docs/plans/m2b-review-c.md`.
- 20, managing session: the two scenarios and the ten earlier ones on real VMs. The guest
  binary changes in task 16, so the base image is built again.

## 4. Approval points

- No download. Real boots use the base image that the scenarios already build (M1 approval
  points B1 and B2).
- Not run by the managing session, left for the owner with steps in `docs/owner-test-plan.md`:
  a real sleep and wake during a run; the folder access prompt; registering the login service.

## 5. Risks

- The fan-out changes the relay every run uses. The eight M2a scenarios are the guard, and
  they run again on real VMs in task 11.
- The index reader and the recorder take bytes someone else chose. Both get the review of
  task 10 before their commit.
- `IORegisterForSystemPower` in a daemon without a main run loop: the live source owns a
  thread. Only a real sleep proves it.
