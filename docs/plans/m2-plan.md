# M2 plan: the run path

Written 1 December 2026 by the managing session, under the standing go-ahead in
`.claude/rules/project.md`. M2 is amendment C2's "Run path: XPC, the shims and CLI, the terminal
relay with the filter and pipe mode, Isolated workspace, share boundary, folder access, Claude
Code bring-up" (spec 3.1 to 3.4, 9.1 to 9.4, 9.13, 12.3, 12.8, 14; spec 16.3).

The specification text is `.build/spec/agentbox-build-specification-r2.txt` (made with
`pdftotext -layout`; line numbers below are lines of that file, written `L<n>`). The state of the
code before M2 is in `.build/m2-inventory.md`, with `path:line` references; read the part that
names your files before you change them.

## 1. Rulings

Decided by the managing session on 1 December 2026. Each one is a reading of the specification,
the amendments or ADR 0006, not a change to them, unless it says "amendment".

| # | Ruling |
|---|---|
| R1 | M2 is built in two parts. **M2a** is the path the preview needs: one terminal per run, from `aviary run` to the agent's exit. **M2b** follows the preview: `aviary attach` and the fan-out, `terminal.cast`, pause on sleep (ADR 0007), folder access (B9), the image commands behind XPC, `previewRun`, saved agent state (A6), the listing of tracked excluded files (A5), registration with `SMAppService`. This plan details M2a. |
| R2 | v1 limits (ADR 0006): Linux guest, agent `claude-code`, guest user `agent` (uid 1000), Isolated workspace. `--fs direct`, `--user`, `--apply automatic` and `--image` are parsed and refused with exit 64 and the sentence "not in this version of Aviary". No warm VM. |
| R3 | The daemon's API is the `@objc` protocol of spec 14.1 over `NSXPCConnection`, with the envelope M0 built. `aviaryd serve` is the service mode. In a Release build it listens on the Mach service `com.iraven.aviary.daemon` only. In a Debug build, `aviaryd serve --root <folder>` listens on the Mach service `com.iraven.aviary.daemon.dev.<8 hex of SHA-256 of the root path>`, and a client with `AVIARY_ROOT` set computes the same name. The integration runner registers that service for the session with `launchctl bootstrap gui/<uid>` from a plist inside its own root and removes it with `launchctl bootout` when the scenario ends, passed or failed. Unit tests use `NSXPCListener.anonymous()` in one process. Nothing in M2a registers the real service or touches the real home. |
| R4 | Signature checks (spec 14.1): both ends set a code signing requirement in a Release build. The requirement string is built from the team identifier in the build settings; a Release build with an empty team identifier refuses to listen and refuses to connect. A Debug build sets no requirement and checks only that the peer's user id is its own. A test reads the Release requirement; the real check with a Developer ID is M11. |
| R5 | The terminal travels as spec 14.3 says: `startRun` returns a `FileHandle`, one end of a socket pair; `aviaryd` relays the other end to the guest's terminal port (1021, A1). Both legs carry the same frames (section 3). In M2a one client holds the terminal; when it closes, the run ends as a Stop does. |
| R6 | Run VMs get a network in a Debug build only, through `av-netstack` and its development relay, as build VMs do. In a Release build a run VM's device is drained, as now. This replaces the M1 ruling R7 for Debug builds, and it is the "base netstack" of amendment C4. No policy and no record exist until M3. |
| R7 | No credential enters a VM in M2a. `claude --version` and a shell need none. The first run with a real account is a separate step after M2a (spike 3 and C4), and it looks in Vault first. |
| R8 | Project id (spec 3.2, M0 plan question 13): `<name>-<6 hex>`. The name is the root folder's last component, lowercased, with every character outside `a-z0-9-` turned into `-`, runs of `-` joined, cut to 40 characters, `project` when empty. The hex is the start of the SHA-256 of the root's resolved absolute path in UTF-8. The Project schema fixes the id at 6 hex, so when that id exists for another path the hash is taken again over the path, a NUL byte and the attempt number (1, 2, ...) until the id is free. |
| R9 | The share boundary is the identity check of amendment A8, at run start, on an open descriptor. The lexical check of M0 stays for configuration validation only. FS-9: a root that contains a mount point is refused in M2a (the "refuse" branch of spec 9.13); whether the framework crosses mounts is measured in M2b. |
| R10 | Workspace (spec 9.2, 9.3, B13): the baseline and the workspace are made by a walk that clones file by file with `clonefile(2)`, follows no link and skips the VM-local folder names. The workspace is built in `runs/<run-id>/staging/`, which is never shared, then renamed to `vms/<vm-id>/share/workspace/`. The excluded files of spec 9.11 never enter it (the "never enter a workspace" half of MC-11; the apply half is M4). On a volume without clones the walk copies; above 5 GB the run is refused with exit 69 and the size (the prompt of 9.3 is M2b). After the VM stops, the workspace moves to `runs/<run-id>/workspace/`; that folder is the preview's output folder. |
| R11 | `.git` (spec 9.3 step 4, A5): every file named `config` under `.git` is cleaned of `credential`, `include`, `includeIf`, `core.fsmonitor`, `core.sshCommand`, `core.hooksPath` and of passwords in remote URLs; every `hooks` folder under `.git` is replaced by an empty one. When `.git` is a file, the workspace gets no git data and the banner says so. The parser reads git's configuration format itself; nothing runs `git` on the Mac (MC-8). |
| R12 | Run states in M2a: Queued (waiting for an image build), Starting, Running, then Completed (the agent exited by itself, any exit code), Failed (the run never reached Running, or the VM failed) or Interrupted (Stop, terminal closed, daemon restart). On start `aviaryd serve` marks every run it finds Queued, Starting or Running as Interrupted and stops their VMs' leftovers, as `recoverAfterRestart` does for VMs. |
| R13 | Images at run start (spec 3.3 step 4): `ImageStore.bootChoice` decides. `boot` boots, with the warning on the shim's line. `waitForBuild` and `startBuildAndWait` make the run Queued; the daemon builds the project image itself and the client prints progress lines. A missing base image fails the run with exit 69 and names `aviary image build`. While `aviaryd serve` holds the data folder, `aviary image build` exits 75 and says so (it moves behind XPC in M2b). |
| R14 | The terminal filter (spec 7.7 L2940-2946, amendment B10) is a pure streaming state machine in AviaryKit. The CLI applies it to what it writes to a terminal. Output to a pipe or file is not filtered, so JSON passes byte for byte. `security.terminalFilter: false` turns it off. |
| R15 | Exit status of `aviary run` (spec 14.2 L6081-6086, B1): the agent's own code; 128 plus the signal number when a signal ended it; 64, 69, 70, 75, 78 as the specification lists. An Interrupted run exits 75 when the daemon went away and 130 when the user stopped it. |
| R16 | The shims (spec 12.8, B8, B19) are installed by a library that takes the home folder as a parameter. M2a exposes it as `aviary shims install`, `check` and `remove`. No test and no builder runs it against the real home; the owner's test plan has the step. |
| R17 | Integration tests need a program that is not Claude Code. The runner gives the daemon its own app-contents folder (the Debug option `--app-contents`) whose `claude-code.json` has the real install part and a `launch` of `/bin/bash`. Product code has no test hook. One scenario uses the real definition and runs `claude --version`. |
| R18 | The guest protocol number stays 1 (nothing has shipped). The base image must be rebuilt after the guest changes; the image key already changes with the guest binary. |
| R19 | Terminal report requests (task 4). The filter drops only the window-title reports `CSI 20 t` and `CSI 21 t`, whose answers would carry text chosen by the guest into the user's input. Device attributes, device status, mode requests, the version request and the size reports pass: full-screen programs need them, and their answers go back into the VM, not to the Mac. OSC 52 and the other sequences of B1 are dropped as B1 says. |
| R20 | Characters of an argument (found by task 19's real boots). An entry of `argv` in `configureRun` may hold the tab, the line feed and the carriage return besides the characters of a single line: an argument goes to exec with no shell between, and a prompt given to `claude -p` often has several lines. The other C0 and C1 controls and DEL stay refused, because each costs six JSON bytes and would break the one-frame worst case. The limit of 1,024 bytes for one argument stays for the preview; a longer prompt goes through standard input. |
| R21 | Terminal frames before the guest's channel is open (found by task 19's real boots). The daemon holds a client frame for at most 10 seconds until the guest's terminal channel is connected, then fails the run with its reason. Before, the first input frame of a fast client ended the run. |
| R22 | The list of VM-local folders sent to the guest (found by task 19's real boots). The daemon sends the configured names at the root of the workspace first, then every folder the baseline walk skipped as VM-local, without repeats, at most 64. Before, the list came from the second walk, which skips nothing, so the guest bound no folder and `node_modules` written in the VM landed in the output folder (FS-16). The guest makes a root name that is absent (spec 9.4), so the output folder of a run holds those names as empty folders; the review view of M4 hides them. |

## 2. What spike 2 decided

Spike 2 ran on 1 December 2026; the finding is `docs/spikes/s2-file-door.md`. What M2a uses:

- The share works at the project's own path. `agent` (uid 1000) can change, replace, delete and create files there, although the guest shows the project's files as `root:root`. Task 12 does no `chown` and needs no user mapping; the base image's `agent` user stays as it is.
- On the Mac every file in the share belongs to the Mac user, whoever wrote it in the guest.
- The layout of spec 9.4 (dependency folders on the VM's disk) costs 7% for `npm ci`; all on the share costs 77%. Task 12 builds 9.4 as written.
- The B13 walk took 0.37 s for the test project, with or without a 383 MB `node_modules`.
- Folders named like a dependency folder that hold tracked files are missing in the workspace, so `git status` starts dirty in such a project. The banner line of B13 covers it; M4 must not read it as deletions.

## 3. Wire format added by M2a

Both sides are bound by fixtures in `tests/fixtures/vsock/`, as in M1. Task 1 writes the Swift
side and the fixtures; task 8 writes the Go side against the same fixtures.

Control channel, host to guest:

| Message | Fields |
|---|---|
| `configureRun` | `runId`; `filesystemMode` (`isolated`); `shareTag` (`share`); `mountPath` (the project root's absolute path on the Mac); `workspaceSubpath` (`workspace`); `guestUser` (`name`, `uid`, `gid`, `home`); `workingFolder` (absolute, equal to or below `mountPath`); `environment` (object of strings); `argv` (array, at least one); `caCertificate` (string, empty until M3); `vmLocalFolders` (paths relative to `mountPath`); `homeFiles` (array of `path` relative to the home, `mode`, `data` in base64; at most 16 files and 256 KiB in all) |
| `startAgent` | `columns`, `rows`, `term`; `stdin`, `stdout`, `stderr`, each `tty` or `pipe` (B1) |
| `signal` | `name`: one of `TERM`, `INT`, `HUP`, `QUIT`, `KILL` |

Control channel, guest to host: `agentExited` with `code` and `signal` (0 when none). The guest
answers `configureRun` with the existing `ready`, or with the existing `status` carrying the
failure. `flush`, `flushed`, `collectState` and `sensorState` stay refused.

Terminal channel (port 1021) and the client's socket, same frames, payload at most 64 KiB:

| Type | Name | Direction | Payload |
|---|---|---|---|
| `0x01` | data | both | bytes: to the agent's input, or from its terminal or its stdout |
| `0x02` | resize | to the guest | rows, columns: two 16-bit big-endian numbers |
| `0x03` | signal | to the guest | one byte, the signal number as Linux numbers it (2, 15, 1, 3) |
| `0x04` | exit | from the guest | code and signal: two 32-bit big-endian numbers |
| `0x05` | end of input | to the guest | empty |
| `0x06` | stderr | from the guest | bytes of the agent's stderr when stderr is a pipe (B1) |

A frame of another type, of a wrong length or in the wrong direction closes the channel and
fails the run; it is never skipped.

## 4. Layout added by M2a

| Path | Target | Holds |
|---|---|---|
| `shared/AviaryKit/Sources/AviaryKit/Terminal/` | AviaryKit | Terminal frames, the terminal filter |
| `shared/AviaryKit/Sources/AviaryKit/XPC/` | AviaryKit | The protocol's run methods, request and reply types, the connection and listener helpers |
| `daemon/aviaryd/Workspace/` | AviaryWorkspace (new; depends on AviaryKit, AviaryConfig, AviaryStorage) | Project root, project creation, share boundary by identity, clone walk, exclusions, git cleanup |
| `daemon/aviaryd/Runs/` | AviaryRuns (new; depends on Workspace, Images, VM, Telemetry, Storage, Config, Kit) | The run coordinator, the terminal relay, recovery |
| `daemon/aviaryd/Daemon/Service/` | aviaryd | `serve`, the XPC listener, the API implementation |
| `cli/aviary/Run/` | aviary | `run`, `ps`, `stop`, the terminal session, the daemon client |
| `cli/aviary/Shims/` | aviary | The shim installer and `aviary shims` |
| `guest/linux/internal/run/` | guest | Share mount, binds, user switch, the agent process, the terminal server |
| `tests/integration/runner/Run*.swift` | aviary-integration | The run scenarios and the pty driver |

One owner per file. A task changes only the files it lists; a needed change elsewhere is
reported, not made.

## 5. Task table

Builder: `S` is the `builder` agent; `B` is `builder-boundary`, for code that reads what a VM
sends or decides what a VM may reach, with security negative tests required. Both run on the
smaller model (Sonnet), as the owner asked on 1 December 2026; the review of task 18 runs on the
stronger one. Waves run in order; tasks of one wave run
at the same time. Tasks 18 and 19 are the managing session's.

| ID | Title | Builder | Wave | Depends on |
|---|---|---|---|---|
| 0 | M2 skeleton: targets, folders, Makefile | S | A | |
| 1 | Run messages and terminal frames, Swift, with fixtures | B | A | |
| 3 | Share boundary by identity (A8) | B | A | |
| 6 | VM share device and run network | B | A | |
| 16 | Shim installer and `aviary shims` | S | A | |
| 2 | Storage: run and project queries, run folders, run states | S | B | 0 |
| 4 | Terminal filter | B | B | 0 |
| 5 | Project root and project creation | S | B | 0 |
| 7 | XPC: run methods, connection, listener, signature policy | S | B | 0, 1 |
| 8 | Run messages and terminal frames, Go | S | B | 1 |
| 9 | Workspace engine | B | C | 2, 3, 5 |
| 10 | Host terminal channel and relay | B | C | 1, 7 |
| 11 | CLI terminal session | S | C | 1, 4 |
| 12 | Guest: share, user, agent process, terminal | B | C | 8 |
| 13 | Run coordinator | B | D | 2, 6, 9, 10 |
| 14 | `aviaryd serve` and the API | S | E | 7, 13 |
| 15 | CLI `run`, `ps`, `stop` | S | E | 7, 11, 14 |
| 17 | Integration scenarios, `m2-gate`, traceability | S | F | all above |
| 18 | Independent review of tasks 1, 3, 4, 6, 9, 10, 12, 13 | reviewer | F | 13 |
| 19 | Real boots, faults, the owner's test plan | manager | G | 17, 18 |

## 6. Tasks

Every task reads `docs/plans/builder-rules.md`, sections 1, 3 and 4 of this plan and the part of
`.build/m2-inventory.md` that names its files. Every acceptance list ends with `make lint` clean
for the task's files, no test that reads or writes the real `~/.aviary` or
`~/Library/Application Support/Aviary`, and no VM boot.

### Task 0. M2 skeleton

- Creates: targets AviaryWorkspace and AviaryRuns with a test target each, in `Package.swift` and `project.yml`; the folders of section 4 with one placeholder source and one test each; Makefile targets `m2-gate` (`m1-gate`, then the M2 fuzz and self-test steps, empty for now) and `m2-integration` (`M2_SCENARIOS :=` empty for now, same guards as `m1-integration`).
- Owns: `Package.swift`, `project.yml`, `Makefile`, the placeholders.
- Acceptance: `make build && make test-swift` pass; `make m2-gate` runs `m1-gate`.

### Task 1. Run messages and terminal frames, Swift, with fixtures

- Goal: section 3, hardened as spec 7.7 asks (strict schema, every field required, unknown fields and types refused, limits).
- Read: spec 14.3 L6160-6217, 14.5 L6275-6300; amendments A1, B1; `ControlMessage.swift`, `Frame.swift` and their tests as the inventory lists them.
- Changes: `shared/AviaryKit/Sources/AviaryKit/Guest/ControlMessage.swift` (the new messages; the M1 refusal of them is removed for exactly these), `Guest/GuestPorts.swift` comments; new `Terminal/TerminalFrame.swift` (typed encode and decode of the six frames, direction checks); fixtures in `tests/fixtures/vsock/` (the placeholder run-VM fixtures are replaced by real ones; `flushed`, `collectState`, `sensorState` stay refusals; add cases for each new message: valid, missing field, unknown field, over each limit, and for each frame: valid, wrong length, wrong direction); the Swift tests that pinned the old refusals.
- Acceptance: `swift test --filter AviaryKitTests`; every fixture decodes and encodes to the same bytes; the fuzz test of M1 still passes with the new types. The Go tests may fail on the new fixtures until task 8; say so in the report.

### Task 2. Storage: run and project queries, run folders, run states

- Read: spec 13.10 L5769-5830, 9.2 L3745-3790; rulings R10, R12; `Storage/` as the inventory lists it.
- Creates in `daemon/aviaryd/Storage/`: `RunQueries.swift` (insert a run; update state with the allowed transitions of R12 and a refusal of any other; set vm, exit code, end time, image id, version and digest; list active; list by page; runs left Queued, Starting or Running), `ProjectQueries.swift` (insert, find by id, find by path, touch `lastRunAt`); in `DataFolder.swift` the accessors `runs`, `runFolder(_)`, `baseline`, `staging`, `workspace` of a run and `shareFolder`, `shareWorkspace` of a VM, and `runs` in the folder list.
- Acceptance: `swift test --filter AviaryStorageTests`: each allowed transition, each refused one, a run round trip with every column, the recovery query.

### Task 3. Share boundary by identity (A8)

- Read: spec 9.13 L4085-4128, MC-3; amendment A8; `PathChecks.swift:35-190`; FS-5, FS-9, FS-11, FS-12 (L6961-7056).
- Creates in `daemon/aviaryd/Workspace/`: `ShareRoot.swift`: `ShareRoot.open(path:forbidden:)` opens the folder once with `O_DIRECTORY | O_NOFOLLOW` on its last component after resolving the parents, records device and inode, and refuses with `.shareRefused` and the rule broken when: the root, or any ancestor, is a forbidden folder by device and inode (the home folder, `~/.aviary`, the data folder, `/`, `/Volumes`, a volume root, the system folders of 9.13); a scan below the root that follows no link finds a forbidden identity or a mount point (R9); `verify()` checks again by descriptor just before the share is made and refuses when the path no longer leads to the same device and inode (FS-12). The scan has a limit of 200,000 entries and says so when it stops.
- Acceptance: tests in a temporary folder tree: each refusal of FS-11 with its rule, a symbolic link to the home folder, `~/.aviary` reached through a link inside the project (the A8 case), a swap of the root for a link between `open` and `verify`, a project inside the data folder, a workspace inside the data folder allowed. No test uses the real home: home and data folder are parameters.

### Task 4. Terminal filter

- Read: spec 7.7 L2936-2946; amendment B10; S-7 (L7437).
- Creates: `shared/AviaryKit/Sources/AviaryKit/Terminal/TerminalFilter.swift`: a streaming state machine; passes printable text, C0 controls, CSI except `CSI 20 t`, `CSI 21 t` and the other report requests B10 lists; drops OSC except titles (0, 1, 2; cleaned to 256 printable characters) and OSC 8 with `http` or `https` targets; drops DCS, APC, PM, SOS; holds back at most 4 KiB of an unfinished sequence and then drops it; the same output for any split of the input into chunks.
- Acceptance: `swift test --filter TerminalFilterTests`: a table of sequences with the expected output; OSC 52, 1337, 7, 133, 633 dropped; both string terminators (BEL and ST); a property test with 20,000 seeded inputs: any chunking gives the same output, the output never holds a dropped introducer, memory held is at most 4 KiB.

### Task 5. Project root and project creation

- Read: spec 3.2 L648-658, 9.3 step 1 L3791-3795; R8; `ConfigRoot.swift`, `ProjectLookup.swift`, `ConfigStore.swift`.
- Creates in `daemon/aviaryd/Workspace/`: `ProjectRoot.swift` (walk up to the nearest folder that holds `.git`, else the folder itself; never runs git), `ProjectCreation.swift` (the id of R8; writes `projects/<id>/config.yaml` with identity and path only, through the M0 writer, under an injected configuration root; inserts the `projects` row with volume and file id; finds an existing project by path first).
- Acceptance: tests under a temporary root: the id rule with odd names, collisions, a second call returns the same project, the written file validates with the M0 loader.

### Task 6. VM share device and run network

- Read: spec 8.2 share row, 9.13, MC-2, MC-5; R6; `LinuxConfig.swift:30-200,360-380`, `ConfigInspection.swift:200-270`, `VMManager.swift:27-81,680-810`, `BuildNetwork.swift`; `spikes/s2-filedoor/launcher/main.swift:195-215`.
- Changes in `daemon/aviaryd/VM/`: a run VM may have one more file system device, tag `share`, a `VZSingleDirectoryShare`, read-write, over the folder in `VMStartRequest.share` (a new field, a type that only task 3's verified root can make; until task 9 lands, a protocol in AviaryVM that `ShareRoot` will adopt); `ConfigInspection` expects exactly the devices the request names and refuses any other tag, a read-only flag mismatch, or a share on a build VM; the manager makes `vms/<vm-id>/share/` before start and removes it with the VM folder; in a Debug build a run VM attaches to `av-netstack` as a build VM does, in a Release build it stays drained.
- Acceptance: `swift test --filter AviaryVMTests`: a run configuration with the share passes inspection; a build VM with one is refused (MC-2); a second share, another tag, a read-only share are refused; the `config-validate` scenario and `tests/security/release-network.sh` still pass.

### Task 7. XPC: run methods, connection, listener, signature policy

- Read: spec 14.1 L5973-6072; R3, R4, R5; `XPC/` in AviaryKit and its test.
- Changes in `shared/AviaryKit/Sources/AviaryKit/XPC/`: the methods `startRun` (reply carries the envelope and a `FileHandle`), `stopRun`, `listRuns`, `getRun`, `runProgress` (a client-exported sink for Queued progress lines) on the protocol; `StartRunRequest` (agent, project root, working folder, terminal size, the variables of B1, arguments, which of stdin, stdout, stderr are terminals, the run-level overrides of spec 14.1 L6029-6032), `StartRunReply` (run id, banner, warnings), `RunSummary`; `DaemonConnection` (async client over `NSXPCConnection`, by Mach service name or by endpoint, with the interruption and invalidation handlers mapped to `AviaryError`), `DaemonListener` (Mach service or anonymous), `ServiceName` (R3), `PeerPolicy` (R4).
- Acceptance: `swift test --filter XPC`: a round trip of every method through an anonymous listener in one process, a `FileHandle` that carries bytes both ways, protocol mismatch gives the "Restart Aviary" error, an invalidated connection gives `.internal` with the reason, the Release requirement string for a given team identifier, the refusal with an empty one, the Debug service name for a root.

### Task 8. Run messages and terminal frames, Go

- Read: task 1's fixtures and `ControlMessage.swift`; `guest/linux/internal/proto/`.
- Changes: `guest/linux/internal/proto/control.go`, new `terminal.go`, their tests; the fuzz targets cover the new types.
- Acceptance: `go test ./internal/proto/...` in `guest/linux` with every fixture; `make m1-fuzz` passes.

### Task 9. Workspace engine

- Read: spec 9.2 to 9.4 L3745-3829, 9.11 L3996-4010; R10, R11; amendments A5, B13; tasks 2, 3, 5 as built.
- Creates in `daemon/aviaryd/Workspace/`: `CloneWalk.swift` (R10; descriptor-relative calls, no link followed, regular files cloned, links recreated as links, folders made, anything else skipped and counted; skips the VM-local names at any depth; limits of 200,000 files; reports counts and bytes), `Exclusions.swift` (the built-in patterns of 9.11 plus `run.security.exclude`; the auth-token test for `.npmrc`, `.pypirc`, `.yarnrc.yml`; returns the excluded list for the run record), `GitCleanup.swift` (R11), `WorkspaceBuilder.swift` (baseline, staging, exclusions, cleanup, rename into the share folder of a verified `ShareRoot`; `finish` moves the workspace to the run folder after the VM stops).
- Acceptance: tests on temporary trees: the project's hashes are unchanged after a build; no excluded file and no `node_modules` in the workspace; a link to `~/.ssh` stays a link; git configuration cases (each removed key, `includeIf`, a URL with a password, a nested `config` under `.git/modules`, hooks emptied, `.git` as a file); a failure halfway leaves no folder in the share.

### Task 10. Host terminal channel and relay

- Read: spec 14.3 L6181-6193, 7.7 vsock row L2893-2896; R5; `GuestChannels.swift:399-420,680-700`; task 1's frames.
- Changes in `daemon/aviaryd/Telemetry/`: `GuestChannels` opens port 1021 for a run VM only, decodes terminal frames with the direction check, applies the per-run rate limit; new `TerminalRelay.swift`: owns the client's socket, forwards frames both ways, turns the client's close into a callback, never blocks the guest on a slow client beyond a 4 MiB buffer (then the run fails with the reason), delivers `exit` before closing.
- Acceptance: `swift test --filter AviaryTelemetryTests` with the fake guest: data both ways in order; resize, signal, end of input reach the guest; a frame in the wrong direction or of an unknown type from the guest ends the channel with an error; a build VM never opens 1021; the buffer limit.

### Task 11. CLI terminal session

- Read: spec 14.2 L6081-6086; B1; R14, R15; tasks 1 and 4 as built.
- Creates in `cli/aviary/Run/`: `TerminalSession.swift`: given the daemon's `FileHandle` and the three standard descriptors: raw mode when stdin is a terminal, restored on exit and on SIGINT, SIGTERM, SIGHUP; SIGWINCH sends resize; in pipe mode no raw mode, end of input sent on EOF, stdout and stderr kept apart; signals forwarded as frames; the filter applied to output that goes to a terminal; the exit status of R15.
- Acceptance: `swift test --filter AviaryCLITests` with a pty pair and a fake daemon end: raw mode set and restored (also after a simulated SIGTERM), a resize frame after a window change, bytes with an OSC 52 filtered on a terminal and passed to a pipe, exit code and `128 + signal` mapping, EOF in pipe mode.

### Task 12. Guest: share, user, agent process, terminal

- Read: spec 14.5 L6275-6300, 9.4 L3809-3829, 12.3 L5030-5048; section 2 of this plan; task 8 as built; `guest/linux/internal/agent/`.
- Creates `guest/linux/internal/run/`: on `configureRun`: mount `share` at `/mnt/share` with virtiofs, bind `/mnt/share/workspace` onto `mountPath` (made first, parents root-owned), bind empty folders from `/var/lib/aviary/local/` over each VM-local folder that exists up to three levels deep and at the root; write `homeFiles` into the user's home with the given modes, owned by the user, refusing `..`, absolute paths and links; answer `ready`. On `startAgent`: start `argv` in `workingFolder` as the user (`setgid`, `initgroups`, `setuid`, a new session), on a pty for the ends that are terminals and pipes for the others, with the environment given plus `HOME`, `USER`, `LOGNAME`, `SHELL`, `PATH`; relay port 1021 (section 3); apply resize and signals to the foreground process group; on exit send the `exit` frame after the last output, then `agentExited`. `signal` on the control channel signals the agent's process group. Wire it in `internal/agent` and `cmd/aviary-guest`; a build VM refuses the run messages and a run VM refuses the build messages.
- Acceptance: `go test ./...` in `guest/linux` (logic behind interfaces, with fakes for mount and exec; the Linux-only parts build with `GOOS=linux GOARCH=arm64 go vet ./...`); cases: path checks for `homeFiles`, VM-local discovery depth, frame order at exit, a second `configureRun` refused.

### Task 13. Run coordinator

- Read: spec 3.3 L659-705, 3.4 L706-730, 8.8 L3517-3557, 6.4 L2536-2560; R6, R10, R12, R13; tasks 2, 6, 9, 10 as built; `ImageStore.swift:150-230`, `VMManager.swift:680-990`.
- Creates in `daemon/aviaryd/Runs/`: `RunCoordinator` (an actor): resolve the project (task 5) and the effective configuration with the run-level overrides, frozen and stored with its origins and hash (CF-12); choose the image (R13); insert the run; check free disk (ADR 0007); open and verify the share root; build the workspace; start the VM with the share; wait for hello (60 s, B18: report, do not end the run on a timeout alone while the VM is running and the user waits; fail on VM stop); send `configureRun` and `startAgent`; record image id, version and digest (MC-13); relay the terminal; on `exit`: record the code, power off, wait 10 s, stop, move the workspace, delete the VM folder, end the run. `stop(run)`: `signal TERM`, 10 s, then the same end, state Interrupted. Client closed: as Stop. `recover()`: R12. `banner(for:)`: the Strict and open-network lines of spec 3.3 step 7 from the effective configuration, plus "dependency folders start empty each run" (B13) and the git note of R11. `resultLine(for:)`: "finished in <time> · changes kept in <folder>" for the preview (the review wording is M4).
- Acceptance: `swift test --filter AviaryRunsTests` with fakes for the VM manager, the channels and the image store: the full order of calls on success; each failure point leaves no VM folder, no share folder and a Failed run with its reason; Stop and client-close end Interrupted with the workspace kept; the frozen configuration does not change when the project file changes during the run (CF-11); recovery.

### Task 14. `aviaryd serve` and the API

- Read: R3, R4; tasks 7 and 13 as built; `ForegroundCommands.swift:440-1030`.
- Creates in `daemon/aviaryd/Daemon/Service/`: the `serve` command (data folder lock, recovery, listener by R3, clean stop on SIGTERM: active runs are stopped as Interrupted first), `DaemonAPI.swift` implementing the protocol over `RunCoordinator`, sharing the wiring of `LiveForegroundServices`.
- Acceptance: `swift test --filter AviarydTests`: `serve` with an anonymous listener and fakes answers `hello`, `startRun` to exit, `listRuns`, `stopRun`; a second `serve` on one root exits 75.

### Task 15. CLI `run`, `ps`, `stop`

- Read: spec 3.3 L659-705, 14.2 L6074-6115; R2, R13, R15; tasks 7, 11, 14.
- Creates in `cli/aviary/Run/`: `RunCommand` (flags of 14.2 with R2's refusals; sends root, folder, size, variables, arguments; prints warnings and the banner on stderr unless `--no-banner`; runs the session; prints the result line; exits by R15), `PsCommand`, `StopCommand`, `DaemonLauncher` (connect; when it fails, in a Release build open the app and retry for 10 s, in a Debug build with `AVIARY_ROOT` only retry; then exit 75 with the reason).
- Acceptance: `swift test --filter AviaryCLITests` against an in-process fake daemon: argument parsing, each refusal, the banner on stderr and not on stdout, exit statuses, 75 when no daemon answers within the (injected) time.

### Task 16. Shim installer and `aviary shims`

- Read: spec 3.1 step 3 L620-627, 12.8 L5107-5117; amendments B8, B19; R16.
- Creates in `cli/aviary/Shims/`: `ShimInstaller` (home folder and the CLI's absolute path are parameters): writes `<home>/.aviary/bin/claude` and `aviary` as two-line scripts; edits only between `# >>> aviary >>>` and `# <<< aviary <<<` at the end of `.zshrc`; for bash `.bash_profile` (made to source `.bashrc` when absent) and for fish the end of `config.fish` (B8); `plan()` returns the exact lines before anything is written; `check()` runs the given shell as a login shell with `command -v claude` and reports installed, shadowed (with the path that wins) or missing; `remove()` deletes the block and the scripts. `aviary shims install|check|remove [--shell]`, printing the plan and asking for `--yes` to write.
- Acceptance: tests in a temporary home: idempotent install, a block already present is replaced not doubled, file content outside the markers is byte-identical, each shell's file, remove restores the original bytes, a shadowed shim detected with a fake shell script.

### Task 17. Integration scenarios, `m2-gate`, traceability

- Read: spec 16.3 L6677-6695, 17.3 L6961-7056; R17; `tests/integration/runner/Scenario.swift`, `Harness.swift`; tasks 14 and 15.
- Creates in `tests/integration/runner/`: a pty driver (spawns the built `aviary` with a pty or pipes, `AVIARY_ROOT` set), service registration by R3 with guaranteed removal, and the scenarios: `run-version` (the real definition: `claude --version` prints the pinned version, exit 0, cold start time recorded against the 15 s budget), `run-shell` (commands, exit code 7 passes through, Ctrl-C reaches a `sleep`, death by signal gives 143), `run-resize` (`stty size` before and after a resize), `run-pipe` (a JSON line through stdin and stdout byte for byte, stderr apart, no carriage return), `run-workspace` (the agent edits, adds and deletes files: the project's hashes are unchanged, FS-2; the changes are in the output folder; an excluded `.env` and `node_modules` never appear in the guest, FS-16), `run-boundary` (FS-1, FS-5, FS-6, FS-7, FS-10 as `agent`, FS-12), `run-stop` (`aviary stop` ends the run Interrupted, the VM folder is gone), `run-filter` (the agent prints OSC 52: none reaches the pty, S-7). `M2_SCENARIOS` in the Makefile; self-test cases for the new guards; `docs/traceability.md` rows for FS-1 to FS-17 (with the step where each first runs), S-7, CF-11, CF-12, MC-2, MC-13, GI-8; `m2-gate` gains the filter property test and the fuzz targets.
- Acceptance: `make m2-gate`; `aviary-integration --list` shows the scenarios; `--dry-run all`. No scenario is run by the builder.

### Task 18. Independent review

One reviewer with no part in the building reads the diffs of tasks 1, 3, 4, 6, 9, 10, 12 and 13
against this plan and the specification sections they name, and reports findings with
`path:line`, each as a concrete input and the wrong result. The managing session fixes or sends
back each one before the commit of that wave.

### Task 19. Real boots

The managing session rebuilds the base image (the guest changed), runs `make m2-integration`
with `AVIARY_ALLOW_VM=1`, fixes each fault with a test, and writes section 4 of
`docs/owner-test-plan.md`: the manual steps with the shim in a real terminal, including a
full-screen program and Claude Code's paste and focus handling (B10), which no script checks.

## 7. Approval points

| Point | Tasks | Downloads | VM boots | Disk |
|---|---|---|---|---|
| B5 | 19 | The Ubuntu image again if the cache is gone (592 MB); the base build's downloads as in M1's B2 (apt, Node.js, Claude Code) | 1 base build, about 20 run boots | at least 13 GB free |

Covered by the standing go-ahead: the same downloads M1's B1 and B2 name.

## 8. Not in M2a

Direct mount and FS-3, FS-4, FS-13 to FS-15; root and declared users, FS-8 and the root half of
FS-10; attach and fan-out; `terminal.cast`; pause, resume and the sleep rule; folder access
(B9); saved agent state; `previewRun`; the app's live Runs list (M6); credentials (R7); the
network policy (M3); the review wording and change sets (M4).

## 9. Risks

- The owner and mode of shared files as the guest sees them decide whether `agent` can write the workspace. Spike 2 answers it; a wrong answer changes task 12 and perhaps the base image.
- `launchctl bootstrap` of a Debug service from a test runner has not been tried on this Mac. If it fails, the runner hosts the daemon and passes an anonymous endpoint through a Mach bootstrap of its own, or task 17 reports and the ruling R3 changes.
- A pty, a session and a foreground process group set up by a Go program after a user switch is fiddly; faults will show only at the real boots.
- Claude Code's first-run prompts (spec 12.3) are verified only with a real account, after M2a.
