# First test fixes: plan for the owner's 15 points

Status: **Planned, not started.** Written on 6 December 2026 from the owner's first test of the disk image install (his screenshots 29 to 41). Investigation was read-only: nothing was built, run or tested for this plan. Line numbers are from commit `d42938e`; a builder confirms them before editing.

## Summary

| Point | Cause or state, in one line | Tasks | Size |
|---|---|---|---|
| 3 Sign in from `run` | `run` prints the `credentialMissing` failure and stops; it never offers a sign-in | F10 | S |
| 4 CLI sign-in fails | (a) the installed app is the preview build, whose root is not `~/.aviary`, so the daemon refuses every host Keychain read; (b) the CLI does not capture the `claude setup-token` output and asks for a hidden one-line paste, which came back empty | F1, F8, F9, F11a, F11b | M |
| 5 Pickers stay on screen | `ChoiceMenu.run()` draws the menu and returns without erasing it | F2 | S |
| 6 Setup stays open; blurry raven | `SetupWindow.show()` opens the main window but never closes Setup; the raven asset holds only 32 px and 64 px images, shown at 64 pt (128 px needed) | F3, F4 | S |
| 15 Apply message | After apply the window stays open, the headline is short, and the primary button still reads "Approve and apply 0 files" | F5, F6 | S |
| 10 Activity chips | Rows show an agent badge and a grey run line, not chips for agent kind and session name | F7 | S |
| 1 Setup step 4 | Step 4 signs in to the agent chosen in step 3 (`chosenAgentId`) and offers no agent choice | G1, G2 | M |
| 9 Settings | One `CredentialsModel` for one agent; Settings is one long page with no tabs | G3, G4 | M |
| 7 "Blocked" network mode | The gateway knows only `allowlist` and `open` | N1 to N7 | L |
| 8 Permission mode | Default `skipPermissions` is false; the panel shows the next-start value, not the agent's live mode; no channel reports the mode back | N3, N6, N7, P1 to P4 | M (tier 1), L (tier 2) |
| 13 Run Network hover | `NetworkTable` has a click selection, no hover; the map only follows the selection | G5 | S |
| 10 Activity as Timeline | Activity has its own row view (`ActivityRowView`), not the Timeline rows | G6 | M |
| 12 Network page, map empty | Map dots come only from the `address` attribute. HTTP exchange events have none, inspected connection events are dropped, and the page does not join the daemon's connection records | M1 to M5 | M |
| 11 Network page rows and modal | Host rows are built in the app from one page of events; no per-host facts, no hover, no detail | M3 to M7 | L |
| 14 Apply during a run | Amendment C21 rules that a live change set "cannot be applied or discarded before the run ends" | L1, L2 (no change of C21) or A1 to A4 (owner's yes) | S or L |
| 15 Live changes in Review | The Review list asks only about ended runs (`ReviewListModel.refresh`, line 126) | L1, L2 | S |
| 2 Codex base image | Answer only: one base image per agent (premium plan G6, amendment C59) | none | none |
| 21 Review in the agents group | `SidebarPage.group` puts `.review` in `.work` (`SidebarView.swift`, line 71) | F12 | S |
| 17 Model "Auto" | The key `auto.model` exists, but `apply` is refused: the model domain has no rules (stage 4 ruling A1). The advisor only orders suggestions, and no task text reaches the host before the start | H1 to H8 | L |
| 18 Context size "Auto" | `run.context.size = auto` means "the agent's default"; `auto.context = apply` already sets the size from the last run (C50, ruling B1), but no control names it | I1, I2 | S |
| 19 Mac MCP servers in the VM; Context page | Only the project's `.mcp.json` reaches the VM, filtered by `run.agent.mcp.allow` (C46, `McpConfig.swift`). The Mac's own MCP servers never do. There is no Context page | J1 to J10 | L |
| 20 Memory page and links | Memory exists per run (the Memory tab) and per project and agent (the sealed `state.bin`). Nothing links memory between agents or projects | K1 to K9 | L |

Total: 37 builder tasks for points 1 to 16 and 21 (3 more for tier 2 of point 8, 4 more for option A of point 14), and 29 for points 17 to 20. Three spikes (S8, S17, S19) are run by the managing session itself.

## What the owner must decide

1. **Preview build and the Mac's Claude Code sign-in (C63).** May the preview build (root `~/.aviary-preview`) read the Claude Code sign-in of this Mac, as the real root does? Recommended: yes, for the exact preview path only. If no: the link way shows "not available in the preview build" and he signs in with `claude setup-token` instead. This touches a real credential, so the project rules require his yes.
2. **Apply during a run (C68, changes C21).** Option B (recommended now): keep C21, say so clearly, and add "Stop and review". Option A: apply at a turn end while the run goes on. A is about 4 large boundary tasks.
3. **Allow all as the default (C66).** The owner asked for it. It is recorded as his decision; it lowers the default safety of a new run inside the VM. No action unless he objects.
4. **Live permission sync for Claude Code (tier 2 of point 8).** It needs a guest protocol change and types shift+tab into the agent's terminal, best effort. Build it only if he wants it after reading section 8.
5. **Does "Blocked" also refuse DNS answers for other hosts?** Recommended: yes, the DNS proxy answers only the agent's own hosts.
6. **Model "Auto" (point 17).** Auto needs the task before the agent starts. Accept a Task field in the new-run sheet whose text is read by the model on this Mac and sent to the agent as its first prompt? Without it, Auto can only use the project's history.
7. **Context size "Auto" (point 18).** Recommended: no new mechanism; name the existing one ("Aviary decides from the last run"). Not recommended: an automatic switch to the 1M window, which costs more per request.
8. **Mac MCP servers (point 19).** (a) May the daemon read the `mcpServers` part of `~/.claude.json` and of `~/.codex/config.toml`? Both files hold other account data. (b) May the secret of a server that runs in the VM (way "copy") enter the VM, where the agent can read it? (c) May a VM reach an MCP server that runs on the Mac's own loopback? That is a new path from the VM to the Mac.
9. **Memory links (point 20).** Accept the recommended meaning: a link is a shared notebook that Aviary keeps on the Mac, copied read-only into a run at start, and changed only through proposals he approves. Not recommended: a live shared folder.

## 0. Rules for every task

- Each task covers one package and about five files, with a target of 80 tool calls. Its brief names the files, functions and line ranges (`.claude/rules/project.md`, "Cost, time and code quality"; `docs/plans/builder-rules.md`).
- Builders never edit `docs/`. The managing session writes the amendments, the traceability rows and the owner test plan sections.
- **builder-boundary** for `gateway/`, `daemon/aviaryd/Gateway/`, `daemon/aviaryd/VM/`, the guest protocol, the apply engine (`daemon/aviaryd/Changes/`), `daemon/aviaryd/Credentials/` and any code that handles a secret or decides what the VM can reach. Every builder-boundary task carries negative tests and gets an independent review before its commit.
- No two tasks in one wave touch the same file.
- **Do not touch** `apps/Aviary/Features/Runs/RunContextTab.swift` or `apps/Aviary/Features/Shell/ShellPanels.swift`. They hold uncommitted changes from the owner's test apply. No task edits, reverts, stages or commits them. A builder that needs one stops and reports.
- No test reads or changes `~/.aviary`, `~/.aviary-preview`, `~/Library/Application Support/Aviary*` or the Keychain.
- Every new XPC field is optional; a reply without it still decodes. An unknown enum value reads as absent (as C61).
- Token estimates are for one builder run, reading included: S about 60k, M about 120k, L about 200k.

### Numbers

Current: XPC protocol 28, guest protocol 7, storage schema 8, next amendment C62. This plan comes before `coming-features-plan.md`, so it takes the numbers first. The coming features shift: their C62 to C65 become C73 to C76 (one lower for each amendment here that is not used), and their XPC, guest and storage numbers move up by the count used here.

| Amendment | Content | XPC | Guest | Storage |
|---|---|---|---|---|
| C62 | CLI sign-in: capture of the `setup-token` output in a pty, a robust paste, the sign-in offered by `run`, pickers that collapse to one line | none | none | none |
| C63 | The preview root may read the host sign-in link (owner's yes) | none | none | none |
| C64 | Interface rulings of the first test: Setup closes, step 4 picks the agent, Settings tabs and per-agent groups, Activity rows as Timeline rows, Review closes after apply with Undo reachable, Run Network hover, live sets in the Review list, Review moves to the "All agents" group | none | none | none |
| C65 | Network mode `blocked` | 29 | none | none |
| C66 | Default permission Allow all; the panel shows the mode the agent started with; tier 2 live sync (only with the owner's yes) | 29 | 8 (tier 2 only) | none |
| C67 | Network page data: `address` joined from connection records, the `networkHosts` call, the host filter, pages of 20 | 30 | none | 9 only if an index is needed |
| C68 | Apply at a turn end during a run, changing C21 (only with the owner's yes) | 31 | none | none |
| C69 | Model "Auto": the task field, the model rules, the pick at start | 32 | none | none |
| C70 | Context size: "Aviary decides" names `auto.context = apply` | none | none | none |
| C71 | MCP servers of the Mac in the VM, the ways copy and connect, the mode `agent-mcp`, the Context page | 33 | none | none |
| C72 | The Memory page, the memory notebook and its links | 34 | none | 9 (10 if C67 took 9) |

Numbers in this table assume every amendment is taken in this order. If one is dropped or the order changes, take the next free number at build time.

## Point 2: is the Codex base image different?

Yes. A base image belongs to one agent (premium plan ruling G6). The image builder takes `-agent` (amendment C59) and writes only that agent's install script (`imagebuilder/internal/seed/render.go`, lines 81 to 142). The daemon keeps `agentId` per base image (`daemon/aviaryd/Images/BaseImages.swift`, lines 105 to 124 and 369 to 370). So Codex runs need their own base image; a Claude Code image does not hold Codex. No task.

## Stage 1: cheap, high-value fixes

### Point 4: CLI sign-in fails

**Cause A, "test folder".**
- `Makefile:8` builds `-configuration Debug`, and `scripts/make-dmg.sh` packages that build. So the installed app is the preview build (M6 ruling S5).
- `PreviewRoots.resolve()` (`apps/Aviary/Core/Sources/PreviewRoots.swift`, 44 to 60) then picks `~/.aviary-preview`, and `DaemonSupervisor` (about 71 to 107) starts `serve --root ~/.aviary-preview`.
- The daemon builds `KeychainScope(root:realRoot:)` (`daemon/aviaryd/Daemon/Service/LiveServeServices.swift`, 306 to 313). `realConfigRoot()` (621 to 631) is `~/.aviary`, so `isReal` is false (`daemon/aviaryd/Credentials/KeychainSecretStore.swift`, 10 to 58).
- The daemon then uses `RefusingHostKeychainReader` (`daemon/aviaryd/Credentials/HostKeychainLink.swift`, 203 to 212), whose message is the "test folder" text (294 to 298).

**Cause B, "the secret is empty".**
- `SignInCommand.store()` (`cli/aviary/SignInCommand.swift`, 109 to 168) runs `claude setup-token` in the terminal and reads none of its output.
- It then calls `readSecret`, which is `SecretInput.prompt` (`cli/aviary/SecretInput.swift`, 41 to 58): echo off, `TCSAFLUSH`, one line up to the first line feed.
- A copied token that starts with a line break, or that the narrow terminal wrapped, gives an empty or cut line, and `TCSAFLUSH` drops anything typed before the prompt. The empty line gives "the secret is empty; nothing was stored." (line 149). `CredentialCommand.swift:156` has the same text.
- The app avoids this: it runs the command in a pty of at least 200 columns and reads the token itself (`apps/Aviary/Core/Sources/SignInSetup.swift`: `SignInTokenReader` 30 to 44, `LiveSignInHostCommand` 241 to 291, `LiveSignInHostProcess` 291 to 308, `minimumColumns` 519; rules of C51).

**Decision.**
- C62: the CLI captures the token as the app does. It runs the way's command in a pty of at least 200 columns, copies the output to the terminal, and reads the token with the shared reader. It stores the token when the command ends with status 0, or when a token was read and 1.5 s of quiet followed (C51). Paste stays as the fallback, and it skips leading empty lines and joins a wrapped token (only characters of the token's format, up to the first empty line).
- C63 (owner's yes): `KeychainScope` gets a separate fact, `readsHostSignIn`. It is true for the real root, and for the preview root only when the root is exactly `<real home>/.aviary-preview` and the daemon binary is the preview build. An `AVIARY_ROOT` override never qualifies. The service prefix of stored secrets does not change. Until the owner says yes, F11a changes only the message: "The preview build does not read the Claude Code sign-in of this Mac. Use `claude setup-token` instead."

### Point 3: sign in from `run`

**State.**
- `RunSignIn` throws `AviaryError(.credentialMissing, ...)` (`daemon/aviaryd/Runs/RunSignIn.swift`, 104 to 110 for a named way, 123 to 128 otherwise).
- `RunCommand.perform(in:services:)` (`cli/aviary/Run/RunCommand.swift`, 463 to 540) calls `connection.startRun(request)` (494) and prints the failure in `catch let error as AviaryError` (about 512).

**Decision (C62).** At a terminal only, on `.credentialMissing` the CLI asks "<Agent> has no sign-in. Sign in now? [Y/n]" (`Forms.confirm`). On yes it runs the sign-in flow of `SignInCommand` for the run's agent on the same connection, then calls `startRun` once more. It retries once only. Without a terminal, or on no, the old failure and exit status stay.

### Point 5: pickers

**Cause.** `ChoiceMenu.run()` (`cli/aviary/ChoiceMenu.swift`, 128 to 165) writes the question, the menu and the hint, and returns the result with the menu still on screen. `frame()` (117 to 122) already moves up with `ESC[nA` and erases with `\r ESC[2K`.

**Decision (C62).** On a choice, move up over the question, the menu and the hint, counting wrapped lines with `TextWidth`, erase them, and write one line: the question, two spaces, and the choice. On Esc, write the question and "left". With no terminal form (`nil` result) nothing changes.

### Point 6: Setup window and raven

**Cause.**
- `Button("Open Aviary") { show(.runs) }` (`apps/Aviary/Features/Setup/SetupWindow.swift`, 93 to 98). `show()` (255 to 262) sets the page, opens the main window and activates the app. It never closes Setup.
- `RavenMark` (`apps/Aviary/DesignSystem/Components/RavenMark.swift`) loads `Image("RavenMark", bundle: .module)`. `apps/Aviary/DesignSystem/Colors.xcassets/RavenMark.imageset` holds only `raven-32.png` (1x) and `raven-64.png` (2x). Setup shows it at 64 pt (`Look.ravenSide`, 28 to 31; 72 to 76), so a Retina screen scales 64 px up to 128 px. The source `apps/Aviary/Resources/Brand/raven-2048.png` exists.

**Decision (C64).** "Open Aviary" closes Setup with `@Environment(\.dismissWindow)` and `dismissWindow(id: SetupWindowID.scene)` after the main window opens. The imageset holds one large image (512 px, made with `sips -Z 512` from `raven-2048.png`) marked to preserve vector data off, single scale. That also serves the sidebar (`SidebarView.swift:121,181`) and the menu bar panel (`MenuBarPopover.swift:46`).

### Point 15, the message part

**State.**
- `ReviewModel` makes the outcome "Applied N files" (`apps/Aviary/Core/Sources/ReviewModel.swift`, 532 to 556) and `approveTitle` "Approve and apply N files" (305 to 307).
- `ReviewWindow.outcomeView` (`apps/Aviary/Features/Review/ReviewWindow.swift`, 209 to 235) shows the headline and Undo. `bottomBar` (268 to 297) keeps the primary button, which reads "Approve and apply 0 files" when nothing is ticked (screenshot 41). The window stays open.

**Decision (C64).**
- The headline names the project: "Applied 2 files to <project>."
- When the set is fully applied, the primary button is gone and the window closes by itself 1.5 s later.
- The main window then shows a notice card for 30 s: "Applied 2 files to <project>." with Undo and "Open review".
- The Review page row of that run keeps Undo while `undoableApplyId` is set.
- A part apply (state `partial`) keeps the window open.

### Point 10, the chips part

**State.** `ActivityRowView` (`apps/Aviary/Features/Activity/ActivityPage.swift`, 147 to 233) shows `TypeBadge`, `AgentBadge` (about 204 to 206) and a grey run line (156 to 162).

**Decision (C64).** Two chips after the time and kind: the agent kind (`RunsRowMapper.agentName`) with the agent's colour, and the session name (`RunTitle.title(agent:project:)` or the run's title). The grey run line goes.

### Point 21: Review in the "All agents" group

**State.** `SidebarPage` (`apps/Aviary/Features/Sidebar/SidebarView.swift`, 44 to 51) lists Dashboard, Runs, Review, Activity, Network, Images, Settings. The group switch (71 to 74) puts `.dashboard, .runs, .review` in `.work` and `.activity, .network` in `.allAgents`.

**Decision (C64).** `.review` moves to `.allAgents`. The case order already puts Review above Activity, so the "Work" group keeps Dashboard and Runs, and "All agents" reads Review, Activity, Network (and later Context and Memory, points 19 and 20). The doc comment at 42 to 43 changes with it.

### Stage 1 tasks

| Id | Package | Files | What | Tests | Kind | Tokens |
|---|---|---|---|---|---|---|
| F1 | `shared/AviaryKit` | new `Sources/AviaryKit/SignIn/TokenCapture.swift`, new `Tests/AviaryKitTests/TokenCaptureTests.swift`; read `apps/Aviary/Core/Sources/SignInSetup.swift` 30-44, 219-308, 519 | Move `SignInTokenReader` and a pty runner (`openpty`, at least 200 columns, output copied to a sink, token read, C51 end rule) into AviaryKit as public types. The app copy stays until F9 | Token read from split chunks; a wrapped token at 80 columns is not read (only the pty width is); end on status 0; end on token plus 1.5 s quiet with an injected clock; negative: no token text in any error or description; buffers zeroed | builder-boundary | M |
| F2 | `cli/aviary` | `ChoiceMenu.swift` (`run` 128-165, `frame` 117-122, `lines` 102-114), `Terminal/Forms.swift` (from 98), `Tests/.../ChoiceMenuTests.swift` | Collapse the menu to one line after a choice or Esc | Rendered bytes for a pick, an Esc and a wrapped title; a `nil` form writes nothing new | builder | S |
| F3 | `apps/Aviary` Features/Setup | `Features/Setup/SetupWindow.swift` (93-98, 255-262) | "Open Aviary" closes Setup | Build; a render check of the last step | builder | S |
| F4 | `apps/Aviary` DesignSystem | `DesignSystem/Colors.xcassets/RavenMark.imageset/` (new `raven-512.png`, `Contents.json`), `DesignSystem/Components/RavenMark.swift` | One 512 px raven made from `Resources/Brand/raven-2048.png` with `sips -Z 512` | Build; render at 64 pt on a 2x image and compare sharpness by eye in the render image | builder | S |
| F5 | `apps/Aviary/Core` | `Sources/ReviewModel.swift` (305-307, 532-556), new `Sources/AppliedNotice.swift`, `Tests/ReviewModelTests.swift` | Headline with the project name; `isFullyApplied`; `approveTitle` nil when nothing is pending; an `AppliedNotice` value (run, project, count, applyId) the window hands to the main window | Headline text; fully applied versus partial; no title at 0 pending | builder | S |
| F7 | `apps/Aviary` Features/Activity | `Features/Activity/ActivityPage.swift` (147-233) | Agent kind and session name chips | Build; render image of the Activity page from fixtures | builder | S |
| F11a | `daemon/aviaryd/Credentials` | `KeychainSecretStore.swift` (`KeychainScope` 10-58), `HostKeychainLink.swift` (95-103, 203-212, 294-298), their tests | With the owner's yes: `readsHostSignIn` (real root, or the exact preview root with the preview build flag). Without it: only the clearer message | Negative: an `AVIARY_ROOT` override, a temp root, a path with `..` or a symlink to the preview path, and a non-preview build never read; the secret prefix is unchanged | builder-boundary | M |
| F12 | `apps/Aviary` Features/Sidebar | `Features/Sidebar/SidebarView.swift` (42-51, 71-74); `Core/Tests/LaunchSurfaceTests.swift` only if it pins the groups | Review in the "All agents" group, above Activity | Build; sidebar render, expanded and collapsed | builder | S |
| F6 | `apps/Aviary` Features/Review | `Features/Review/ReviewWindow.swift` (`ReviewWindowRoot` 35-60, `outcomeView` 209-235, `bottomBar` 268-297), `Features/Review/ReviewPage.swift` (row Undo), `Features/Shell/RootView.swift` (notice card with `NoticeCard`) | Close after a full apply; the notice in the main window with Undo and "Open review"; Undo on the Review page row | Build; render images of the notice and the row | builder | M |
| F8 | `cli/aviary` | `SignInCommand.swift` (`store` 109-168), `SecretInput.swift` (`readLine` 19-37, `prompt` 41-58), `CredentialCommand.swift` (156), `SignInSupport` or `SignInServices` (1-75), tests | Capture with `TokenCapture`; robust paste: skip leading empty lines, join wrapped lines of the token's characters, stop at an empty line; `TCSANOW` instead of `TCSAFLUSH` | Negative: no token in output, logs or errors; a cut token fails the format check and stores nothing; piped input never reaches the command; paste with a leading newline and with a wrapped token stores the whole token | builder-boundary | M |
| F9 | `apps/Aviary/Core` | `Sources/SignInSetup.swift` (30-44, 219-308, 519), `Tests/SignInSetupTests.swift` | Use the AviaryKit types; delete the local copies | Existing sign-in tests pass unchanged | builder-boundary | S |
| F11b | `daemon/aviaryd/Daemon/Service` | `LiveServeServices.swift` (306-313, 621-631), `ServeSetup` if the build flag is passed there | Pass the preview fact to `KeychainScope` (owner's yes only) | A test daemon on a temp root still uses `RefusingHostKeychainReader` | builder-boundary | S |
| F10 | `cli/aviary` | `Run/RunCommand.swift` (463-540), `Run/RunSupport.swift` (`RunServices`), `SignInCommand.swift` (a reusable `signIn(agent:connection:context:services:)`), tests | Offer the sign-in on `credentialMissing` at a terminal, then retry `startRun` once | No terminal: old failure and status; no: old failure; yes and sign-in fails: old failure; yes and success: one retry only | builder | M |

Waves:

| Wave | Tasks |
|---|---|
| 1 | F1, F2, F3, F4, F5, F7, F11a, F12 |
| 2 | F6, F8, F9, F11b |
| 3 | F10 |

## Stage 2: mid fixes

### Point 1: Setup step 4 chooses the agent

**State.**
- `SetupWindow.actions()` (`apps/Aviary/Features/Setup/SetupWindow.swift`, 159 to 187) shows `SignInWayRows` and "Skip for now" for `.signIn`.
- `onChange(of: model.chosenAgentId)` (59 to 66) rebuilds the credentials model.
- In `apps/Aviary/Core/Sources/SetupModel.swift`, `chosenAgentId` and `selectedAgentId` (128 to 130) are set only when a base image is built (`buildSelectedBase`, 192 to 207). The step title is "Sign in to <name>" (415 to 455).

**Decision (C64).** Step 4 has its own agent picker with every agent in the catalog (`fallbackAgents`, 455, when the catalog is not read). It starts at the agent of step 3. Choosing an agent rebuilds the credentials model for it. Each agent shows a done mark once signed in, so the person can sign in to several agents before "Open Aviary".

### Point 9: Settings

**State.** `SettingsPage` (`apps/Aviary/Features/Settings/SettingsPage.swift`, 239 lines) stacks the sections; line 80 is `CredentialsSection(model: credentials)`. `CredentialsModel` (`apps/Aviary/Core/Sources/CredentialsModel.swift`, 329 lines) serves one agent, so only Claude Code ways show (screenshot 35).

**Decision (C64).** Settings gets tabs: General, Credentials, Network, Data. Credentials holds one collapsible group per catalog agent, each with its own `CredentialsModel`. The group of an agent with no stored way starts open.

### Point 7: network mode "Blocked"

**State.**
- Gateway: `ModeAllowlist` and `ModeOpen` (`gateway/internal/policy/policy.go`, 24 to 25), validated at 188 and 501, branched at 248, 313, 319 and 411; `HostMayBeAllowed` at 452.
- Daemon: `GatewayModeRules` (`daemon/aviaryd/Gateway/RunGateway.swift`, 19 to 33) holds the agent's rules per mode. `push(setMode:)` (663 to 700) orders the push and fails closed. `GatewayWire.swift:170` has `case allowlist`.
- Shared: `NetworkMode { allowlist, open }` (`shared/AviaryKit/Sources/AviaryKit/Models/Run.swift`, 35 to 37).
- `setNetworkMode` writes a "Network mode" event (`LiveServeServices.swift`, about 935 to 962).

**Decision (C65, XPC 29).**
- A third mode, `blocked`. Only the rules whose ids are in the run's agent rules (sent with set-mode as `agentRules`) match: the agent reaches its own model API hosts and nothing else.
- User and project rules, bypass hosts (`GatewayBypass.swift`) and Allow pushes are refused while blocked. The DNS proxy answers only the agent's hosts (owner decision 5).
- Config `network.mode` accepts `blocked`.
- The app names it "Blocked: only <agent>'s own service".
- Leaving `blocked` restores the rules that were in force before.
- An unknown mode from an older or newer peer reads as absent and the gateway keeps its mode.

### Point 8: permission mode

**State.**
- `claude-code.json` passes `--dangerously-skip-permissions` for skip (`launch.skipPermissionsArgs`), and `codex.json` passes `--ask-for-approval never` (lines 13 and 22).
- The default is `("skipPermissions", .bool(false))` (`daemon/aviaryd/Config/Defaults/BuiltInDefaults.swift:158`).
- The panel offers `[.ask, .skip]` (`apps/Aviary/Core/Sources/SessionSettings.swift`, 194 to 198), with "Applies at the next start of the agent" (line 25).
- `setAgentPermissions` (`LiveServeServices.swift`, 964 to 1000) writes the project file and refuses `acceptEdits`.
- Screenshot 34: the panel says "Allow all" while the agent's footer says "accept edits on". The panel shows the value for the next start, not the mode the agent started with. The agent's own mode can also change with shift+tab, and nothing reports it back.

**What is feasible, honestly (to verify in spike S8):**

| Agent | Read the live mode | Set the mode live |
|---|---|---|
| Claude Code | Each hook input carries `permission_mode`. A hook can report it, but only at the next hook (next tool use or prompt), not at once | Best effort: type shift+tab (`ESC [ Z`) into the agent's terminal while it is idle, then confirm at the next hook. Bypass is in the cycle only if the session started with `--dangerously-skip-permissions` |
| Codex | No hook reports the mode | No outside setter. Stays "applies at the next start" |

**Decision (C66).**
- Tier 1 (build now): the default becomes Allow all (`skipPermissions` true; the owner asked for it). The panel shows two facts: "Started with: <mode>" and "Next start: <mode>". It never claims the agent's live mode, and a note says the agent can change its own mode with shift+tab. `RunSummary` gets `startPermissionMode`, recorded at launch (XPC 29).
- Tier 2 (only with the owner's yes, after S8): a guest hook `aviary-guest hook report-mode` sends the mode (guest protocol 8). The daemon writes a "Permission mode" event and a live `RunSummary.permissionMode`. A change in the panel sends shift+tab presses while the agent is idle, then checks the result at the next hook.

### Point 13: Run Network tab hover

**State.** `RunNetworkTab` (`apps/Aviary/Features/Runs/RunNetworkTab.swift`) keeps `selection` (11) and moves the map on change (48 to 51). `NetworkTable` (`apps/Aviary/DesignSystem/Components/NetworkTable.swift`, from 77) has selection, no hover. `NetworkMapSection` (`apps/Aviary/Features/Runs/NetworkMapSection.swift`) draws rings (69) and `lookAtRows` (99).

**Decision (C64).** Hovering a row highlights it and rings its place on the map without moving the map. Leaving the row removes the ring. A click still selects and moves the map.

### Point 10: Activity as Timeline

**State.** The Timeline uses `EventRowMapper.content` (`apps/Aviary/Features/Runs/RunTimelineTab.swift`, 32 and 40) and opens `RunEventDetail` on click. Activity has its own `ActivityRowView`.

**Decision (C64).** Activity rows use the same row content and the same detail on click, with the two chips of F7 added. The day headers and the load-more stay.

### Stage 2 tasks

| Id | Package | Files | What | Tests | Kind | Tokens |
|---|---|---|---|---|---|---|
| G1 | `apps/Aviary/Core` | `Sources/SetupModel.swift` (128-130, 188, 192-207, 415-455), `Tests/SetupModelTests.swift` | `signInAgentId` separate from the base agent; agent list for step 4; done marks per agent | Picks start at the step 3 agent; switching rebuilds; done marks | builder | M |
| G3 | `apps/Aviary/Core` | `Sources/CredentialsModel.swift`, new `Sources/CredentialsGroups.swift`, `Tests/CredentialsModelTests.swift` | One model per catalog agent; which group starts open | Order, open state, a catalog read failure | builder | M |
| N1 | `gateway` | `internal/policy/policy.go` (24-25, 188, 248, 313, 319, 411, 452, 501), `internal/policy/policy_test.go`, the set-mode control handler that validates `mode`, the DNS answer check | Mode `blocked` | Negative: a user rule, a project rule, a bypass host, an Allow push and a DNS query for another host are refused; leaving `blocked` restores the earlier rules; unknown mode refused | builder-boundary | L |
| N2 | `shared/AviaryKit` | `Models/Run.swift` (35-37), `XPC/ProtocolVersion.swift`, `XPC/RunTypes.swift` (`startPermissionMode`), `XPC/AviaryDaemonProtocol.swift` | XPC 29: `NetworkMode.blocked`; `RunSummary.startPermissionMode` | An old reply decodes; an unknown mode reads as absent | builder | S |
| N3 | `daemon/aviaryd/Config` | `schemas/defs-v1.schema.json`, `Config/Generated/SchemaChecks.swift`, `Meaning/ContradictionChecks.swift`, `Defaults/BuiltInDefaults.swift` (158) | `network.mode` accepts `blocked`; default `skipPermissions` true | Schema accept and refuse; default value; contradiction checks with `open` | builder | S |
| G5 | `apps/Aviary` DesignSystem | `Components/NetworkTable.swift` (from 77) | A hover callback per row and a hover highlight | Gallery render | builder | S |
| G6 | `apps/Aviary` Features/Activity | `Features/Activity/ActivityPage.swift`, `Core/Sources/ActivityModel.swift` only if the row data needs it (then it is a second task) | Activity rows reuse `EventRowMapper.content` and `RunEventDetail` | Build; render image | builder | M |
| G2 | `apps/Aviary` Features/Setup | `Features/Setup/SetupWindow.swift` (59-66, 159-187) | Step 4 agent picker | Render of step 4 with two agents | builder | S |
| G4 | `apps/Aviary` Features/Settings | `SettingsPage.swift` (80-81), `CredentialsSection.swift`, `SignInTerminal.swift` if the agent is passed through | Tabs and one collapsible group per agent | Render of each tab | builder | M |
| N4 | `daemon/aviaryd/Gateway` | `RunGateway.swift` (19-33, 153, 663-700), `GatewayWire.swift` (170), `GatewayBypass.swift`, `AllowRules.swift`, tests | `blocked` sends only the agent's rule ids; Allow refused while blocked; order and fail closed kept | Negative: a push that fails leaves the gateway blocked, never open; Allow while blocked is refused with a clear message | builder-boundary | M |
| N6 | `apps/Aviary/Core` | `Sources/SessionSettings.swift` (25, 175-179, 194-198), `Sources/RunSettingsModel.swift`, tests | The "Blocked" option; "Started with" and "Next start" texts | Texts per mode; `blocked` offered | builder | S |
| N5 | `daemon/aviaryd/Daemon/Service` | `LiveServeServices.swift` (935-1000) | `setNetworkMode` accepts `blocked` and writes its event; `openModeFixesPermissions` unchanged. The launch record of `startPermissionMode` is P1 | Event text; refusal of an unknown mode | builder | S |
| G5b | `apps/Aviary` Features/Runs | `RunNetworkTab.swift` (11, 32, 48-51, 92-94), `NetworkMapSection.swift` (69, 81-99) | Hover rings a place without moving the map | Render with a hovered row | builder | S |
| P1 | `daemon/aviaryd/Runs` | `RunParts.swift` (36, 168, 192-202), `LiveRunParts.swift` (691), the run record writer | Record `startPermissionMode` at launch and return it in `RunSummary` | Recorded for ask and skip; absent for an old run | builder | S |
| N7 | `apps/Aviary` Features/Runs | `SessionSettingsView.swift` (149, 184-231) | Picker shows Blocked; the two permission facts | Render of the panel per mode | builder | S |

Waves:

| Wave | Tasks |
|---|---|
| 4 | G1, G3, N1, N2, N3, G5, G6 |
| 5 | G2, G4, N4, N6, N5, G5b, P1 |
| 6 | N7 |

Tier 2 of point 8 (only with the owner's yes, after spike S8):

| Id | Package | Files | What | Tests | Kind | Tokens |
|---|---|---|---|---|---|---|
| P2 | `guest/linux` | `internal/hook/` (new `reportmode.go`), `cmd/aviary-guest/main.go`, `internal/proto/events.go`, tests | `aviary-guest hook report-mode` reads `permission_mode` from the hook input and sends it; guest protocol 8 | Negative: an unknown mode, a long value and a missing field send nothing; the hook never blocks the agent | builder-boundary | M |
| P3 | `daemon/aviaryd/VM` | the guest message reader, the event writer, `RunSummary.permissionMode` | Receive the mode, write a "Permission mode" event, keep the live value | Negative: a message from a stopped run is ignored; values outside the enum are refused | builder-boundary | M |
| P4 | `daemon/aviaryd/Runs` | the terminal input path, `setAgentPermissions` in `LiveServeServices.swift` (964-1000) as a separate small task | Live set: only `ESC [ Z`, only while idle, at most 3 presses, then check at the next hook | Negative: never while a turn runs; never other bytes; Codex refused with "applies at next start" | builder-boundary | M |

Spike S8 (managing session, VM): confirm `permission_mode` in the hook input of the Claude Code version in the base image; confirm the shift+tab cycle with and without the skip flag; confirm the idle signal. Record the result in this plan.

## Stage 3: large changes

### Point 12: newest 20, load more, and the empty map

**Cause of the empty map.**
- On the all-runs Network page, map dots come only from the event attribute `address` (`NetworkMapModel.place(of:)`, `apps/Aviary/Core/Sources/NetworkMap.swift` 112 to 117; `connections(from events:)` 125 to 138; `summarize` 170 to 190).
- HTTP exchange events carry protocol, method, status, bytes, host, path and `connectionId`, but no `address` (`RecordSink.exchangeEvent`, `daemon/aviaryd/Gateway/RecordSink.swift` 823 to 855). All the `api.anthropic.com` traffic is of this kind.
- `connectionEvent` (881 to 925) adds `address` (921) but returns nil for an inspected connection that received bytes (about 900), so those events are not written.
- Requests blocked before a dial have no address at all.
- The run Network tab joins the daemon's `networkDestinations(run:)` (`daemon/aviaryd/Storage/EventQueries.swift` 171 to 205, from the `connections` table). The page does not (`AllNetworkModel.rebuild`, `apps/Aviary/Core/Sources/AllNetworkModel.swift` 128 to 143). So all 25 rows were "without a place".

**Decision (C67, XPC 30).**
- The daemon fills `address` on network events at query time. Where an event has `connectionId` and no `address`, it reads `connections.address` for (`runId`, `id`) in one extra query per page (`connections` has `runId`, `id` and `address`; `Migration0001.swift` 166). Old data gains places too, and the gateway write path does not change.
- A new call, `networkHosts`, returns host rows, newest first, 20 per page with a cursor. Each row has the host, runs, requests, blocked count, bytes up and down, first and last time, 24 time buckets for the mini timeline, and its public addresses.
- `AllEventsRequest` gets an optional `host` filter for the detail modal.
- The map shows only the places of the rows on screen.
- Requests blocked before a connection stay without a place, and the page says so in one line: "N blocked requests have no place: they were refused before any connection."

### Point 11: host rows, hover and modal

**Decision (C64, C67).**
- Each host row shows a mini timeline (the 24 buckets), requests, blocked count, and bytes down and up.
- Hovering a row rings its places on the map.
- A click opens a sheet with the map of that host's places and the host's requests in full detail (the Timeline row content and `RunEventDetail`). The list loads 50 more when scrolled to the end, using the `host` filter.

### Point 14: apply during a run

**State.** C21 (`docs/v1-amendments.md`, 482 to 488) rules that the live change set is read-only and "cannot be applied or discarded before the run ends". C50 (1086) left "applying anything during a run" out. `ReviewModel.canApply` returns false while `isLive` (294 to 299), and the text says "They can be applied when the run ends." (286). The window hides Apply and Discard for a live set (`ReviewWindow.swift`, 273 to 296).

**Option B (recommended now, C64 only).** Keep C21. The Review window shows a disabled Apply with the reason: "This run is still going. Stop it to apply its changes." It adds a "Stop run and review" button that stops the run and reopens the window on the final set.

**Option A (C68, owner's yes).**
- Apply is allowed only at a turn end, while the agent is idle, on the live set of that turn end.
- After the apply, the applied content becomes the base of those paths, so later turns diff against it and the final apply sees no false conflict.
- Undo of a mid-run apply restores the project files only.
- Discard stays refused during a run.

Risks: a race with the agent's next turn (the apply must lock out a new turn start or refuse), and the base change in the apply engine.

### Point 15: live changes in Review

**State.** `ReviewListModel.refresh(runs:)` (`apps/Aviary/Core/Sources/ReviewListModel.swift`, 119 to 140) filters out active runs (126).

**Decision (C64).** The Review list shows running runs that have a live set, in a "Live" group at the top, with "Changes so far (turn N)". Opening one opens the read-only window of option B, or the apply of option A.

### Stage 3 tasks

| Id | Package | Files | What | Tests | Kind | Tokens |
|---|---|---|---|---|---|---|
| M1 | `daemon/aviaryd/Storage` | `AllEventQueries.swift` (`allEventsPage` 78-130), `EventQueries.swift` (the per-run events page), new `NetworkAddressFill.swift`, tests | Fill `address` from `connections` for events with `connectionId` and no `address` | Exchange event gains the address; a blocked event without connection stays without; another run's connection never fills it; one extra query per page | builder | M |
| M2 | `shared/AviaryKit` | `XPC/AllEventsTypes.swift` (`AllEventsRequest` 9-40), new `XPC/NetworkHostTypes.swift`, `XPC/ProtocolVersion.swift`, `XPC/AviaryDaemonProtocol.swift`, `XPC/XPCInterface.swift` | XPC 30: `host` filter; `networkHosts(request)` with rows and cursor | Old request decodes; limits on host length and page size | builder | S |
| L1 | `apps/Aviary/Core` | `Sources/ReviewListModel.swift` (119-140, 198-220), `Sources/ReviewModel.swift` (276-299), tests | Live group in the list; option B texts | Running run with a live set listed; without, not listed | builder | S |
| M3 | `daemon/aviaryd/Storage` | new `NetworkHostQueries.swift`, `AllEventQueries.swift` (the `host` condition in `rangeConditions`), tests; `Schema/Migration0009.swift` only if `EXPLAIN` shows a full scan | Host rows: counts, bytes, 24 buckets, addresses, cursor; the `host` filter of `allEventsPage` | Two runs, one host; paging; bucket edges; private addresses left out | builder | M |
| L2 | `apps/Aviary` Features/Review | `ReviewWindow.swift` (268-297), `ReviewPage.swift` | Disabled Apply with the reason; "Stop run and review"; Live group on the page | Render of the live window and the page | builder | S |
| M4 | `daemon/aviaryd/Daemon/Service` | `DaemonAPI.swift` (1365 and a new handler), `EventRequests.swift` (27), `ServeTypes.swift` (436-440), `LiveServeServices.swift` (128) | Wire `networkHosts` and the `host` filter | Request validation; a too-long host refused | builder | S |
| M5 | `apps/Aviary/Core` | `Sources/AllNetworkModel.swift` (42-200), `Sources/NetworkMap.swift` (81, 141-190), new `Sources/HostRequestsModel.swift`, tests | Pages of 20 hosts with load-more; map from visible rows; host request pages of 50; the "no place" line | Paging; map follows visible rows; the line counts only blocked requests without a connection | builder | M |
| M6 | `apps/Aviary` Features/AllNetwork | `AllNetworkPage.swift` (191 lines), new `HostRow.swift` | Rows with mini timeline and bytes; hover rings places | Render with fixtures | builder | M |
| M7 | `apps/Aviary` Features/AllNetwork | new `HostDetailSheet.swift`, `AllNetworkPage.swift` only for the sheet hook (after M6) | The modal: map, requests in full detail, load more on scroll | Render of the sheet | builder | M |

Option A tasks (only with the owner's yes):

| Id | Package | Files | What | Tests | Kind | Tokens |
|---|---|---|---|---|---|---|
| A1 | `daemon/aviaryd/Changes` | the apply engine entry, the base store, tests | Apply a live set at a turn end; move the base of applied paths | Negative: a set older than the last turn end is refused; a path the agent changed after the turn end is refused; the final set shows no false conflict; Undo restores only the project | builder-boundary | L |
| A2 | `daemon/aviaryd/Runs` | `ActMark.swift` turn end, the turn start gate | Hold the next turn start while a mid-run apply runs, or refuse the apply when a turn started | Negative: a turn that starts during the apply is held, never interleaved | builder-boundary | M |
| A3 | `shared/AviaryKit` | `XPC/ChangeTypes.swift`, `XPC/ProtocolVersion.swift` | XPC 31: `ChangeSet.applicableLive`, the turn id in the apply request | Old reply decodes | builder | S |
| A4 | `apps/Aviary/Core` | `Sources/ReviewModel.swift` (276-299, 332-347), tests | Enable apply on an applicable live set, with the warning text | `canApply` per state | builder | S |

Waves:

| Wave | Tasks |
|---|---|
| 7 | M1, M2, L1 |
| 8 | M3, L2 |
| 9 | M4, M5 |
| 10 | M6 |
| 11 | M7 |
| 12 (option A) | A1, A3 |
| 13 (option A) | A2, A4 |

M1 alone already fixes the empty map for exchange events. It is the first task of stage 3 and may move to wave 1 if the managing session wants the map fixed early (it touches no file of stages 1 and 2).

## Stage 4: the owner's points 17 to 20 (large, last)

Stage 4 starts only after the owner has answered decisions 6 to 9. Each point below ends with its own decisions.

### Point 17: model "Auto"

**What exists.**
- The model is a start argument: `launch.modelArgs` (`--model {model}`) and the closed list `launch.models` in `apps/Aviary/Resources/agents/claude-code.json` (17 to 19). Codex has an empty `models` list (`codex.json`, 26). Model and effort per run and per project: C33 and C37 (`StartRunRequest.model` and `.effort`, `shared/AviaryKit/Sources/AviaryKit/XPC/RunTypes.swift`, 46 to 48).
- The auto frame (`docs/plans/context-plan.md`, section 10, parts B to D; C45) has the key `auto.model` with `off` and `suggest`. Stage 4 ruling A1 (`docs/plans/context-stage4-plan.md`) refuses `auto.model = apply` "until those domains have rules". No model rule exists.
- The local model: `LocalModelRanker` (`daemon/aviaryd/Daemon/Service/LocalModelRanker.swift`), called through `AdviceRanker.swift` and `LiveAdvice.swift`, set up in `LiveServeServices.swift` (577). It only orders suggestions the rules gave (A2), with a prompt of at most 2000 bytes of names and numbers (A3), an 8 s limit and a fall back to the rules (A4). ADV-0: a 4096-token window, about 0.5 s a call after the first, available on this Mac.
- The task text: `aviary <agent> run --prompt <words>` exists (`cli/aviary/Run/RunCommand.swift`, 249 to 305), but the CLI sends the prompt as the agent's last argument (283 to 285), so the daemon cannot tell it apart. Context plan grant P4 lets the advisor read the task text typed on the host. Runs start from the CLI; the app has no new-run sheet.

**What is missing.**
- The prompt as its own field, so the advisor can read it.
- Model rules: the candidates (the definition's `models`, limited to the account's model list when known) and a rule pick from the project's history (model, effort, tokens, finished or not).
- A local-model pick among the candidates from the task text. The `@Generable` enum of ADV-1 is fixed at build time; a list read from the definition needs a dynamic schema (spike S17).
- The `apply` level for `auto.model`, at start only.

**Design (C69).**
- `run.agent.model` accepts `auto`. With `auto`, at start the daemon makes the candidates and the rule pick. If a prompt is given and `auto.provider = local-model`, the model on this Mac picks one candidate from the first 2000 bytes of the prompt. Anything else falls back to the rule pick. Without history and without a prompt, the pick is the definition's first model.
- The run starts with the pick. An `advisor` event (domain `model`, result `applied`) says which model and why, with no prompt text in the event (part E).
- The model never changes inside a run (part C).
- The app's model picker gets "Auto (chosen on this Mac)". `aviary <agent> run --model auto --prompt ...` works the same way. An agent with an empty `models` list (Codex today) does not offer Auto.
- The prompt never leaves the Mac except as the agent's own first prompt, as today.

**Owner decisions.** Decision 6. Also: may Auto pick a costlier model than the project's last one? Recommended: Auto picks only among models at or below the project's default cost class, unless he allows more.

**Spike S17** (managing session): a dynamic schema with `FoundationModels` (`DynamicGenerationSchema` or a `String` guided to a closed list) on this Mac; the time of one pick; how well 10 sample prompts are sorted.

### Point 18: context size "Auto", examined

**What exists.**
- `run.context.size`: `auto` or 100000 to 1000000 tokens (C45, `StartRunRequest.contextSize`, `RunTypes.swift`, 66 to 69). For Claude Code it becomes `--autocompact {size}` (`claude-code.json`, `context.sizeArgs` and `sizeRange`). Today `auto` means "pass nothing; the agent's own default".
- The window is a property of the model entry: 200000 for `*`, 1000000 for `*[1m]` (`context.windows`). It is not a second control (ruling X5).
- `auto.context = apply` already sets the size of a new run from the rules on the last completed run of the same project and agent (C50, ruling B1), at start only, level R, with undo (B5). The control does not show this.
- Codex has no `context` keys in its definition, so it has no size control.

**What "Auto" could mean, per agent.**

| Meaning | Claude Code | Codex | Feasible | Recommended |
|---|---|---|---|---|
| The compaction size picked by Aviary from the last run | Yes, built (C50) | No control | Yes | Yes: show it as a choice |
| The window (200k or 1M) picked per run | Only by picking the `[1m]` model entry | No | Yes, as part of model Auto (point 17) | No: a larger window costs more per request, and the gain shows only in long runs |
| A size that changes during a run | No: a start argument | No | No | No |

**Recommendation (C70).** No new mechanism. The size control gets three choices: "Agent default" (today's `auto`), "Aviary decides (from the last run)" (writes `auto.context = apply` at the project level and leaves the size at `auto`), and a number. The help text says the size holds from the next start. Codex shows "Not available for this agent".

### Point 19: Mac MCP servers in the VM, and a Context page

**What exists.**
- C46: `run.agent.mcp.allow` keeps named servers of the project's `.mcp.json` (read on the Mac, bounded and strictly parsed: `daemon/aviaryd/Runs/McpConfig.swift`) and sends them as `/home/agent/.aviary/mcp.json`. Claude Code gets `--strict-mcp-config --mcp-config={file}` (`context.mcpArgs`).
- C49: the root-owned managed settings file adds `allowedMcpServers`, so the agent cannot widen the list.
- `importFromHost` copies `~/.claude/CLAUDE.md`, `settings.json`, `commands`, `agents` and `skills`, not `~/.claude.json`, where Claude Code keeps the person's own MCP servers. Codex keeps them in `~/.codex/config.toml`. So no MCP server of the Mac reaches the VM today.
- A server in the VM can only reach hosts the gateway allows. The VM cannot reach the Mac's own loopback.
- Credentials never enter the VM: the gateway injects them into requests to declared hosts (C48, C53).
- The run page has a Context tab (rulings X1 to X12). There is no all-agents Context page.

**Design (C71).**
- **Sources.** The project's `.mcp.json` (as today), and with the owner's yes (decision 8a) the `mcpServers` part of `~/.claude.json` and the `mcp_servers` tables of `~/.codex/config.toml`. Each file is read with the C46 limits. Only the server entries are kept in memory; nothing else of either file is kept, logged or shown.
- **Ways, per server** (key `mcp.servers`, level G, with a per-project override):
  - `off` (default): the server stays on the Mac.
  - `copy`: the server's entry goes into the VM and runs there. Only for stdio servers whose program exists in the base image (`npx`, `uvx`, or a path in the image). Its hosts must be listed and become run rules. A secret in its environment enters the VM only with decision 8b; otherwise the start is refused for that server with a plain note.
  - `connect`: the VM connects to the server. For a remote URL (HTTP or SSE), the entry becomes a URL entry, its host becomes a run rule, and any header secret becomes an Aviary credential that the gateway injects (no secret in the VM). For a server on the Mac's loopback (decision 8c), the gateway exposes one VM-side address that forwards to `127.0.0.1:<port>` on the Mac, only for ports of `connect` servers, HTTP only, and records each exchange.
- **The mode for MCP.** A fourth network mode `agent-mcp`, shown as "Agent and its MCP servers only". It is `blocked` (point 7) plus the hosts and the Mac forwards of the run's `copy` and `connect` servers, nothing else.
- **The Context page.** A sidebar page after Network, in the "All agents" group:
  - **Defaults:** the default context size (point 18) and `auto.context`, per agent.
  - **MCP servers:** one row per server with its source, transport, way, hosts, and whether it has a secret (never the value).
  - **Per project:** the overrides.

**Boundary work.** The host config reader (untrusted input, account files), MCP credentials, the gateway rules and the loopback forward, the mode `agent-mcp`. All builder-boundary with negative tests and an independent review.

**Owner decisions.** Decision 8 (a, b, c). Also: should `copy` be allowed at all in the first version? Recommended: build `connect` first (no secret in the VM, no program needed in the image) and `copy` second.

**Spike S19** (managing session, read-only on fixtures, never on the real files): the shape of `mcpServers` in Claude Code's user config and of Codex's `mcp_servers`; which stdio launchers the base image holds; whether Claude Code accepts `type: "http"` entries with headers in `--mcp-config`.

### Point 20: the Memory page and memory links

**What memory Aviary has today.**

| Memory | Where | Who writes it | What Aviary shows |
|---|---|---|---|
| Project memory (`CLAUDE.md`, `CLAUDE.local.md`; Codex `AGENTS.md`) | The project's folder; in the VM it is the workspace copy | The person, and the agent in a run | Changes and Review, like any file |
| User memory (`~/.claude/CLAUDE.md`) | The Mac; copied into the VM at start (`importFromHost`) | The person on the Mac; the agent writes only its VM copy, which is lost | The Context tab while running (C49) |
| Auto memory (`~/.claude/projects/<path>/memory/`) and todos | In the VM; kept between runs of one project and one agent in `<data>/projects/<project>/agent-state/<agent>/state.bin` (`persist`, ruling T15; `daemon/aviaryd/Workspace/AgentStateStore.swift`) | The agent | The Memory tab (writes seen in tool calls, `apps/Aviary/Core/Sources/MemoryTab.swift`), the Context tab while running |
| Codex sessions (`~/.codex/sessions`) | The same sealed state file | The agent | Nothing |

The state file is sealed: "The Mac never unpacks it" (`AgentStateStore.swift`, 7 to 9). So no page can show a project's auto memory today unless a run of it is running.

**What a link could mean.**

| Way | How it works | Risk | Recommended |
|---|---|---|---|
| Live shared folder | One Mac folder mounted into every linked VM | Breaks run isolation and review; two agents write at once; a bad memory reaches every project at once | No |
| Copy at start (snapshot) | At start, Aviary writes the linked memory as read-only files into the VM and adds one import line to the agent's memory | Stale until the next start | Yes, for reading |
| Sync back after a run | Memory writes of an ended run become proposals for the linked memory, approved by the person, like Review | Needs a review step, and conflicts | Yes, through proposals only |

**Design (C72).**
- A link joins two or more pairs of (project, agent), or two projects for all agents (also agents that have not run there yet). Each link owns one **notebook**: plain Markdown files that Aviary keeps on the Mac (`<data>/memory/<link-id>/`, mode 0600), outside any agent's sealed state.
- At start, each run of a linked pair gets the notebook as read-only files in the VM. For Claude Code, one line `@/etc/claude-code/aviary-memory.md` goes in the managed memory. For Codex, a section goes in its `AGENTS.md` in the agent's home. The copy is capped (32 KiB; a larger notebook is cut with a note) and counted in the fixed overhead (X3).
- After a run ends, its memory writes (the Memory tab's data) are offered as **proposals** to the notebooks of its links. The Memory page shows them like the Review page: a diff, Approve, Discard, Undo. Nothing changes a notebook without the person's approval.
- To show a project's auto memory without a running run, the daemon gets a reader of the sealed state that lists and reads only the entries under the agent's memory paths (from the definition's `context.files`), in memory only, by record, never by writing guest paths to the Mac. It is untrusted input.
- **The Memory page.** A sidebar page after Context: one row per project and agent with its memory files, sizes and last write; links; open proposals.

**Risks.**
- Prompt injection spreads: an agent that read hostile content can write it to memory, and a link copies it into other projects. Proposals and their review are the guard.
- Data crosses projects: memory of client A can reach client B. A cross-project link needs its own confirmation that names both projects.
- Secrets in memory: a proposal that holds a token-like string is marked and needs a second confirmation.
- Size: every linked file adds to each request (fixed overhead).
- Format: agents keep memory in different files; the notebook is plain Markdown, and each agent gets it in its own way.

**Owner decisions.** Decision 9. Also: should a project link include agents that never ran in that project? The owner asked for it; it means the notebook is offered at their first run.

### Point 21

See stage 1 (task F12).

### Stage 4 tasks

| Id | Package | Files | What | Tests | Kind | Tokens |
|---|---|---|---|---|---|---|
| H1 | `shared/AviaryKit` | `XPC/RunTypes.swift` (`prompt`, model `auto`), `XPC/AdviceTypes.swift` (domain `model`), `XPC/ProtocolVersion.swift`, `XPC/AviaryDaemonProtocol.swift` | XPC 32 | Old request decodes; prompt size limit | builder | S |
| H2 | `daemon/aviaryd/Config` | `schemas/defs-v1.schema.json`, `Config/Generated/SchemaChecks.swift`, `Meaning/ContradictionChecks.swift` | `run.agent.model` accepts `auto`; `auto.model = apply` accepted; refused for an agent with no `models` | Schema accept and refuse | builder | S |
| H5 | `daemon/aviaryd/Images` | `AgentDefinition.swift` (parse checks), `apps/Aviary/Resources/agents/claude-code.json`, `codex.json` | A `launch.promptArgs` key so the prompt is passed after `--` or as the definition says | Negative: a prompt that starts with `-` never becomes an option | builder | S |
| I1 | `apps/Aviary/Core` | `Sources/SessionSettings.swift`, `Sources/RunSettingsModel.swift`, tests | The three size choices; the Codex note | Choice maps to the right keys | builder | S |
| K1 | `daemon/aviaryd/Workspace` | `AgentStateStore.swift`, new `AgentStateMemoryReader.swift`, tests | Read only the memory entries of a sealed state, in memory | Negative: a path outside the memory paths, `..`, an absolute path, a huge record, a bad hash: refused; nothing is written to disk | builder-boundary | M |
| K2 | `daemon/aviaryd/Storage` | new `Schema/Migration0009.swift` (or 0010), `Schema/SchemaVersion.swift`, new `MemoryLinkQueries.swift`, tests | `memory_links`, `memory_proposals` | Migration keeps every row; link of 2 and of 3 pairs | builder | M |
| J5 | `gateway` | `internal/policy/policy.go`, the set-mode handler, a new loopback forward in the proxy, tests | Mode `agent-mcp`; the Mac loopback forward for listed ports | Negative: an unlisted port, a non-HTTP stream, a host outside the MCP list: refused; leaving the mode restores the earlier rules | builder-boundary | L |
| H3 | `daemon/aviaryd/Daemon/Service` | new `ModelRules.swift`, `LiveAdvice.swift`, `AdviceRanker.swift`, `LocalModelRanker.swift`, tests | Model candidates, the rule pick, the local pick from the prompt (after S17) | Falls back on error, timeout, unknown answer; never picks outside the candidates; no prompt text in events | builder | M |
| J1 | `daemon/aviaryd/Config` | `schemas/defs-v1.schema.json`, `Config/Generated/SchemaChecks.swift`, `Meaning/McpChecks.swift` | `mcp.servers` with way `off`, `copy`, `connect`; mode `agent-mcp` | Schema accept and refuse; names as C46 | builder | S |
| I2 | `apps/Aviary` Features/Runs | `SessionSettingsView.swift` (the size control) | The three choices in the panel | Render | builder | S |
| J6 | `shared/AviaryKit` | new `XPC/McpTypes.swift`, `Models/Run.swift` (`agentMcp`), `XPC/ProtocolVersion.swift`, `XPC/AviaryDaemonProtocol.swift`, `XPC/XPCInterface.swift` | XPC 33: `mcpServers`, `setMcpServerWay` | Old reply decodes; unknown way reads as absent | builder | S |
| H4 | `daemon/aviaryd/Runs` | `RunCoordinator.swift` (`startRun`), `LiveRunParts.swift` (691 area), `RunParts.swift` | Resolve Auto before launch; the `applied` event; pass the prompt by `promptArgs` | Pick used; fall back used; resume keeps the earlier model | builder-boundary | M |
| J2 | `daemon/aviaryd/Runs` | new `HostMcpReader.swift`, `McpConfig.swift`, tests | Read the Mac's MCP entries (after decision 8a); render `copy` and `connect` entries | Negative: an oversized file, duplicate keys, deep nesting, a link file, a secret field: never logged, never quoted; a `connect` header becomes a placeholder | builder-boundary | M |
| J3 | `daemon/aviaryd/Credentials` | the credential kinds, `KeychainSecretStore.swift` users, tests | MCP header credentials (gateway-injected) and, with decision 8b, VM env secrets marked "visible to the agent" | Negative: a header secret never reaches the guest; an env secret is refused without the person's flag | builder-boundary | M |
| K3 | `shared/AviaryKit` | new `XPC/MemoryTypes.swift`, `XPC/ProtocolVersion.swift`, `XPC/AviaryDaemonProtocol.swift`, `XPC/XPCInterface.swift` | XPC 34: `memoryOverview`, `readMemoryFile`, `memoryLinks`, `setMemoryLink`, `memoryProposals`, `decideMemoryProposal` | Old reply decodes; limits | builder | S |
| H6 | `apps/Aviary/Core` | `Sources/SessionSettings.swift` (`modelOptions` 79-96), tests | "Auto (chosen on this Mac)" in the picker, hidden for agents without `models` | Options per agent | builder | S |
| H8 | `cli/aviary` | `Run/RunCommand.swift` (249-305), `Run/RunSupport.swift`, tests | `--model auto`; send the prompt as its own field | Prompt rules kept; `--model auto` refused for Codex | builder | S |
| J4 | `daemon/aviaryd/Gateway` | `RunGateway.swift` (`GatewayModeRules`, `push(setMode:)`), `GatewayWire.swift`, tests | `agent-mcp` rule set from the run's MCP servers | Negative: a failed push stays closed; an MCP host is not reachable in `blocked` | builder-boundary | M |
| J7 | `daemon/aviaryd/Daemon/Service` | `LiveServeServices.swift`, `DaemonAPI.swift`, `ServeTypes.swift` | Wire the MCP calls and the mode | Request checks | builder | S |
| K5 | `daemon/aviaryd/Runs` | `LiveRunParts.swift`, `RunParts.swift` (home files), `ManagedRunSettings.swift` | The notebook copy and the import line at start, capped | Negative: the copy is read-only for the agent; cap holds; no notebook without a link | builder-boundary | M |
| J8 | `apps/Aviary/Core` | new `Sources/ContextPageModel.swift`, `Sources/DaemonClient.swift` (MCP calls), tests | Defaults, servers, overrides | Rows per source; way changes | builder | M |
| J10 | `cli/aviary` | new `McpCommand.swift`, `Aviary.swift` (subcommand list), tests | `aviary mcp list`, `aviary mcp set <name> --way` | Output; refusal texts | builder | S |
| K4 | `daemon/aviaryd/Daemon/Service` | `LiveServeServices.swift`, `DaemonAPI.swift`, `ServeTypes.swift` | Wire the memory calls | Request checks | builder | S |
| K6 | `daemon/aviaryd/Workspace` | new `MemoryNotebook.swift`, new `MemoryProposals.swift`, tests | The notebook files and proposals from an ended run's memory writes | Negative: a proposal path outside the notebook refused; token-like text marked; approve and undo | builder-boundary | M |
| J9 | `apps/Aviary` Features | new `Features/Context/ContextPage.swift`, `Features/Sidebar/SidebarView.swift` (case `context`), `Features/Shell/RootView.swift` (189 area) | The Context page | Render | builder | M |
| K7 | `apps/Aviary/Core` | new `Sources/MemoryPageModel.swift`, `Sources/DaemonClient.swift` (memory calls), tests | Rows, links, proposals, like `ReviewListModel` | Grouping; proposal states | builder | M |
| K8 | `apps/Aviary` Features | new `Features/Memory/MemoryPage.swift`, `Features/Sidebar/SidebarView.swift` (case `memory`), `Features/Shell/RootView.swift` | The Memory page with the diff of each proposal | Render | builder | M |
| K9 | `cli/aviary` | new `MemoryCommand.swift`, `Aviary.swift`, tests | `aviary memory list`, `link`, `unlink`, `show` | Output; the cross-project confirmation | builder | S |
| H7 | `apps/Aviary` Features/Runs | `SessionSettingsView.swift` (model row) | Show the Auto pick and its reason | Render | builder | S |

Waves (no file in two tasks of one wave):

| Wave | Tasks |
|---|---|
| 14 | H1, H2, H5, I1, K1, K2, J5 |
| 15 | H3, J1, I2, H6 |
| 16 | J6, H4, J3, H8 |
| 17 | K3, J2, J4, J7 |
| 18 | K6, J8, J10, H7 |
| 19 | K4, K5, J9, K7 |
| 20 | K8, K9 |

Notes: J7 and K4 both edit `LiveServeServices.swift`, so they are in waves 17 and 19. J9 and K8 both edit `SidebarView.swift` and `RootView.swift`, so they are in waves 19 and 20. I2 and H7 both edit `SessionSettingsView.swift`, so they are in waves 15 and 18. The XPC tasks H1, J6 and K3 each edit `ProtocolVersion.swift`, so they are in waves 14, 16 and 17. `DaemonClient.swift` is edited by J8 and K7 in waves 18 and 19. K6 (the notebook) comes before K5 (its copy at start). J5 (gateway) comes before J4 (the daemon's rule push). S17 comes before H3, S19 before J2.

## Gates, reviews and the owner test plan

- After each task: the package tests of that task (`scripts/test-wrap.sh`), run by the managing session.
- One full gate at the end of each stage.
- Independent review before commit: F1, F8, F9, F11a and F11b together (credentials); N1 and N4 together (gateway); P2 to P4 and A1 and A2 if built; H4 and H5 together (prompt in the argv); J2 to J5 together (MCP reader, credentials, mode and loopback forward); K1, K5 and K6 together (sealed state reader, notebook copy, proposals).
- Render images for every app task.
- The managing session adds one section to `docs/owner-test-plan.md` per stage: sign in from `aviary sign-in` and from `aviary claude-code run` with no credential; the pickers; Setup closes; the Review notice and Undo; Settings tabs; Blocked mode with a host outside the agent's list; the permission facts; the Network page map, hover and modal. Stage 4 adds: `--model auto` with a prompt, the size choices, the Context page with one `connect` server, the mode `agent-mcp`, the Memory page with one link and one proposal.

## What stays unverified without the owner

- The real `claude setup-token` run through the CLI pty capture, and the preview reading the Mac's Claude Code sign-in (both need his account).
- Tier 2 of point 8 against a live Claude Code session.
- Option A of point 14 on a real project.
- The local model's pick of a model on real prompts (S17 tests sample prompts only).
- MCP servers from his own `~/.claude.json` and `~/.codex/config.toml`, and a server on the Mac's loopback reached from a real run (S19 uses fixtures).
- Memory links across real runs of two projects, and how an agent uses the copied notebook.

## The owner's answers (6 December 2026)

1. Decision 1 (C63): yes. Every build, the preview too, may read the Claude Code sign-in of
   this Mac. F11a and F11b build the full change, not only the message.
2. Decision 2 (C68): option A. Apply at a turn end while the run goes on. Option B is not built.
3. Decision 8 (MCP): yes to (a), (b) and (c).
4. Decisions 3 and 4: Allow all is the default, and the live permission sync (tier 2) is built.
5. Decisions 5, 6, 7 and 9: the managing session takes the plan's recommendation.

### Point 22: Setup connects agents and does not build the image

The owner's words, in short: building the base image in Setup takes too long. Leave it to the
person's first run. In its place Setup connects agents.

- Setup has no step that builds or waits for a base image. The first run of an agent builds
  that agent's image and shows the progress there. Setup says so in one line.
- Step "Sign in to Claude Code" becomes "Connect agents". It lists every agent Aviary
  supports. The person connects one, several or none, and can go on with none.
- Connecting an agent is where Aviary asks for what it needs for that agent: the sign-in way
  (point 1), reading the agent's sign-in of this Mac (decision 1), and reading the agent's
  MCP servers of this Mac (point 19, decision 8). Each one is a clear choice the person can
  refuse.
- Settings shows the same per agent (point 9), with "Connect" and "Disconnect".
- This replaces tasks of point 1 where they overlap. It is built with point 1 in stage 2; the
  MCP choice appears when point 19 is built.
