# Next version plan (0.2.0): show, do not manage; ask for access; sync files

Owner's request, 11 December 2026. Status: plan only, nothing built.

This plan is written so that a smaller model can build it task by task. Every task names its
package, its files, what to change, its tests and the command that proves it.

## 0. How to use this plan

### 0.1 For the managing session

- Read `.claude/rules/project.md`, `docs/plans/builder-rules.md` and `docs/maps/README.md` first.
- Build the stages in the order of section 12. Inside a stage, build the tasks in number order:
  a later task relies on the earlier ones compiling.
- One builder per task. Give the builder the task block, section 0.2 and section 0.3, nothing
  else. Tasks marked **boundary** go to the `builder-boundary` agent and get an independent
  review before their commit.
- After each task run the task's "Prove" commands yourself. Commit and push each finished,
  proven task. One full gate (`make test`, `make lint`, `make test-xcode`) at the end of each
  stage.
- A task that changes the XPC surface raises `ProtocolVersion.current` by one
  (`shared/AviaryKit/Sources/AviaryKit/XPC/ProtocolVersion.swift`, now 37). A task that changes
  a guest frame raises the guest protocol by one
  (`shared/AviaryKit/Sources/AviaryKit/Guest/ControlMessage.swift`, now 8, and the same number
  in `guest/linux/internal/proto`). `docs/maps/aviarykit.md` lists the steps.
- Each stage ends with: its amendment in `docs/v1-amendments.md` (next free number is C82),
  the new steps in `docs/owner-test-plan.md`, and a line in `docs/HANDOVER.md`.
- Screens: before an installer, run the app and show the owner a picture of every changed
  screen. Build the installer only after his OK.
- Stop and ask only for what section 13 lists.

### 0.2 Rules for every builder

- Touch only the files your task lists. If the build needs another file, stop and report it.
- No test and no trial run may read or change the real `~/.aviary` or
  `~/Library/Application Support/Aviary`.
- Use the Aviary names. English only. No em dashes. No mention of tools or co-authors.
- Do not commit or push. Do not start a VM. No network, no `sudo`, no `docker`.
- When a task says "find with", run that search first; the line numbers in this plan are from
  commit `8324f0e` and move as the stage goes on.
- When you delete a type, delete its tests in the same task, and run the search the task gives
  to prove no reference is left.
- Reply in at most 15 lines: files changed, each "Prove" command with pass or fail, what you
  could not do.

### 0.3 Commands

| Purpose | Command, from the repository root |
| --- | --- |
| Build all Swift | `swift build 2>&1 \| tail -40` |
| One Swift test target | `swift test --filter <TargetOrSuite> 2>&1 \| tail -40` |
| App core tests | `swift test --filter AviaryAppCoreTests 2>&1 \| tail -40` |
| App view tests (Xcode target) | `xcodebuild -project Aviary.xcodeproj -scheme Aviary -configuration Debug -derivedDataPath .build/xcode CODE_SIGN_IDENTITY=- -skipPackagePluginValidation -destination platform=macOS test -only-testing:AviaryAppTests/<Suite> 2>&1 \| tail -40`, then `git checkout -- Package.resolved` |
| Go, gateway | `cd gateway && GOTOOLCHAIN=local /opt/homebrew/bin/go test ./internal/<pkg>/... 2>&1 \| tail -40` |
| Go, guest | `cd guest/linux && GOTOOLCHAIN=local /opt/homebrew/bin/go test ./internal/<pkg>/... 2>&1 \| tail -40` |
| Format Swift | `swift format -i <files>` |
| Lint | `make lint` |
| CLI reference | `make cli-reference` after a CLI change, `make cli-reference-check` to prove |
| Schemas | `make schemas-write` after a wire or config change, `make schemas` to prove |

`ls` is aliased on this Mac: use `/bin/ls`. In `zsh`, `grep --include=*.swift` fails: quote the
glob, `--include="*.swift"`.

Short names used below: `d:` is `daemon/aviaryd/`, `k:` is
`shared/AviaryKit/Sources/AviaryKit/`, `kt:` is `shared/AviaryKit/Tests/AviaryKitTests/`,
`a:` is `apps/Aviary/`, `c:` is `cli/aviary/`, `gw:` is `gateway/internal/`, `g:` is
`guest/linux/internal/`.

## 1. The change of direction

Aviary stops managing the agent's model, effort and context. Its job is:

- to show what the agent does: context, memory, network, changes;
- to tell the agent exactly where it lives and what it may do;
- to let the agent ask for access, and let the person answer in one dialog;
- to keep the Mac's files and the VM's files in step.

New as well: the timeline opens in the Duration view, a block list beside the allow list, a
browser for the agent, and sign-in with a ChatGPT subscription for Codex.

## 2. Decisions this plan takes

The owner asked for a plan that can be built without him. These are the choices the plan
makes. He can change any of them before the stage starts.

| No. | Decision | Why |
| --- | --- | --- |
| D1 | The timeline's default view is Duration. | Owner's words. |
| D2 | Model Auto, the effort control, the context size, the warn and act marks, the advisor and the Compact now and Clear buttons are removed. | Owner's words: show, do not manage. |
| D3 | `run.agent.model` and `run.agent.effort` stay as plain start options (configuration file and CLI flag). The value `auto` is no longer known. Empty means the agent's own default. There is no control for them in the app and no change during a run. | The person can still pin a model for a project; Aviary decides nothing. |
| D4 | The memory pages, the memory links and the memory proposals stay as they are. | They show and move the person's own files; they do not manage the agent. |
| D5 | An access request does not hold a network request open. A refused name raises the dialog by itself; the agent's request fails as today and the agent retries. The agent can also ask in words with `aviary-request`, which waits for the answer. | In allow-list mode a refused name fails at the DNS gate (`gw:dnsgate`), before any request exists to hold. No change to the proxy's request path. |
| D6 | "Allow once" is a rule that lasts 10 minutes. "Allow for this session" is a rule of the run. "Deny" refuses the host for the rest of the run without asking again. A fourth button, "Always for this project", writes the project setting. | "Once" needs a length because nothing is held; 10 minutes covers an install. |
| D7 | The default network mode of a new project stays the allow list, now with the dialog. "Open, with a block list" is a choice per project. | The dialog removes the pain of the closed network without opening it. |
| D8 | Files: sync into the copy (stage E) is built now. The live folder (direct mount, `coming-features-plan.md` section 2) follows in the version after. | Sync solves the stated problem and keeps review, apply and undo. |
| D9 | The agent browser is the last stage and may move to the version after (0.3.0). | It is the largest part and needs its own spike. |
| D10 | The version number is 0.2.0, because features are removed. | Versions rule of 7 December. |

## 3. What the code holds today

