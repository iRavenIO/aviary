# M6 part b, first wave: plan

Written 2 December 2026 by the managing session. The owner asked for the screens to be made
more complete, for the subscription login by `claude setup-token`, and for an install on his
Mac so that he can test. He let this wave go on past the 70% usage mark, built by smaller
models.

## 1. Scope

In this wave: what the app can show with the data the daemon already serves.

- Credentials in Settings, with the subscription token as the first choice.
- The Review page of the sidebar (today a "coming soon" page).
- The Info tab of the run detail.
- A Setup window: the steps a new Mac needs before the first run.
- An install of the preview build on the owner's Mac.

Not in this wave, with the reason:

- Timeline and Network tabs: they need the record of M5.
- Projects page, History, New Run sheet, settings that write `config.yaml`: the next wave.
- The gaps of the Review window that need new daemon data (conflicts before Apply, line
  counts, apply progress): they change the change API, which is trust-boundary code.
- `SMAppService`, a Release build, signing: M11.

## 2. Rulings

| Id | Ruling |
|---|---|
| P1 | The install is the preview build of amendment C4: Debug, the folders `~/.aviary-preview` and `~/Library/Application Support/Aviary Preview`, never the real folders. The app goes to `~/Applications/Aviary.app`. The command is a link `~/.local/bin/aviary` to the wrapper the app writes in its configuration root. No `sudo`. |
| P2 | Subscription login (amendment B13, spec 12.3): the slot `anthropic` with the header `authorization`, the format `Bearer {secret}` and the host `api.anthropic.com`. The daemon already gives the VM a placeholder in `CLAUDE_CODE_OAUTH_TOKEN` for such a slot (`daemon/aviaryd/Runs/RunParts.swift:176-189`). The app shows the command `claude setup-token` with a Copy button and a field with no echo for the token. The API key choice is the same slot with the header `x-api-key` and the format `{secret}`. |
| P3 | A secret typed in the app lives in one field of one model. The model sends it to the daemon and clears it at once, on success and on failure. It is never logged, never put in an error text, never kept in `UserDefaults` or a file, and never read back: the list shows only whether a secret is stored. |
| P4 | The app never reads the Keychain item of Claude Code. The owner chose the standard way. |
| P5 | No test touches the real Keychain or the real folders. The models take a protocol; tests use a fake. |
| P6 | Spec is silent on the Setup window's steps for the preview. The steps are: the daemon answers; a base image exists; a credential is stored in the slot `anthropic`; the command is on the PATH. Each step shows its state and the one action or command that completes it. |
| P7 | One review of the wave, one round of fixes (rulings G18 and H32 of the earlier plans). |
| P8 | Outcome of the review (`docs/plans/m6b-review.md`: no High, 3 Medium, 4 Low). Fixed: R-1 (the install script replaces only its own app and link), R-2 (the Review page also refreshes on a timer and when the app becomes active), R-3 (Setup opens by itself once per launch, not for the PATH step alone, and can be switched off), R-4, R-5, R-7. Accepted and left open: R-6 (one daemon call per ended run), for the next wave. No second review pass: no finding was High and the fixes are small. |

## 3. Tasks

One owner per file. A builder edits only the files of its block. A builder that finds a build
error in a file of another block waits a minute and builds again, and does not edit that file.

### Task 1: credentials in Settings (builder)

Files it owns: `apps/Aviary/Core/Sources/DaemonClient.swift` (add `listCredentials`,
`setCredential`, `removeCredential` in the pattern of the change calls at lines 125 to 172),
new `apps/Aviary/Core/Sources/CredentialsModel.swift`, new
`apps/Aviary/Core/Tests/CredentialsModelTests.swift`, new
`apps/Aviary/Features/Settings/CredentialsSection.swift`,
`apps/Aviary/Features/Settings/SettingsPage.swift`, and the fake daemon client of the app's
tests if it must grow.

Read: this plan, rulings P2, P3 and P5; the XPC calls at
`shared/AviaryKit/Sources/AviaryKit/XPC/AviaryDaemonProtocol.swift:160-185` and their types;
the CLI's use of the same calls in `cli/aviary/CredentialCommand.swift:70-215`;
`apps/Aviary/Core/Sources/RunChangesModel.swift` as the model pattern.

Build: a "Credentials" section in Settings. It lists the slots (name, hosts, stored or not).
It has two ways to add: "Claude subscription" (P2: shows `claude setup-token` with Copy, a
`SecureField`, Save) and "Anthropic API key" (`SecureField`, Save). Remove asks once. Errors
of the daemon show as one sentence. Tests for the model: the request each choice sends, the
secret cleared after success and after failure, the list refreshed, an empty secret refused
without a call.

