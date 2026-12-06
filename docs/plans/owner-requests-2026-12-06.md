# Owner's open requests, 6 December 2026

The owner's requests that are not finished yet, in his words where it matters. The next
session works from this list. Each item says what is wanted, what is done, and how to check it.

The owner will pick the Fable model for this work.

## How to work (owner's rule)

- Work carefully. Check each change against the owner's words before calling it done.
- Before building an installer, run the app, open the changed screens and show the owner
  screenshots of them. Tests alone are not enough.
- Do not report a change as done until it has been seen working in the running app.

## 1. Every error rises from the bottom as a toast

**Wanted:** errors that come from an action are never a red line at the top of a page. They
rise from the bottom as a small toast and go away after 4 seconds (the toast of commit
7834a64, `apps/Aviary/DesignSystem/Components/Toast.swift`).

**Found still at the top (red text):**

| Where | What it shows | File |
| --- | --- | --- |
| Run page, any tab, after a file is dropped or a picture pasted on a run that is not running | "The run is not running." (owner's screenshot, Terminal tab of an interrupted run) | `apps/Aviary/Features/Runs/RunTracePage.swift`, `fileDropLine` (about line 267); text from `apps/Aviary/Core/Sources/RunFileDrop.swift` |
| Session panel, after a change of model, effort or another setting fails | the change failure | `apps/Aviary/DesignSystem/Components/SessionSettingsPanel.swift` (about line 303), `errorText` set in `apps/Aviary/Core/Sources/SessionSettings.swift` |
| Run settings, golden image choice fails to load or save | the failure | `apps/Aviary/Features/Runs/RunSettingsTab.swift` (about line 210), `goldenError` |

**Keep as they are:** a page whose content could not load at all (the text stands in place of
the content), and the error line inside a sheet or form under its own field.

**Also:**
- The same error twice in a row must show the toast again. The toast today shows only when
  the text changes (`ToastHost.onChange(of: text)`), so a second identical failure shows
  nothing.
- The drop message should say what to do: files can be added only while the run is running;
  press Play to resume it.
- Look through every page for other red lines from actions and move them too.

**Done:** the drop refusal is a toast with the new text, and a repeated failure shows again
(`ToastHost` token). **Left:** the session panel and golden image failures still show under
their own control; they are not moved yet.

**Check:** drop a file on an interrupted run's page; the toast rises from the bottom and goes
away. Drop again; it shows again. Screenshot both.

## 2. Session panel: Model and Effort

**Wanted (owner's screenshot of the panel):**
- Model and Effort sit one under the other: Model first, then Effort. The Context window
  meter does not stand between them.
- Beside the model steps: the model's name (for example "Fable"). Today it shows a cut word
  ("D").
- Beside the effort steps: the effort's word (for example "High"). Not the model's name.
  Today it shows "Default  Fable".

**Files:** `apps/Aviary/DesignSystem/Components/SessionPanel.swift` (`SessionTopCard.body`,
`modelRow`, `ladderRow`, `bar`; `SessionTopEffort.modelName`),
`apps/Aviary/Features/Runs/SessionSettingsView.swift` (`topModel`, `topEffort`).

**Done:** Model sits above Effort, its full name shows in the menu ("Fable 5.2", "Auto ·
Sonnet 5.5"), and Effort shows only its own word. Seen in renders of the real views, not yet in
the running app.

**Check:** open a run's session panel, under Auto and with a model chosen. Screenshot it.

## 3. Auto picks the model: Sonnet, Fable for design

**Wanted (owner's answer "Sonnet, Fable for design"):** with no earlier run, Auto picks
Sonnet, not the costliest model. When the task asks for design or complex work, Auto picks
Fable.

**Done (amendment C78, test plan section 44):**
- `daemon/aviaryd/Daemon/Service/ModelRules.swift`: `middle`, `strongest`, `asksForDesign`,
  `designWords`; the design rule reads the full model list.
- `daemon/aviaryd/Runs/RunParts.swift`, `RunCoordinator.swift`: the pick gets the task text
  and `askModel` (the on-device model is asked only with `auto.provider = local-model`).
- `shared/AviaryKit/Sources/AviaryKit/Models/AdvisorEvent.swift`: reasons `middleDefault`,
  `designTask`; their text in `apps/Aviary/Core/Sources/ModelAutoPickNote.swift`.
- Tests: `daemon/aviaryd/Daemon/Tests/ModelRulesTests.swift`,
  `daemon/aviaryd/Runs/Tests/AviaryRunsTests/RunModelAutoTests.swift` pass.

**Left:** a real run in the app that shows "Auto chose Sonnet" for a first run and "Auto chose
Fable" for a design task (owner test plan, section 44).

## 5. Session panel: five steps in each menu (6 December 2026, later requests)

**Done:** Model, Effort and Context size each show five coloured steps inside their menu box,
in that order under the context meter. Under Auto the model box says only "Auto"; the steps show
the model it chose. Context size steps are 200K, 400K, 600K, 800K and 1M; under Auto the steps
show the window the run reports. The session panel and golden image failures are toasts now.

## 4. Environment and Remote Control block (recorded earlier)

At the top of the sidebar: machine, project folder and path, git branch, and a Remote Control
toggle. Owner, 6 December 2026: Remote Control is for Claude Code only; other agents do not
show it. The owner will see its plan before it is built. Recorded in
`docs/plans/coming-features-plan.md`. Not planned or built.

## 6. Owner's test of preview .6 (6 December 2026)

- Model Default showed "Def…able": Default is now the word alone; its steps show the run's model.
- The Auto line showed under Default: it shows only while the model is Auto.
- Context size was missing: the run's settings are now read for the panel, not only when the
  Settings tab opens.
- The panel renders are drawn 260 wide, the real panel's width.
- Open: the main window's close (the owner wants nothing left on screen) and the Environment
  card (`docs/plans/environment-plan.md`).

## 7. Later requests (6 December 2026)

**Done, seen in renders, not yet in an installer:**

- The Context window meter is gone from the top card of the session panel. The detailed
  Context window part below stays.
- Model, Effort and Context size boxes take the card's full width, so a long name is not cut.
- A closed sidebar closes fully; no rail of icons stays. The rail shows only when the sidebar
  is open and the window is too narrow for it, and the chip closes it too.

- The Environment card at the top of the session panel: Machine, Folder, Branch (test plan
  section 46).

**Open:** Remote Control (`docs/plans/environment-plan.md`, part B).

## 8. Blocked model requests and the stuck run (6 December 2026)

The owner saw many red rows for `api.anthropic.com` on the Network page. Cause: the text
`avx_ph_` was in the agent's conversation, so the gateway refused each model request and the
agent retried without end. He approved two changes (amendment C79), built by Opus builders:

- Gateway: a placeholder in the body passes to the credential's own https host.
- App: a line on the run page says that the run is stuck and what to do.

Todo (owner: "review mostaghel bara bad"):

- [ ] Independent security review of the gateway change (`gateway/internal/inject/exchange.go`,
  the body guard, and its tests in `inject_test.go`). The managing session checked the change
  and ran the tests; no second reviewer has read it. The reviewer should also judge that the rule holds for
  every credential slot, the git Basic slot too, not only the model key.
- [ ] Check in a VM whether `env` inside a run prints the placeholder into the conversation.