| Topic | Today | Where |
| --- | --- | --- |
| Timeline view | Default is Turns | `a:Core/Sources/RunTraceModel.swift:23` |
| Model Auto | Rules pick the model; a local model may rank | `d:Daemon/Service/ModelRules.swift`, `LocalModelRanker.swift`, `AdviceRanker.swift`; `d:Runs/RunCoordinator.swift` (`resolveAutoModel`, line 2184) |
| Context management | Marks, compact or pause, advisor, ledger, context commands | `d:Runs/ActMark.swift`, `ContextApply.swift`; `d:Daemon/Service/LiveAdvice.swift`, `LiveContextApply.swift`; `d:Telemetry/AdviceLedger.swift`; `k:Models/ContextAdvice.swift`, `AdviceRanking.swift`; `k:XPC/AdviceTypes.swift`, `ContextCommandTypes.swift` |
| Agent guide | Three parts, Claude Code only | `d:Runs/AgentGuide.swift`, written by `d:Runs/ManagedRunSettings.swift` to `/etc/claude-code/CLAUDE.md` |
| Network policy | Modes `allowlist`, `open`, `blocked`, `agent-mcp`; deny list is checked before the open mode allows | `gw:policy/policy.go` (`Decide`, line 315) |
| A refused name | DNS gate answers NXDOMAIN and records a connection with protocol `dns`, status refused, the name and a reason | `gw:dnsgate/dnsgate.go`, `gw:netstack/gateway.go` (`recordDNS`, line 400) |
| A refused request | 403 with a text | `gw:proxy/exchange.go` (`handle`, line 80) |
| Live rules | `allow-rule`, `remove-rule`, `set-mode` on the control channel | `gw:wire/message.go`, `gw:proxy/proxy.go` (`controlLoop`); XPC `allowRule`, `removeRule`, `setNetworkMode` |
| Records from the gateway | Stored by the record sink | `d:Gateway/RecordSink.swift` (`receive`, line 320) |
| Guest to host, small reports | A hook sends a datagram to a socket; the guest agent checks it and sends a control frame | `g:hook/reportmode.go`, `g:run/modereport.go`, frame `permissionMode` in `g:proto/control.go` |
| App and daemon | The app asks; the daemon never calls the app (only `runProgress` during a start) | `k:XPC/AviaryDaemonProtocol.swift` |
| Project files | Baseline copy, then the workspace in the VM's share. A change on the Mac gives a notice at most once a minute and is not brought in | `d:Workspace/WorkspaceBuilder.swift`, `d:Changes/MacCopy/MacCopyWatcher.swift`, `MacCopyCompare.swift`, `d:Runs/LiveRunParts.swift` (`LiveMacCopyWatchers`, line 484) |
| Further folders | Copied once into `share/volumes/<n>`, read-only in the VM | `d:Workspace/VolumeBuilder.swift` |
| Safe file writes | Descriptor-based, no link followed | `d:Changes/SafeFS/` |
| Codex | API key only, slot `openai`, host `api.openai.com` | `a:Resources/agents/codex.json` |
| Sign-in kinds | `paste`, `hostCommand`, `hostKeychain` | `d:Images/AgentDefinitionSignIn.swift`, `d:Runs/RunHostKeychain.swift`, `RunCredentialRefresh.swift` |

## 4. Stage T: the timeline opens in Duration (1 task)

### T1. Default view Duration

- Package: app core.
- Files: `a:Core/Sources/RunTraceModel.swift`, `a:Core/Tests/TraceViewTests.swift`.
- Do: line 23, `public static let defaultMode: TraceViewMode = .turns` becomes `.duration`.
  In the test (line 37) expect `.duration`. Change the doc comment above line 23 to match.
- Do not change the order of the cases of `TraceViewMode` or the picker.
- Prove: `swift test --filter TraceViewTests`.
- Screen to show the owner: the Timeline tab of a run, freshly opened.

## 5. Stage A: stop managing, keep showing (9 tasks)

Order matters: first the callers go (app, CLI), then the XPC surface, then the daemon, then
the Kit types. After every task `swift build` must pass.

What stays, in every task of this stage:

- The context chart, the meter and the token bar with turn colours and cost.
- The model and effort a turn really used, read from the traffic.
- The context files, the MCP list, the memory pages, the subagents list.
- The permission mode control (`setAgentPermissions`) and the sign-in ways.
- The event kind `advisor` stays readable, so old runs still show their trace.

### A1. App core: remove the Auto, effort, context size and advice models

- Package: app core (`a:Core`).
- Delete: `a:Core/Sources/ModelAutoPickNote.swift`, `ContextAdviceModel.swift`,
  `ContextAdviceApplied.swift`, `ContextCommands.swift`, `ContextSettings.swift`, and the tests
  `a:Core/Tests/ModelAutoPickNoteTests.swift`, `ContextAdviceModelTests.swift`,
  `ContextAdviceRankUndoTests.swift`, `ContextStage2Tests.swift`.
- Edit `a:Core/Sources/SessionSettings.swift` and `RunSettingsModel.swift`: remove every
  member that names `autoModel`, `autoProvider`, `autoContext`, `autoMemory`, `agentEffort`,
  `agentModel` as a control, `contextSize`, `contextWarnAt`, `contextActAt`, `contextAtAct`.
  Keep the network mode, the permission mode and the list editors.
- Edit `a:Core/Sources/ContextSeries.swift`: keep the series and the window size read from the
  traffic; remove the warn and act mark lines and anything read from a setting.
- Edit `a:Core/Sources/DaemonClient.swift`: remove the methods that call `reportAdviceStep`,
  `adviceRecords`, `rankAdvice`, `undoAdvice`, `typeContextCommand`, `setAgentModel`.
- Find with: `grep -rnE "autoModel|autoProvider|autoContext|autoMemory|agentEffort|contextSize|contextWarnAt|contextActAt|contextAtAct|Advice|ContextCommand|ModelAutoPick" apps/Aviary/Core --include="*.swift"`.
  After the task this search finds only the token-use and event-display code (names with
  `Advisor` that read old events may stay).
- Prove: `swift build`, `swift test --filter AviaryAppCoreTests`.

### A2. App views: the session panel, the Context tab, Settings

- Package: app (Xcode target).
- Files: `a:Features/Runs/SessionSettingsView.swift`, `RunSessionPanel.swift`,
  `RunContextTab.swift`, `RunTracePage.swift`, `a:DesignSystem/Components/SessionPanel.swift`,
  `a:Features/Settings/SettingsPage.swift`, `a:Features/Context/ContextPage.swift`; tests
  `a:Tests/AviaryAppTests/SessionModelPickerRenderTests.swift` (delete),
  `RunContextTabRenderTests.swift` (edit).
- Do, session panel: remove the model ladder, the effort ladder, the context size ladder and
  the Auto notes. In their place show one read-only block "Environment":
  - VM: the image name and the guest OS.
  - Project folder: the path, and "copy, with review".
  - Network: the mode name.
  - Model: "last used: <model>" and "effort: <effort>" from the newest turn, or "not yet
    known". Both read-only.
  Keep the token bar, the cost, the permission mode control and the subagents list.
- Do, Context tab: remove the advice cards, the Compact now and Clear buttons, the marks on the
  chart. Keep the chart, the meter, the files and the MCP list.
- Do, Settings: remove the "Context" section and every Auto row. Keep the rest.
- Prove: the Xcode command of section 0.3 with `-only-testing:AviaryAppTests`, then look at
  the renders in `.build/render/` for the session panel and the Context tab.
- Screens to show the owner: session panel, Context tab, Settings.

### A3. CLI: remove the advice view and the removed flags

- Package: CLI.
- Delete: `c:Run/ContextAdviceView.swift`; tests
  `c:Tests/AviaryCLITests/ContextAdviceCommandTests.swift`, `ContextCommandCLITests.swift`,
  `ContextOrderUndoTests.swift`.
