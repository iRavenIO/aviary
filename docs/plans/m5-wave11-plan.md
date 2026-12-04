# M5 wave 11: the faults of the owner's real run of wave 10

Asked by the owner on 4 December 2026. First wave of `docs/plans/roadmap-after-wave10.md`.
Builders follow `docs/plans/builder-rules.md` and use the stronger model at medium effort.
One owner per file. The managing session runs the checks after each task.

## What the owner said

1. The app's Model picker shows Default, Sonnet, Haiku and Other. It must use exactly the
   names the agent uses, taken from the agent.
2. With a run active he could not rebuild the base image ("A run is active. Stop it before
   building."). The image should build by itself when a new version exists or when it is
   missing.
3. The button that opens the shell part belongs at the bottom of the page and should look
   and work like the side bar toggles, for the bottom part.

## What was found

- The catalog asks the first `claude` of three fixed places and stops
  (`apps/Aviary/Core/Sources/AgentModelCatalog.swift:109-115`, `:202`). On the owner's Mac
  the first is `~/.local/bin/claude` 2.1.81, which answers 3 models. `/opt/homebrew/bin`
  holds 2.1.326, which answers 16, among them `claude-mythos-5-2`.
- The picker makes its own labels from the names (`AgentModelCatalog.swift:196`,
  `SessionSettingsText.modelLabel`), although the agent's answer carries a display name
  (`:257`).
- One test of the catalog left a fixture script running for hours (the case with a program
  that ignores SIGTERM, `apps/Aviary/Core/Tests/AgentModelCatalogTests.swift:450-456`).
- The app builds the base by stopping the daemon and running `aviaryd base build` as a child
  (ruling S8, `docs/plans/m6-plan.md`; `DaemonSupervisor.swift:245-262`,
  `AppModel.swift:475-525`), so it refuses while a run is active
  (`Features/Images/ImagesPage.swift:133`). S8 itself says "Moving this behind XPC stays
  M2b". The daemon has that call now: `buildBase`
  (`AviaryDaemonProtocol.swift:161-163`, `LiveImageServices.swift:358-368,800-830`). The app
  does not use it.
- A missing base at run start gives a message, not a build
  (`daemon/aviaryd/Images/ImageStore.swift:183-185`). Nothing marks the base as out of date
  against the current guest binary or agent version, though both are in its key
  (`BaseImages.swift:1186-1208`, `Manifest.swift:73-99`).
- A build beside a run is limited by the memory budget (`daemon/aviaryd/VM/MemoryBudget.swift`).
- The shell toggle is an `IconButton` in the terminal's toolbar
  (`Features/Runs/RunTerminalTab.swift:101-111`). The side bar toggles are
  `ShellPanelToggle` in `Features/Shell/ShellPanels.swift:54-76`.

## Rulings

- **K1 Model list.** The catalog asks every trusted place, not only the first, and keeps the
  answer of the newest version (the program's own version; with equal or unreadable versions
  the longer list). Places that are missing, not trusted, slow or failing are skipped. The
  whole read keeps one time limit. The picker shows each entry with the agent's own display
  name when the answer has one, and the agent's own value beside or under it; Aviary makes a
  label only for a name with none. The value passed to the agent is the agent's value,
  unchanged. Guards on length and characters stay. The caption names the version the list
  came from ("From Claude Code 2.1.326 on this Mac"). The leaking test is fixed: every
  fixture process is ended when its test ends, also when the test fails.
- **K2 Base image.** The daemon owns the base build.
  - The daemon can say whether the base is missing, current or out of date. Out of date
    means its recorded key differs from the key of the current definition, guest binary and
    agent version. The image list answer carries that state.
  - A run start that finds the base missing or out of date starts the base build in the
    daemon and waits for it, as it already does for a project image (`BootChoice`). The run
    shows the build's progress. A run that is already active keeps its image.
  - The app's Images page builds through `buildBase`, not by stopping the daemon. A build
    beside an active run is allowed. When the memory budget or the disk rule of ADR 0007
    refuses it, the page shows that reason in plain words. The text "A run is active. Stop
    it before building." goes.
  - By itself: when the app starts and when the image list is refreshed, a missing or
    out-of-date base starts a build once, if `images.autoRebuild` allows it and the disk
    rule passes. A failed automatic build is not repeated until the app starts again or the
    person presses the button. The page says "Building by itself: the base image is out of
    date." while it runs.
  - The old way (child process, daemon stopped) is removed from the app when nothing else
    needs it. `aviaryd base build` stays as a command.
  - One build at a time; a second request joins the running one.
  This replaces the app part of ruling S8. No specification change; the protocol number
  rises only if a reply gains a field (then protocol 15 and a line in the amendments).
- **K3 Shell toggle.** The run page gets a bottom bar, on the Terminal tab only, as thin as
  the top panel bar. It holds one `ShellPanelToggle` for the bottom part (symbol of the
  same family as the side toggles, bottom variant), at the right end. It replaces the button
  in the terminal's toolbar. Rules unchanged: off unless the run is Running, help text
  "Shell terminals", the part's state stays in `RunShells`. `ShellPanels.swift` gets the
  bottom side so all three toggles share one component.

- **K4 Handed streams (found by the gate of this wave).** `TestSendAndReceiveAStream` of
  `gateway/internal/netstack/handoff` failed in the gate and then 19 of 300 times alone. The
  cause: av-netstack closed its copy of the socket it had just sent to av-proxy, and macOS
  (27.2.1) sometimes drops a Unix socket that is closed while it is in flight; the stream
  then reads end of file and its bytes are gone. With the copy kept open the test failed 0
  of 600 times. So a guest's TCP stream could be dead on arrival. Ruling: the sender keeps
  its copy until the receiver has taken the descriptor. `Receive` writes one acknowledgement
  byte on the channel for each message; the sender closes the oldest pending descriptor for
  each byte. A wrong byte, or one with nothing pending, breaks the channel. A channel that
  ends closes every pending descriptor. The number pending is bounded. No timed delay. Both
  helpers ship together, so the channel format changes without a version step.

## Tasks and owners

| Task | Owner files | After |
|---|---|---|
| W11-APP-1 (K1) | `apps/Aviary/Core/Sources/AgentModelCatalog.swift`, its tests, the model parts of `Core/Sources/SessionSettings.swift` and `Features/Runs/SessionSettingsView.swift`, their tests | |
| W11-APP-2 (K3) | `Features/Shell/ShellPanels.swift`, `Features/Runs/RunTerminalTab.swift`, `RunTracePage.swift` (bottom bar only), `RunShellPanel.swift` if needed, render tests | |
| W11-DAEMON-1 (K2, daemon) | `daemon/aviaryd/Images/*`, `daemon/aviaryd/Daemon/Service/LiveImageServices.swift`, the run start's image choice, XPC image types, `ProtocolVersion.swift` if needed, `apps/Aviary/Core/Sources/DaemonClient.swift` (image calls only), fakes, tests | |
| W11-APP-3 (K2, app) | `Features/Images/ImagesPage.swift`, the base build parts of `Core/Sources/AppModel.swift` and `DaemonSupervisor.swift`, the Dashboard's base image card, tests and render tests | DAEMON-1 |
| W11-GW-1 (K4) | `gateway/internal/netstack/handoff/*`, and its callers only if forced | |

W11-GW-1 is built by a boundary builder and gets an independent review before its commit.
W11-DAEMON-1 gets an independent review before its commit (a build beside running VMs).

## Checks

Per task: the package's own tests and lint. Per group: the full gate. The owner's steps go
into `docs/owner-test-plan.md`, section 21.

## Result (4 December 2026)

Built: W11-APP-1, W11-APP-2, W11-DAEMON-1 (finished by a second builder after the first
reached its tool limit), W11-APP-3, W11-GW-1. XPC protocol 15, amendment C36.

Decisions made while building:

- K1: the version comes from `claude_code_version` of the `initialize` answer, or from a
  bounded `--version`. Entries show as "Label (value)". A fixture process is ended by
  repeating the kill until its process group is empty.
- K2: a base no run uses is removed at every run end and when `serve` starts (review 1,
  High: each run-start build had left the old base, about 8 GB). A person's build that the
  memory budget refuses is refused at once with the reason; a run start's build waits at
  most 10 minutes. A failed build of a run start is remembered until the daemon restarts or
  a person asks. Stop ends a wait during launch.
- K2, left open: the app does not read `images.autoRebuild` (wave 12); a base build has no
  Cancel (the daemon has no cancel call); `ServiceState.building` is unused.
- K4: the acknowledgement byte is 0x06, written by `Receive` after a whole message was
  read, also when the message is then refused. At most 128 descriptors wait; at the bound
  `Open` fails with `ErrSendFailed` and the channel stays whole. On a break the sender
  shuts down its write side, so av-proxy's `Receive` ends at once. The Error line for a
  refused stream is written for the first and then once per 100.
- `TestSetModeClosesOpenConnectionsTheRulesDoNotAllow` (`gateway/internal/proxy`) was listed
  as a load fault; it failed 7 of 20 times alone. The cause was in the test: `dial` returned
  before the server had registered the stream. The test now waits for that.

Reviews: `.build/w11-review-1.md` (daemon base build: 1 High, 4 Medium, 5 Low; the High and
the Mediums fixed, no second review of the fixes). `.build/w11-review-2.md` (handed streams:
0 High, 1 Medium, 5 Low; M1, L1, L2, L3 fixed, the fixes read by the managing session only).

Checks run by the managing session: the full gate (build, all Swift packages, xcodebuild,
the app's tests). Two `DiffRunnerTests` failed under load and passed alone (17 of 17).
`AviaryConfigTests`: 262 pass, 12 known issues. Go after W11-GW-1: `go vet` and all tests
pass, `TestSendAndReceiveAStream` 1000 of 1000 (before: 19 of 300 failed), the handoff
package with the race detector 30 times, the set-mode test 100 of 100, `make lint-go` clean.

Not exercised: the real app, a real VM, the real `claude`, a build beside a real running
VM, a real av-netstack to av-proxy run. See section 21 of `docs/owner-test-plan.md`.