Acceptance: `swift build --build-tests`, `swift test --skip-build --filter AviaryAppCoreTests`,
`make lint`.

### Task 2: the Review page (builder)

Files it owns: new `apps/Aviary/Features/Review/ReviewPage.swift`, new
`apps/Aviary/Core/Sources/ReviewListModel.swift`, new
`apps/Aviary/Core/Tests/ReviewListModelTests.swift`,
`apps/Aviary/Features/Shell/RootView.swift`, the render test of the "coming soon" Review page
under `apps/Aviary/Tests/`, and the `RENDER_NAMES` line of `Makefile`.

Read: `apps/Aviary/Features/Shell/RootView.swift:30-45`,
`apps/Aviary/Core/Sources/RunChangesModel.swift`, `apps/Aviary/Features/Runs/RunsPage.swift`,
`apps/Aviary/Core/Sources/ReviewURL.swift`, the change types in
`shared/AviaryKit/Sources/AviaryKit/XPC/ChangeTypes.swift`.

Build: the sidebar's Review page lists the runs that have a change set, newest first, with
the project, the end time, the number of changes and the state (pending, applied, undone,
discarded). A row opens the Review window of that run, the same way the chip of the Runs page
does. An empty list says that no run has changes to review. Replace the "coming soon" render
of this page by a render of the empty page and of a list. Tests for the model with a fake.

Acceptance: as task 1, and `make test-xcode`.

### Task 3: the Info tab of the run detail (builder)

Files it owns: `apps/Aviary/Features/Runs/RunDetailPane.swift`, new
`apps/Aviary/Features/Runs/RunInfoTab.swift`, new
`apps/Aviary/Core/Sources/RunInfoRows.swift`, new
`apps/Aviary/Core/Tests/RunInfoRowsTests.swift`.

Read: `apps/Aviary/Features/Runs/RunDetailPane.swift`,
`apps/Aviary/DesignSystem/Components/PillTabBar.swift`,
`apps/Aviary/DesignSystem/Components/KeyValueTable.swift`, the type `RunSummary` in
`shared/AviaryKit`.

Build: the run detail gets the tab bar Timeline, Network, Info, with Info selected. Info
shows every field `RunSummary` carries as a row of the key and value table (id, project,
agent, image, state, start, end, duration, exit code, and whatever else the type has), then
the changes chip that is there today. Timeline and Network show one sentence: the record
arrives with a later version. `RunInfoRows` is the pure function from a `RunSummary` to the
rows, with tests. Do not add a daemon call.

Acceptance: as task 1.

### Task 4: the Setup window (builder, after task 1)

Files it owns: new `apps/Aviary/Features/Setup/SetupWindow.swift`, new
`apps/Aviary/Core/Sources/SetupModel.swift`, new
`apps/Aviary/Core/Tests/SetupModelTests.swift`, `apps/Aviary/App/AviaryApp.swift`.

Read: ruling P6; `apps/Aviary/App/AviaryApp.swift`; `apps/Aviary/Core/Sources/AppModel.swift:70-190`
(the command wrapper and `displayCommand`); `apps/Aviary/Features/Images/ImagesPage.swift`
(how the base image state and its build are shown); task 1's `CredentialsModel`.

Build: a window "Setup", opened from the app menu and by itself at launch when a step is not
done. Four rows (P6), each with a state mark, one sentence, and its action: open the Images
page, open Settings at Credentials, or a command with Copy (`mkdir -p ~/.local/bin && ln -sf
<wrapper> ~/.local/bin/aviary`). The PATH step is done when `~/.local/bin/aviary` (the path
comes in through the model's initialiser, so tests use a temporary folder) resolves to the
wrapper. `SetupModel` is pure over its inputs, with tests.

Acceptance: as task 1.

### Task 5: install on the owner's Mac (managing session)

`scripts/install-preview.sh` and `make install-preview` (ruling P1): build the app, copy it to
`~/Applications`, start nothing. The owner opens the app. Section 10 of
`docs/owner-test-plan.md` gives his steps, the subscription steps included.

### Task 6: gate, one review, fixes, documents, commit (managing session)

`make m4-gate` (it holds `m6-gate` and the Xcode tests). One reviewer reads the wave, with
ruling P3 first.

## 4. Done when

- The four tasks pass their acceptance and `make m4-gate` passes.
- The app is in `~/Applications` and opens.
- `docs/owner-test-plan.md` section 10 lists the hand steps and what nobody verified.
