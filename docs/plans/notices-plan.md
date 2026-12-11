# Notices plan: one shape for warnings and errors, each with its fix

Owner's request, 8 December 2026: every message to the person should come in one suitable
form (advice, warning or error), and its button should run the fix itself. Example: when the
context is too small, the button should make it larger.

Status: plan only. The Auto part of section 6 (logs, resume step-up, subagent choice) was built as amendment C81 on 8 December 2026; N1 to N5 are not built.

Dropped by C82 (11 December 2026): the context marks, the context size, the model ladder, Auto and the advisor. Each struck item carries the prefix "Dropped by C82:". Aviary no longer manages the context, the model or the effort, so those fixes are not built.

## 1. What is there now

- Each page builds its own message. There are at least six kinds:
  - `NoticeCard`
  - `AppliedNotice`
  - `OpenNetworkNotice`
  - `StuckRunNotice`
  - Dropped by C82: the context notice (`ContextAdviceModel.text`)
  - `ResultLine`, used in 22 places
- Most notices only point somewhere else. For example, the act-mark notice says
  "Compact now is in the Context tab" and its button opens that tab. It does not compact.
- Errors are plain strings on each model (`actionError`, `loadError` and others). They have
  no level and no fix.

## 2. The shape

One value type, `Notice`, in `AviaryAppCore`:

| Field | Meaning |
| --- | --- |
| `level` | `advice`, `warning` or `error`. Each has its own symbol and colour. |
| `title` | A few words: what happened. |
| `detail` | One sentence: why it matters. |
| `fix` | Optional. The action that solves it, with its button label. |
| `more` | Optional. A second button that opens the page with the details. |
| `key` | Stable id, so a closed notice does not come back for the same cause. |

`fix` is an enum of actions the app can already do, not free text:

- Dropped by C82: `compactNow(run)`
- Dropped by C82: `setContextSize(run, size)`, the next step up the context ladder
- Dropped by C82: `setModel(run, model)`, one step up the model ladder
- `allowHost(run, host)` and `switchNetwork(run, mode)`
  - Note (C84): the access request dialog now does `allowHost`: the person answers the request, and the rule is added through the same path as the Network page.
- `retry(call)` for a call that failed
- `stopStuckRun(run)`

A fix runs through the same model call that the page's own control uses. So the fix and the
control can never differ. When the fix needs a confirmation today, such as a network switch,
the same dialog still opens.

## 3. Where notices show

- One view, `NoticeBar`, replaces the banner on the run page and the cards on the other pages.
- The run page shows at most one notice at a time: the error first, then the warning, then the
  advice. A small count shows how many more there are.
- Each notice and each fix writes a log line under category `notice`: shown, fixed, fix failed,
  or closed.

## 4. The first notices to move

1. Dropped by C82: Context passed the warn mark: advice. Fix: `compactNow`.
2. Dropped by C82: Context passed the act mark: warning. Fix: `compactNow`. Second button: a larger context
   size, when the ladder has one.
3. Run is stuck: warning. Fix: `stopStuckRun`.
4. A host was blocked: warning. Fix: `allowHost`. (C84: the access request dialog now does this.)
5. A call to the daemon failed: error. Fix: `retry`.
6. Dropped by C82: Auto's model did not finish the last run: advice. Fix: `setModel` one step up.

The other notices move in a second step.

## 5. Tasks

| Task | Files | Tests |
| --- | --- | --- |
| N1 `Notice` and `NoticeFix` types, plus the order rule | Core, two new files | Core unit tests |
| N2 `NoticeBar` view | DesignSystem, one new file | render test |
| N3 Fix runner: maps each fix to the model call | Core, one new file | fake client tests |
| Dropped by C82: N4 Context notices 1 and 2 | `ContextAdviceModel`, run page | Core and render tests |
| N5 Stuck run, blocked host and failed call (3 to 5) | three notice files | Core tests |
| Dropped by C82: N6 Auto model advice (6), and logs for each Auto choice | `ModelRules`, `RunCoordinator`, `ModelAutoPickNote` | daemon and Core tests |

Proof before any installer: screenshots of each notice in the running app.

## 6. How Auto chooses (the owner's second question)

Code: `RunCoordinator.resolveAutoModel` and `ModelRules.rulePick`. Amendments C69, C74, C75
and C78.

- **Main model:** the first rule that applies wins.
  1. A resumed run keeps the model of the run it resumes. This is what the screenshot shows:
     "kept from the run this one resumes". Run 3 of 3 therefore stays on Sonnet, whatever the
     task.
  2. A task that asks for design or complex work gets the strongest model.
  3. A project with no earlier run starts at the middle price.
  4. The last run did not finish: one step more costly.
  5. The last runs were light and finished: one step cheaper.
  6. Otherwise: the last run's model.
  7. With `auto.provider = local-model`, the model on this Mac may choose from the task text.
- **Subagents:** under Auto, every subagent that names no model gets one step below the main
  model (C74). Sonnet becomes Haiku. This is why both `general-purpose` subagents run on
  Haiku. The screenshot shows the main agent did use Sonnet (43.2M tokens) and Haiku only
  3M.
- **Effort:** under Auto, Aviary passes no effort. The agent uses its own default, which is
  medium.

Faults found:

- A resume never reconsiders the model, even when the new task is heavier.
- Subagents always go one step down, whatever their task.
- The choice is written only as an `advisor` event. It is not in the system log, so
  `collect-logs.sh` does not show it. The subagent model is not recorded anywhere.

Proposed changes (task N6), all dropped by C82:

- Dropped by C82: Log each choice: main model, reason, subagent model and effort. Use category `auto`.
- Dropped by C82: On a resume, run the design rule (rule 2) as well, so a heavier task can step up.
- Dropped by C82: Show the subagent model choice in the panel with its reason: "one step below the main
  model".
- Dropped by C82: Open point: should subagents stay one step down? Keeping Sonnet for subagents costs more.
  The plan keeps the current rule and only makes it visible, unless the owner decides
  otherwise.