- Edit: `c:Run/ContextUseCommand.swift`, `ContextReading.swift`, `ContextExport.swift` (keep
  the use figures and the export of them; remove advice, compact, clear, undo and rank),
  `c:Run/RunCommand.swift` (remove the flags for the context size, the marks and Auto; keep
  `--model` and `--effort` as plain values and refuse `auto` with "auto is no longer a model;
  leave the flag out to use the agent's default"), `c:Run/SettingsCommand.swift` if it names a
  removed key, `c:Tests/AviaryCLITests/FakeDaemonContextStubs.swift` and `FakeDaemon.swift`
  (remove the stubs of the removed calls).
- Then: `make cli-reference`.
- Prove: `swift build`, `swift test --filter AviaryCLITests`, `make cli-reference-check`.

### A4. XPC surface: remove six calls

- Package: Kit, then the daemon's API file.
- Files: `k:XPC/AviaryDaemonProtocol.swift`, `k:XPC/DaemonConnection.swift`,
  `k:XPC/ProtocolVersion.swift`, `d:Daemon/Service/DaemonAPI.swift`,
  `d:Daemon/Service/ServeTypes.swift`; tests `kt:XPCContextCommandTests.swift` (delete),
  `kt:XPCRunTests.swift` and `d:Daemon/Tests/ServeTests.swift` (edit).
- Do: remove `reportAdviceStep` (line 408), `adviceRecords` (415), `typeContextCommand` (425),
  `rankAdvice` (460), `undoAdvice` (466) and `setAgentModel` (253) from the protocol, from
  `DaemonConnection` and from `DaemonAPI`. Raise `ProtocolVersion.current` to 38.
- Keep the request and reply types for now; task A7 deletes them.
- Prove: `swift build`, `swift test --filter AviaryKitTests`,
  `swift test --filter AviarydTests`.

### A5. Daemon run path: no Auto pick, no context apply, no act mark

- Package: daemon, Runs.
- Files: `d:Runs/RunCoordinator.swift`, `RunParts.swift`, `RunSession.swift`,
  `LiveRunParts.swift`; delete `d:Runs/ActMark.swift`, `ContextApply.swift`; delete tests
  `d:Runs/Tests/AviaryRunsTests/RunActMarkTests.swift`, `RunModelAutoTests.swift`,
  `RunContextApplyTests.swift`; edit `RunWorld.swift`.
- Do in `RunCoordinator.swift`:
  - Remove the members `contextApply` (line 74) and `modelPick` (line 78) and their protocols
    `RunContextApplying` and `RunModelPicking` (in `RunParts.swift`).
  - Lines 319 to 341: remove the call of `resolveAutoModel`, `autoAsked` and
    `ContextApply.choose`. The model is `config.agentModel` as configured; the effort is
    `config.agentEffort`. Line 408 becomes
    `launch.modelArguments(model: config.agentModel, effort: config.agentEffort)`.
  - Remove the context size from the launch (line 332 and the check at line 2154).
  - Remove `session.autoModel` (line 424) and the `advisor` event of the pick (line 466).
  - Remove `pauseAtActMark` (line 755) and the `atActMark` parameter of `pause` (line 759);
    `pause` records the plain standby event.
  - Remove `resolveAutoModel` (line 2184 to its end).
  - Line 2365: `AgentGuide.text(agentId:auto:)` loses `auto`; stage B rewrites the guide.
- Do in `RunParts.swift`: remove the event case `standbyAtActMark` (line 1032) and the
  context size, mark and Auto members of the run configuration.
- A start request that still carries `agentModel == "auto"` is treated as no model, with the
  banner line "Auto is no longer available; the agent uses its own default model."
- Prove: `swift build`, `swift test --filter AviaryRunsTests`.

### A6. Daemon services: remove the advisor, the ranker and the ledger

- Package: daemon, Daemon and Telemetry.
- Delete: `d:Daemon/Service/ModelRules.swift`, `LocalModelRanker.swift`, `AdviceRanker.swift`,
  `LiveAdvice.swift`, `LiveContextApply.swift`, `d:Telemetry/AdviceLedger.swift`; tests
  `d:Daemon/Tests/AdviceAPITests.swift`, `ActMarkLiveTests.swift`, `AdviceRankTests.swift`,
  `ContextApplyLiveTests.swift`, `ModelRulesTests.swift`, `LocalModelRankerRealTests.swift`,
  `d:Telemetry/Tests/AviaryTelemetryTests/AdviceLedgerTests.swift`,
  `AdviceApplyLedgerTests.swift`, `AdviceRankLedgerTests.swift`.
- Edit `d:Daemon/Service/LiveServeServices.swift`: remove the lines that build
  `AdviceLedger` (407), `ActMarkForgetting` (408, 440 and the type at 2136), `LiveContextApply`
  (447), `LiveModelPick` (450), `ActMark` (484) and `LiveAdvice` (625). The run clean-up that
  `ActMarkForgetting` wrapped is used directly.
- The old ledger files on disk are left alone; nothing reads them.
- Find with: `grep -rnE "ActMark|AdviceLedger|LiveAdvice|LiveContextApply|ModelRules|LocalModelRanker|AdviceRanker|LiveModelPick" daemon --include="*.swift"`: no result after the task.
- Prove: `swift build`, `swift test --filter AviarydTests`,
  `swift test --filter AviaryTelemetryTests`.

### A7. Kit: remove the types and the setting keys

- Package: Kit, and the daemon's settings file.
- Delete: `k:Models/ContextAdvice.swift`, `k:Models/AdviceRanking.swift`,
  `k:XPC/AdviceTypes.swift`, `k:XPC/ContextCommandTypes.swift`; tests
  `kt:ContextAdviceTests.swift`, `ContextActMarkTests.swift`, `AdviceRankingTests.swift`.
  Keep `kt:AdvisorEventTests.swift` only if the event type it tests stays; otherwise delete.
- Edit `k:XPC/SettingsTypes.swift` and `k:XPC/SettingKeyTable.swift`: remove the keys
  `run.context.size`, `run.context.warnAt`, `run.context.actAt`, `run.context.atAct`,
  `auto.context`, `auto.memory`, `auto.model`, `auto.provider`. Keep `run.agent.model` and
  `run.agent.effort`; remove `auto` from the values of `run.agent.model`.
- Add to `SettingKeyTable.swift` a list `retiredKeys` with the eight removed keys. Where the
  configuration is read (`d:Config`, find with `grep -rn "unknown key" daemon/aviaryd/Config`)
  a retired key is skipped and gives one notice: "<key> is no longer used and was ignored."
  A run never fails on a retired key.
- Edit `d:Daemon/Service/ProjectSettings.swift`, `k:XPC/RunTypes.swift`,
  `d:Images/AgentDefinitionContext.swift` (remove `sizeArgs`, `sizeRange`, `compactCommand`,
  `clearCommand`; keep `usage`, `windows`, the MCP and hook parts),
  `d:Images/AgentDefinition.swift`, and the agent definitions
  `a:Resources/agents/claude-code.json` and `codex.json` (remove the removed keys).
- New test in `d:Config/Tests`: a configuration with each retired key loads, gives the
  notice, and the effective configuration does not hold the key.
- Then: `make schemas-write`.
- Prove: `swift build`, `swift test --filter AviaryKitTests`,
  `swift test --filter AviaryConfigTests`, `make schemas`.

### A8. The guide loses its two management parts

- Package: daemon, Runs.
- Files: `d:Runs/AgentGuide.swift` and its test (find with
  `grep -rln AgentGuide daemon --include="*.swift"`).
- Do: remove `autoHabits` and `subagentChoice` and the `auto` parameter of `text`. Only the
  sandbox note stays; stage B replaces it.
- Prove: `swift test --filter AviaryRunsTests`.

### A9. Records and the gate of stage A

- Text only: `docs/v1-amendments.md` (C82: what was removed, why, and that it retires C50's
  `apply` level, C69, C74 to C78 and C81), `docs/trace-contract.md` (the `advisor` event is
  retired; old runs still show it), `docs/cli-reference.md` (made by the make target),
  `docs/maps/*` (remove the deleted files), `docs/plans/notices-plan.md` (strike the context
  and model fixes), `docs/owner-test-plan.md`, `docs/HANDOVER.md`.
- Gate: `make test`, `make lint`, `make test-xcode`.

## 6. Stage B: tell the agent where it lives (3 tasks)

### B1. The guide text, filled in per run

- Package: daemon, Runs.
- Files: `d:Runs/AgentGuide.swift`, new test `d:Runs/Tests/AviaryRunsTests/AgentGuideTests.swift`.
- Do: replace `text(agentId:)` by `text(_ facts: Facts) -> String`. `Facts` holds: the network
  mode, whether the workspace is a copy, the project path in the VM, the forwarded ports, the
  further folders (paths), and whether `aviary-request` is present (guest protocol 9 or more).
- The text, in this order, in plain words, at most 60 lines:
  1. "You run inside a Linux virtual machine that Aviary made for this run. It is yours:
     install anything you need, as root if needed. Nothing you install reaches the Mac."
  2. The project: "<path> is a copy of the person's project. The person reviews your changes
     before they reach the Mac. Files the person changes on the Mac appear here by
     themselves." (The last sentence only once stage E is in.)
  3. Further folders, one line each, "read-only".
  4. The network, by mode. Allow list: "Only allowed hosts answer. A name that does not
     resolve or a 403 from the proxy means the host is not allowed. It is a rule, not a
     fault." Open with a block list: "Most hosts answer; some are blocked." Blocked: "There
     is no network."
  5. "Do not try to get around a block: no other DNS server, no tunnel, no proxy, no change
     to the network setup. Ask instead."
  6. How to ask: "`aviary-request host <name> --reason \"<why>\"` asks the person. It prints
     `allowed` or `denied`. After `allowed`, try again. After `denied`, go on without it and
     say so." With the other kinds of stage C once they exist.
  7. "Secrets are held outside the VM. An API key you see here is a placeholder; that is
     expected."
- The quiet environment (`quietEnvironment`, line 21) stays.
- Tests: one per mode; a copy run names the copy; no line is longer than 120 characters; the
  text never says "shared with the Mac".
- Prove: `swift test --filter AgentGuideTests`.

### B2. Give the guide to every agent

- Package: daemon, Runs and Images.
- Files: `d:Runs/ManagedRunSettings.swift` (lines 283 to 341), `d:Runs/RunCoordinator.swift`
  (lines 2323 and 2365), `d:Images/AgentDefinition.swift`, `a:Resources/agents/codex.json`,
  `claude-code.json`, `docs/adding-an-agent.md`.
- Do: a new optional key `guidePath` in the agent definition: the absolute path in the VM
  where the guide is written, mode 0644, owner root. Claude Code:
  `/etc/claude-code/CLAUDE.md` (as today). Codex: `/etc/codex/AGENTS.md` is a guess; the
  managing session checks in a VM which global instructions file Codex reads (spike SB-1
  below) and writes the result here before the task starts. An agent without `guidePath`
  gets no guide. The check `agentId == AgentGuide.agentId` goes.
- Tests: the definition parser accepts and bounds `guidePath` (absolute, no `..`, at most 255
  bytes); the run's system files hold the guide at that path.
- Prove: `swift test --filter AviaryImagesTests`, `swift test --filter AviaryRunsTests`.

### SB-1. Spike (managing session, in a VM)

Start a Codex run, write a marker sentence into the candidate files (`~/.codex/AGENTS.md`,
`/etc/codex/AGENTS.md`), ask Codex to repeat its instructions, and record which file it
read in `docs/spikes/`. Needs a Codex sign-in; look in Vault first. If there is none, leave
Codex without a guide and record it in the owner's test plan.

### B3. Records

C83 in `docs/v1-amendments.md` (the guide is for every agent and is filled in per run; it
replaces the guide parts of C74), the owner's test plan, the maps.

## 7. Stage C: the agent asks, the person answers (9 tasks)

How it works:

1. A request is raised in one of two ways.
   - By itself: the gateway records a refused name (`dns`, status refused, reason "name
     refused by the host rules") or a refused request (reason "no rule matches"). The daemon
     turns the first such record per host into an access request.
   - In words: the agent runs `aviary-request` in the VM. It reaches the guest agent over a
     socket, the guest agent sends a frame to the daemon, and the command waits for the
     answer.
2. The daemon keeps the open requests of each run in memory and writes an event for each
   request and each answer.
3. The app and the CLI ask the daemon for open requests (the app every second while a run is
   active) and show the dialog. The answer goes back by a new XPC call.
4. The daemon acts on the answer with what exists: `allowRule`, `removeRule`, the project
   setting.

Types (Kit, used by every task):

```
AccessRequest { id: String (UUID), runId, kind: host|port|folder,
                target: String, port: Int?, reason: String?, source: gateway|agent,
                raisedAt: Int64 (microseconds) }
AccessAnswer: once | session | project | deny
```

Rules that every task of this stage keeps (they are the security of the feature):

- R-C1. For `source: gateway` the target is the name the gateway saw. For `source: agent`
  the target is checked like a host rule of the configuration; a name that fails the check
  is refused without a dialog.
- R-C2. The reason is the agent's text. It is cut to 500 bytes of valid UTF-8, control
  characters and line breaks become spaces, and the dialog shows it under the words "The
  agent says:". It never changes what is allowed.
- R-C3. Never askable, answered `denied` at once and never shown: a host that the deny list
  or a blocked country or address already refuses; the reserved name `mac.aviary.internal`;
  a folder in `ForbiddenFolders` (`d:Workspace/ShareRoot.swift`) or in
  `VolumeBuilder.credentialFolders`; any request when the mode is `blocked`.
- R-C4. Bounds: one open request per run and target; at most 20 open requests per run; at
  most 30 raised per run per minute; over the bound the request is dropped with one event.
  A denied target is not asked again in that run.
- R-C5. An open request ends as `denied` after 120 seconds without an answer, and when the
  run stops.
- R-C6. An answer only ever adds a rule for exactly the target of the request: scheme
  `https` (and `http` only if the request was plain), that host, port 443 or the port seen,
  every path, no credential. It never widens to a wildcard.
- R-C7. Every raise, answer, expiry and drop is an event of kind `access-request` and a log
  line of category `access`.

### C1. Kit: the types and the event (text and types only)

- Files: new `k:XPC/AccessRequestTypes.swift` (the types above, with the request and reply
  types of the two XPC calls of C4), `k:XPC/EventTypes.swift` (the event kind and its
  attribute keys: `requestId`, `kind`, `target`, `source`, `step` with the values `raised`,
  `answered`, `expired`, `dropped`, and `answer`), new test `kt:AccessRequestTypesTests.swift`
  (coding round trip; the reason cleaner of R-C2 with an over-long text, a line break, a
  control character and invalid UTF-8).
- Put the reason cleaner in Kit: `AccessRequest.cleanReason(_:) -> String?`.
- Prove: `swift test --filter AccessRequestTypesTests`.

### C2. Daemon: the request book (boundary)

- Package: daemon, new folder `d:Access/` in the Runs target (or a new target if the map says
  so; follow `docs/maps/daemon.md`).
- Files: new `d:Access/AccessRequests.swift`, new test
  `d:Runs/Tests/AviaryRunsTests/AccessRequestsTests.swift`.
- Do: `final class AccessRequests: Sendable` with a `Mutex` state. Functions:
  - `raise(_ request: AccessRequest, policy: RunPolicyFacts) -> Raised` where `Raised` is
    `.open(AccessRequest)`, `.already(AccessRequest)`, `.refused(reason)`, `.dropped`.
    It applies R-C1, R-C3, R-C4.
  - `open(run:) -> [AccessRequest]`.
  - `answer(run:, id:, AccessAnswer) -> AccessRequest?` (nil when the id is not open).
  - `wait(run:, id:) async -> AccessAnswer` for the guest path, ending by R-C5.
  - `expire(now:)`, `end(run:)`.
  The clock is injected. The class never touches the network or the disk.
- Tests, one for each rule R-C1 to R-C5, each with the case that must be refused: a second
  raise for the same target, the 21st request, the 31st in a minute, a denied target raised
  again, a deny-listed host, the reserved name, mode `blocked`, expiry at 120 seconds, the
  end of the run.
- Prove: `swift test --filter AccessRequestsTests`.

### C3. Daemon: raise from gateway records, act on answers (boundary)

- Files: `d:Gateway/RecordSink.swift` (a new handler, set like `setTurnSignal` at line 265:
  `setRefusedHost(_ handler: (RunID, _ host: String, _ port: Int?, _ plain: Bool) -> Void)`,
  called from `receive` for a connection record with protocol `dns` and reason
  "name refused by the host rules", and for an exchange record with decision blocked and
  reason "no rule matches"), `d:Daemon/Service/LiveServeServices.swift` (wire the handler to
  `AccessRequests.raise`), new `d:Access/AccessAnswers.swift`, new test
  `d:Daemon/Tests/AccessAnswerTests.swift`.
- `AccessAnswers.apply(request, answer)`:
  - `once`: add the rule of R-C6 through the code path of `allowRule`, and remove it after
    600 seconds through the path of `removeRule` (a timer that the run's end cancels).
  - `session`: add the rule, no removal.
  - `project`: add the rule and write the host to `run.network.allow` of the project through
    the path of `setProjectSetting`.
  - `deny`: nothing but the mark of R-C4.
  It writes the event of R-C7 in each case.
- Find the paths with: `grep -n "func allowRule\|func removeRule\|func setProjectSetting" daemon/aviaryd/Daemon/Service/DaemonAPI.swift`.
- Tests: each answer gives exactly the rule of R-C6 (compare the whole rule); the 10 minute
  removal fires with a fake clock; `project` writes one host and no more; a refused record
  for a deny-listed host raises nothing; records of other reasons raise nothing.
- Prove: `swift test --filter AccessAnswerTests`, `swift test --filter AviaryGatewayTests`.

### C4. XPC: two calls

- Files: `k:XPC/AviaryDaemonProtocol.swift`, `k:XPC/DaemonConnection.swift`,
  `k:XPC/ProtocolVersion.swift` (raise by one), `d:Daemon/Service/DaemonAPI.swift`,
  `c:Tests/AviaryCLITests/FakeDaemon.swift`, `a:Core/Sources/DaemonClient.swift`, tests in
  `kt:XPCRunTests.swift`.
- Calls: `accessRequests(request: Data, reply:)` returns the open requests of one run or of
  all runs; `answerAccessRequest(request: Data, reply:)` takes the run, the id and the
  answer and returns the request that was answered.
- Follow the steps of `docs/maps/aviarykit.md` for a new XPC method.
- Prove: `swift build`, `swift test --filter AviaryKitTests`.

### C5. Guest: `aviary-request` and the socket (boundary)

- Package: guest (Go).
- Files: new `g:hook/accessrequest.go` and test (the client: parse the arguments, connect to
  the stream socket `/run/aviary-guest/access.sock`, send one JSON line
  `{"kind":"host","target":"…","port":443,"reason":"…"}`, read one line `allowed` or
  `denied`, exit 0 for allowed, 3 for denied, 4 when the socket is missing or 130 seconds
  pass); new `g:run/accessrequests.go` and test (the listener, made at the agent's start like
  `modeReports` in `g:run/modereport.go`: owner is the agent's user, at most 4 connections
  at once, one request per connection, input at most 2048 bytes, then it calls a function
  set with `OnAccessRequest` and writes the answer); `g:proto/control.go` and `limits.go`
  (two frames: `accessRequest` guest to host with `id`, `kind`, `target`, `port`, `reason`;
  `accessAnswer` host to guest with `id` and `allowed`); `g:agent/agent.go` (wire them);
  `guest/linux/cmd/aviary-guest/main.go` (the sub-command `request`, and install a link
  named `aviary-request`; find how `report-mode` is dispatched and do the same).
- The guest never decides: it forwards and waits. The guest protocol number becomes 9 on
  both sides (`k:Guest/ControlMessage.swift` is task C6).
- Tests: a good request round trip; input over 2048 bytes is closed without a frame; an
  unknown kind is answered `denied` without a frame; a fifth connection waits; no answer in
  130 seconds prints `denied`; fuzz seeds for the two frames in `g:proto/fuzz_test.go`.
- Prove: the Go guest command of section 0.3 for `proto`, `hook`, `run`, `agent`.

### C6. Daemon: the guest frames

- Files: `k:Guest/ControlMessage.swift` (the two frames, version 9),
  `d:Telemetry/GuestChannels.swift` and `d:Runs/RunCoordinator.swift` (find how
  `permissionMode` is received with
  `grep -n "permissionMode" daemon/aviaryd/Telemetry/GuestChannels.swift daemon/aviaryd/Runs/RunCoordinator.swift`
  and do the same: on `accessRequest`, clean the reason, `raise` with `source: agent`, wait
  with `AccessRequests.wait`, send `accessAnswer`), tests beside the `permissionMode` tests.
- A guest of protocol 8 never sends the frame; the guide (B1) then leaves out "how to ask".
- Prove: `swift test --filter AviaryKitTests`, `swift test --filter AviaryRunsTests`.

### C7. App: the dialog

- Package: app core and app.
- Files: new `a:Core/Sources/AccessRequestModel.swift` and test (asks `accessRequests` every
  second while any run is active; holds a queue; shows one request at a time, oldest first;
  `answer(_:)` calls the XPC and drops the request); new
  `a:Features/Runs/AccessRequestSheet.swift`; `a:Features/Shell/RootView.swift` (present the
  sheet over any page); a render test `a:Tests/AviaryAppTests/AccessRequestRenderTests.swift`.
- The sheet, top to bottom: title "The agent asks for access"; the run's name and project;
  one line "Host: <target>" (monospaced, never cut in the middle: wrap); "Asked by: the
  network gateway saw this request" or "the agent"; the reason under "The agent says:" or
  "No reason given."; a line on what each button opens; buttons in this order: **Deny**
  (escape key), **Allow once (10 minutes)**, **Allow for this session** (the default,
  return key), **Always for this project**.
- A count "1 of 3" when more wait. Deny all: none; each is answered by itself.
- The menu bar icon shows a mark while a request is open (`a:Features/MenuBar`).
- Prove: `swift test --filter AviaryAppCoreTests`, the Xcode render test, look at the render.
- Screen to show the owner: the sheet with a reason and without one.

### C8. CLI: the prompt

- Files: new `c:Run/AccessCommand.swift`, `c:AviaryCLI.swift` (register it), tests,
  `make cli-reference`.
- Do: `aviary access list [--run <id>]` prints the open requests (id, run, kind, target,
  source, reason). `aviary access answer <id> once|session|project|deny` answers one.
  The attached terminal is not interrupted: a prompt there would break the agent's screen.
- Prove: `swift test --filter AviaryCLITests`, `make cli-reference-check`.

### C9. Integration scenario, records, gate

- An integration test in `tests/integration` (follow its README): a run in allow-list mode
  asks for a host that is not allowed; the request appears in `accessRequests`; `session` is
  answered; the same request then succeeds; the events hold `raised` and `answered`. A
  second scenario: `deny`, the request stays refused, a second raise is not shown.
- Records: C84 in `docs/v1-amendments.md`, `docs/trace-contract.md` (the `access-request`
  event), the owner's test plan, the maps, the notices plan (`allowHost` is this dialog now).
- Review: an independent review of C2, C3, C5 and C6 before the stage is closed.
- Gate: `make test`, `make lint`, `make test-xcode`, `make test-integration`.

## 8. Stage D: a block list beside the allow list (4 tasks)

The engine has it: in `open` mode `Decide` checks the deny list, the blocked addresses and
the blocked countries first. The work is proof and screen.

### D1. Prove the block list in open mode (boundary, tests only)

- Package: gateway (Go).
- Files: new `gw:policy/blocklist_open_test.go`, new `gw:dnsgate/blocklist_open_test.go`,
  new `gw:proxy/blocklist_open_test.go`.
- Tests, all in mode `open`: a deny-listed name is refused by `Decide`; a sub-domain of a
  wildcard deny is refused; a deny-listed name gets NXDOMAIN from the DNS gate; a deny-listed
  name is refused with TLS passthrough on and through the bypass path
  (`gw:proxy/bypass.go`, line 90); a blocked country and a blocked address are refused; a
  credential is only injected for its own host (a request with a placeholder to another
  host is refused with `ReasonPlaceholder`); a host not on any list is allowed.
- If a test fails, do not fix the code: report it. The managing session then cuts a fix task.
- Prove: the Go gateway command for `policy`, `dnsgate`, `proxy`.

### D2. Names and defaults

- Package: Kit and daemon.
- Files: `k:XPC/SettingsTypes.swift` and `SettingKeyTable.swift` (the help text of
  `run.network.mode`: `allowlist` is shown as "Allow list", `open` as "Open, with a block
  list"; no new mode value), `a:Core/Sources/OpenNetworkNotice.swift` (new words: "The
  network is open, except for the block list (<n> hosts, <m> countries).").
- Prove: `swift test --filter AviaryKitTests`, `swift test --filter AviaryAppCoreTests`.

### D3. The block list editor

- Package: app and CLI.
- Files: `a:Features/Runs/RunNetworkTab.swift`, `RunSettingListEditor.swift`,
  `a:Core/Sources/RunSettingsModel.swift`, `SessionSettings.swift`, `c:Run/NetworkCommand.swift`.
- Do: beside the allow list editor show a "Block list" editor for `run.network.deny`, in
  both modes (in the allow-list mode it reads "Never allowed, even if asked"). A host on the
  block list is saved through `setProjectSetting`; during a run it also goes to the gateway.
  Find how the allow list editor applies a live change and use the same path; if there is no
  live path for `deny`, save it for the next run and say so under the editor ("Applies from
  the next run").
- CLI: `aviary network block <host>` and `aviary network unblock <host>`.
- Prove: `swift test --filter AviaryAppCoreTests`, `swift test --filter AviaryCLITests`, the
  render test of the Network tab.
- Screen to show the owner: the Network tab in both modes.

### D4. Records and gate

C85 in the amendments, the owner's test plan, the maps. Gate as in stage C.

## 9. Stage E: files changed on the Mac reach the VM (7 tasks)

What exists: `MacCopyWatcher` compares the Mac's files with the baseline and sends a notice.
What is new: a planner decides, per changed path, whether it can be brought in; a writer
brings it into the workspace and into the baseline; the rest is a conflict for the person.

The rule, per path (project folder and each further folder):

| Mac against baseline | Workspace against baseline | Result |
| --- | --- | --- |
| same | any | nothing to do |
| changed, new or deleted | same (the agent has not touched it) | bring in: the workspace and the baseline both take the Mac's state |
| changed, new or deleted | differs, and equals the Mac | adopt: only the baseline takes the Mac's state |
| changed, new or deleted | differs, and differs from the Mac | conflict: change nothing, list it |

Never brought in: `.git`, the VM-local folder names, the excluded paths, links, special
files, a file over 64 MiB, and any path when the run is not active. Further folders are
read-only in the VM, so their second column is always "same".

### SE-1. Spike (managing session, in a VM)

Before E3: in a running VM change a file in the share from the host and prove that the guest
sees the new content at once (no stale page cache), for a file the guest has open and for a
new file. Prove that replacing a file by rename in the share is seen by the guest. Record in
`docs/spikes/`. If the guest does not see a rename, E3 writes in place instead.

### E1. The planner (pure)

- Package: daemon, Changes.
- Files: new `d:Changes/MacCopy/MacSyncPlan.swift`, new test
  `d:Changes/Tests/AviaryChangesTests/MacSyncPlanTests.swift`.
- Do: `enum MacSyncStep { bringIn, adopt, conflict, skip(reason) }` and
  `MacSyncPlan.step(mac: Entry, base: Entry, work: Entry, sameMacWork: Bool) -> MacSyncStep`,
  using `MacCopyCompare.Entry`. No file access in this file.
- Tests: every row of the table, for a file, a new file, a deleted file, a folder, a link (skip).
- Prove: `swift test --filter MacSyncPlanTests`.

### E2. Compare three sides

- Files: `d:Changes/MacCopy/MacCopyCompare.swift` (add `differs` for any two parents, which
  it nearly has, and `sameContent` without the 1 MiB limit up to 64 MiB, streaming),
  test beside the existing compare tests.
- Prove: `swift test --filter MacCopyCompare`.

### E3. The writer (boundary)

- Files: new `d:Changes/MacCopy/MacSyncWriter.swift`, new test `MacSyncWriterTests.swift`.
- Do: `bringIn(path, macRoot, baseRoot, workRoot)` copies the Mac's file to a temporary name
  in the same folder and renames it over the target, first in the workspace, then in the
  baseline (or in place, by SE-1), keeps the mode bits, and removes the file on both sides
  for a deletion. It uses only the descriptor-based calls of `d:Changes/SafeFS/`
  (`ProjectRoot.openParent`, `openRegular`, `makeParentFolders`, `unlinkFile`,
  `AtomicWrite`): no path string is ever opened, no link is followed, `.git` is refused
  (`ProjectRoot.refuseGit`).
- Just before the rename it compares the workspace file with the baseline again. If the
  agent changed it in between, the step becomes a conflict and nothing is written.
- Tests with real temporary folders: a file is brought in on both sides; a deletion; a new
  file in a new folder; a link at the target or in a parent is refused; a path through `.git`
  is refused; the race (the workspace file changes between plan and write) writes nothing;
  a failure after the workspace write and before the baseline write leaves a state that the
  next pass repairs as "adopt".
- Prove: `swift test --filter MacSyncWriterTests`.

### E4. The watcher brings changes in

- Files: `d:Changes/MacCopy/MacCopyWatcher.swift`, `d:Runs/LiveRunParts.swift`
  (`LiveMacCopyWatchers`, line 484: pass the workspace root and the setting),
  `d:Runs/RunCoordinator.swift` (where `macCopy` is started), `k:XPC/EventTypes.swift`
  (the notice gains `synced: Int` and `conflicts: [String]`, at most 50 paths),
  `k:XPC/SettingsTypes.swift` and `SettingKeyTable.swift` (new key
  `run.filesystem.syncFromMac`, boolean, default true), the watcher's tests.
- Do: in `evaluate` (line 349), after the compare, call the planner and the writer when the
  setting is on. The interval for a sync pass is 2 seconds (a new constant; the notice keeps
  its own 60 seconds). `changed` keeps only the conflicts and the skipped paths, so the
  notice counts what the person still has to look at.
- The file history and the checkpoints read the baseline: after a pass that moved the
  baseline, tell them. Find the readers with
  `grep -rln "baseline" daemon/aviaryd/Changes --include="*.swift"` and report in your reply
  which of them cache the baseline; the managing session then decides if E4b is needed.
- Tests: a Mac change reaches the workspace within one pass; a conflict is listed and
  nothing is written; the setting off behaves as today; an excluded path is never written.
- Prove: `swift test --filter AviaryChangesTests`, `swift test --filter AviaryRunsTests`.

### E5. Further folders refresh

- Files: `d:Workspace/VolumeBuilder.swift` (expose the Mac root and the copy root of each
  volume), `d:Runs/RunCoordinator.swift` (start one watcher folder per volume; the planner's
  workspace side is the copy itself), tests.
- Prove: `swift test --filter AviaryWorkspaceTests`, `swift test --filter AviaryRunsTests`.

### E6. App and CLI: the conflicts

- Files: `a:Core/Sources/` (the model that reads the `mac-copy-changed` notice; find with
  `grep -rln "mac-copy-changed\|MacCopyChange" apps/Aviary`), `a:Features/Runs/RunChangesContent.swift`,
  `c:Run/ReviewCommand.swift`, render and CLI tests.
- Do: a line on the run page "Synced from the Mac: <n> files" and, when there are conflicts,
  a list "Changed on both sides" with the paths. For each: "Keep the agent's" (no action;
  the review handles it) and "Take the Mac's" (a new XPC call `takeMacVersion(run, path)`
  that runs the writer with force for that one path; raise the XPC number). A switch
  "Sync from the Mac" in the run's settings tab.
- Prove: app core tests, the render test, CLI tests.
- Screen to show the owner: the run page with a synced count and one conflict.

### E7. Integration, records, gate

- Integration: start a run, change a file on the Mac, read it in the VM within 5 seconds;
  change the same file on both sides and see the conflict; apply still works afterwards.
- Records: C86 (it replaces the last sentence of C39), the owner's test plan, the guide
  sentence of B1, the maps.
- Review: an independent review of E3 and E4.
- Gate as in stage C.

## 10. Stage F: Codex with a ChatGPT subscription (1 spike, 5 tasks)

What is believed and must be proven first: `codex login` on the Mac keeps tokens in
`~/.codex/auth.json`; Codex then calls `https://chatgpt.com/backend-api/codex/...` with
`Authorization: Bearer <access token>` and a `chatgpt-account-id` header, and renews the
token at `https://auth.openai.com/oauth/token`.

### SF-1. Spike (managing session)

Needs the owner's `codex login` on this Mac, or a sign-in in Vault. Without one, stop the
stage here and record it in the owner's test plan. Record, with the secret values masked:
the keys of `auth.json` and which hold the access token, the refresh token, the account id
and the expiry; the hosts and paths Codex calls with a subscription (run it once through
the gateway in open mode and read the Network tab); which headers carry the token and the
account; whether Codex in the VM accepts an `auth.json` whose tokens are placeholders;
which `-c` options select the ChatGPT sign-in. Write the result into this section before
F1 starts. Every name below marked (SF-1) comes from the spike.

### F1. A new sign-in kind: `hostFile`

- Files: `d:Images/AgentDefinitionSignIn.swift` (a case
  `hostFile(HostFileItem, tokenPrefix: String)` with `path`, `tokenPath`, `expiresAtPath`,
  `accountPath`; an allow list `allowedHostFiles` with exactly `~/.codex/auth.json`, like
  `allowedHostKeychainItems` at line 41; the parser at line 200), tests beside the
  keychain parser tests.
- A definition that names any other file is refused.
- Prove: `swift test --filter AviaryImagesTests`.

### F2. Read the file at each run start (boundary)

- Files: new `d:Runs/RunHostFile.swift` modelled on `d:Runs/RunHostKeychain.swift`
  (`resolve`, line 42), `d:Runs/RunSignIn.swift`, `d:Runs/RunCredentialRefresh.swift`
  (the reader of line 16 gains the file source), tests.
- Do: open the file without following a link, refuse a file that is not owned by the user
  or is readable by others, read at most 64 KiB, take the token by `tokenPath`, never log a
  value. Aviary keeps no copy. An expired token gives the plain message "The Codex sign-in
  on this Mac has expired. Run `codex login` on the Mac and start again."
- Tests: a good file; a link; wrong owner or mode; over-long; a missing key; an expired
  token; no value appears in any error text.
- Prove: `swift test --filter AviaryRunsTests`.

### F3. The gateway rule and the injection

- Files: the rule sets of the gateway (find the set `openai-responses` with
  `grep -rn "openai-responses" gateway daemon apps --include="*.go" --include="*.swift" --include="*.json"`),
  a new set `openai-chatgpt` for the host and paths of (SF-1) with the decoder
  `openai-responses`, tests in `gw:openai` and `gw:policy`.
- The account id header is not a secret; the VM may send it. The bearer token is injected
  on the Mac for that host only.
- Prove: the Go gateway command for `openai`, `policy`, `inject`.

### F4. The Codex definition

- Files: `a:Resources/agents/codex.json`, `docs/adding-an-agent.md`, the definition tests.
- Do: a second choice in the slot, `id: "chatgpt-mac"`, title "Codex on this Mac
  (ChatGPT subscription)", setup `hostFile`, hint "Use the Codex sign-in of this Mac; Aviary
  reads it at each run start and keeps no copy." A second slot or host as (SF-1) says. The
  launch arguments for this way as (SF-1) says; the definition may need launch arguments per
  sign-in way (a new optional key `launchArgs` on the choice). A placeholder `auth.json` in
  the VM if (SF-1) says Codex needs one, written like the other home files
  (`g:run/homefiles.go`).
- Prove: `swift test --filter AviaryImagesTests`, the render test of the sign-in list.

### F5. A real run, records, gate

A real Codex run with the subscription (managing session, needs the sign-in): one prompt,
an answer, the trace shows the calls, the VM holds no token (search the VM's disk for the
token's first 12 characters). C87, the owner's test plan, the maps. Independent review of
F2 and F3. Gate.

## 10b. Stage H: the run in herdr (outline; its own plan after the spike)

Dropped by the owner on 15 December 2026 (`remaining-tasks.md` section 7).

Owner's request, 11 December 2026: in the terminal, a view like the run's page, with tabs: at
least the right sidebar, the Timeline tab and the Network tab. Built on herdr-app
(`herdrdev/herdr-app`, Apache 2.0, macOS on Apple silicon), which takes JavaScript mods
(`~/.config/herdr-app/mods/<name>/main.js`, a `View` with `init`, `render`, `close`; `exec`
runs a command). Built after stage F.

Decided: herdr-app is an optional dependency. Aviary works without it. The mod reads data only
through the `aviary` CLI (no new XPC surface for the mod, no socket of its own).

- SH-1. Spike (managing session): install herdr-app with `brew install --cask herdr-app`
  (approval point: this download). Write a small mod that opens a tab and a right sidebar and
  refreshes once a second from `exec`. Record in `docs/spikes/` what the mod API allows: a
  sidebar, tabs, a terminal pane beside them, the refresh rate, the cost of `exec`.
- Then the managing session writes `docs/plans/herdr-plan.md` at the detail of this plan.

Expected tasks (about 6): `aviary run events <id> --json --follow` and
`aviary run network <id> --json --follow` (one JSON line per event or exchange, the same data
as the app's tabs); the mod `aviary` (run terminal in the middle by `aviary attach`, right
sidebar with Environment, tokens and state, tabs Timeline and Network); `aviary herdr install`
to copy the mod into the herdr config folder (never overwrite a changed file); the
dependency in the install docs; records and gate.

## 10c. Stage R: root on request (built after F, before H)

Owner's request, 11 December 2026: the person and the agent must be able to install software in
the run's VM. When it needs root, it asks, the same way as for the network (stage C).

Today the agent user has no sudo and a locked password (spec 8.3), so `sudo` cannot work.

How it works:

- The image gets a `sudo` front at `/usr/local/bin/sudo`, ahead of the real one in `PATH`. When
  the agent user has no grant, it runs `aviary-request root --reason "<the command>"` and waits.
- A new request kind `root` in the request book (C2). The dialog shows "The agent asks for root"
  and the command. Answers: Deny, Allow once (this one command), Allow for this session.
  "Always for this project" is not offered.
- On an allow, the guest agent writes `/etc/sudoers.d/aviary-run` (`agent ALL=(ALL) NOPASSWD:
  ALL`, mode 0440) and the front runs the real `sudo`. For "once", the guest removes the file
  when that command ends, or after 10 minutes. For "session", the file stays until the run ends.
- The image check (`clean/session.go`) keeps refusing a saved image that gives the agent root;
  the guest removes the file before any save.
- The person's own terminal in the run is the agent user too, so the same dialog serves both.
- Rules R-C2 to R-C7 apply; R-C4's bounds count root requests as well.

Expected tasks (about 5): kind `root` in Kit, the book and the dialog; the guest frame and the
sudoers file (boundary); the `sudo` front in the image template; the guide sentence; records
(amendment to spec 8.3), an integration scenario (`sudo apt-get install -y jq` asked, allowed,
installed; denied, not installed) and an independent review of the guest part.

## 10d. Stage S: the Mac's SSH key, on request (built after R, before H)

Owner's request, 11 December 2026: the agent may use the person's SSH key, for example for Git
over SSH. Each use asks the person first, in the same dialog as stage C.

Decided:

- The private key never enters the VM. Aviary uses the Mac's own SSH agent (the keys the person
  loaded with `ssh-add` or the Keychain); it never reads a key file.
- The VM gets `SSH_AUTH_SOCK` pointing to a guest socket. The guest forwards each agent request
  to the daemon over the guest channel. The daemon lists the public keys freely, but a signing
  request raises an access request of kind `ssh` ("The agent asks to use your SSH key", with
  the key's comment and the host the VM is connected to). Answers: Deny, Allow once, Allow for
  this session. Only then does the daemon ask the Mac's agent to sign.
- The gateway must pass SSH (TCP port 22) to allowed hosts. Today it carries only DNS, HTTP and
  HTTPS. Spike SS-1 checks how to add a plain TCP rule (host and port, no inspection) and how
  the Network tab shows it.
- The guide's line "Git over SSH has no key here" changes when this stage is in.

Expected tasks (about 6): spike SS-1 (TCP 22 through the gateway); the gateway TCP rule
(boundary); the guest socket and frames (boundary); the daemon's agent relay with the request
kind `ssh` (boundary); the guide and the dialog text; an integration scenario (`git ls-remote`
over SSH to a test host, asked, allowed; denied) and an independent review.

## 10e. Stage K: containers in the run (owner, 11 December 2026; built next, before S)

The owner asked for a Docker-like engine in every run's VM, with Compose, so the agent and the
person can build and run containers; a Containers tab that lists each container as running or
stopped and opens its log on a click; and, most of all, downloaded images kept on the Mac, not
in the VM, while the containers and their data belong to the run and go with its VM.

Decisions (managing session):
- Engine: Podman, rootless, as the agent user, with `podman-docker` (the `docker` command) and
  the Compose v2 plugin talking to Podman's socket. No root daemon, so it needs no root grant.
  Docker Desktop on the Mac stays out (owner's rule).
- Images on the Mac: a pull-through registry cache run by aviaryd on the Mac, storing layer
  blobs under the data root (`registry-cache/`), shared by every run and kept when a run is
  deleted. The VM's `registries.conf` points every registry at it as a mirror through the
  gateway. The VM unpacks layers into its own storage, which is deleted with the VM. Settings
  get a size limit and a Clear button for the cache.
- Network: pulls go only through the cache; the cache's own upstream fetches obey the run's
  allow list and access requests (a new registry host asks like any host).
- Containers tab (run page): one row per container, grouped by Compose project: name, image,
  state chip (running, exited with code, created), ports, uptime; Start, Stop, Restart,
  Remove. A click opens the container's log in the right part, streamed while it runs, with
  search and follow. The guest agent reads Podman's API and sends a list and log frames over
  the control channel.
- Images page (owner, same day): two tabs, "VM images" and "Container images". The container
  tab lists the Mac cache: repository, tag, size, last used, which runs used it; Remove and
  Clear all, and the cache's size against its limit. The VM images tab is redesigned in the
  same style: one card per image with its agent, base, size, age, the runs built on it,
  rebuild and remove; the current page's look is replaced, its actions kept.
- Guide: the agent's guide says `docker` and `docker compose` work, and that published ports
  are reached from the Mac through the run's port forwarding.

Spikes: SK-1 rootless Podman + Compose in the guest image, a `compose up` of two services, with
the gateway in place. SK-2 the pull-through cache on the Mac with a large image, twice, the
second pull taking no upstream bytes. Then about 6 tasks: image (Podman, Compose,
registries.conf), the Mac cache, guest container frames, daemon and XPC, the tab, the CLI
(`aviary containers <run>`, `aviary containers logs <run> <name>`), and an integration
scenario. Independent review of the cache (untrusted registry data on the Mac).

## 11. Stage G: the agent browser (outline; its own plan before building)

Replaced on 19 December 2026 by `docs/plans/agent-browser-plan.md` (simpler design at the
owner's request: cookie placeholders in place of a hidden jar, many tabs). The outline below is kept for history.

Decided already (ADR 0009 and `coming-features-plan.md`, lines 459 to 516): one Chromium
tab in the run's VM; the person can take it over; it opens `https://iraven.io` first;
HttpOnly cookies are held by the gateway on the Mac; cookie scopes are this run, this
project, all projects. Control by CDP through a browser MCP server; a relay writes `browser`
events; a screencast for the person; no QUIC.

Before any task, the managing session writes `docs/plans/agent-browser-plan.md` at the
detail of this plan, after two spikes:

- SG-1: Chromium in the image: package, size, start time, headless with a screencast, running
  as the agent's user, through the proxy with the run's CA.
- SG-2: the cookie path: the gateway strips `Set-Cookie` values marked HttpOnly, stores them
  per scope and adds them back on requests; prove on two real sites that sign-in still works.

Expected tasks (about 12): image package and launch; the MCP server definition for the
agent; the CDP relay in the guest; the `browser` event in the trace contract; the gateway
cookie jar and its storage; the cookie scopes and their settings; the screencast frames
over the guest channel; the app's browser tab with take-over; the password amendment; the
guide text; integration; two reviews (cookie jar, relay). The browser uses stage C: a new
site raises the dialog.

## 12. Order, size and gates

| Order | Stage | Tasks | Boundary tasks | Spikes | Review |
| --- | --- | --- | --- | --- | --- |
| 1 | T timeline | 1 | 0 | 0 | no |
| 2 | A stop managing | 9 | 0 | 0 | no |
| 3 | B guide | 3 | 0 | SB-1 | no |
| 4 | C access requests | 9 | 4 | 0 | yes |
| 5 | D block list | 4 | 1 | 0 | no |
| 6 | E sync from the Mac | 7 | 1 | SE-1 | yes |
| 7 | F Codex subscription | 5 | 1 | SF-1 | yes |
| 7b | H herdr view | about 6 | 0 | SH-1 | no |
| 8 | G browser | about 12 | to be planned | SG-1, SG-2 | yes |

Full gate after A, after C, after E and after F. Release 0.2.0 after F (or after G, by D9):
`make release` at a pushed `v0.2.0` tag, then raise `project.yml` to the next number.

## 13. Stop and ask the owner

- SF-1 needs his `codex login` on this Mac if Vault holds no sign-in.
- Any decision of section 2 that a spike proves wrong.
- Anything destructive, irreversible or outward-facing, `sudo`, system settings, and the
  usage marks of `.claude/rules/project.md`.

## 14. Not in this plan

- The live folder (direct mount): `coming-features-plan.md`, section 2, tasks L1 to L10. Its
  amendment number there (C63) is taken; it gets the next free number when it is built.
- The notices plan N1 to N5, beyond what stages A and C change in it.
- The independent review of C80, still open.
