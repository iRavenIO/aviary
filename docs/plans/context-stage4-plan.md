# Context plan, stage 4: the local model and the apply level

Date: 5 December 2026. This plan follows section 10 of `docs/plans/context-plan.md` (parts B,
D, E and F) and the ADV-0 result in that file. The managing session decided the open points
below under the standing go-ahead of 5 December 2026.

## 1. Rulings

**Scope**

- **A1.** Stage 4 covers the context domain. Only the context domain has rules today, so
  only it has something to rank or apply. `auto.memory = apply` and `auto.model = apply`
  stay refused until those domains have rules.

**The local model (ADV-1)**

- **A2. What the model decides.** When the rules give two or more suggestions for a run, the
  model picks the one to show first. It cannot add, remove or change a suggestion. Why: part
  D lets the model only rank among candidates the rules allow, and an order can do no harm.
- **A3. Input.** The ids of the suggestions and their signals (names and numbers). No task
  text, no tool results, nothing from the VM. The prompt is built by one pure function and is
  at most 2000 bytes; a longer prompt is not sent.
- **A4. Output.** A `@Generable` enum of the suggestion ids plus `none`. The answer is used
  only when it is one of the ids the rules gave for this call. Anything else, an error, an
  unavailable model or a call longer than 8 seconds falls back to the order of the rules.
- **A5. Where.** In the daemon, because the daemon owns the record and the `advisor` event.
  New call `rankAdvice` (XPC protocol 23). The clients keep running the shared rules and use
  the reply only to order what their own rules gave.
- **A6. How often.** One model call per run and per set of suggestion ids, kept in memory.
  At most 20 model calls per run. Each call counts toward the run's 200 advisor steps.
- **A7. The event.** Each model call writes one `advisor` event: provider `local-model`,
  the model version (the macOS build), the prompt's bytes, the time, the id picked, and
  `shown` or `fellBack`. No content.
- **A8. Nothing leaves the Mac.** Only `SystemLanguageModel` is used, behind
  `canImport(FoundationModels)`, `#available(macOS 26.0, *)` and the availability check. A
  test pins that the sources never name `PrivateCloudComputeLanguageModel`.

**The apply level (ADV-2)**

- **B1. What is applied.** One thing: the context size of a new run. At the start of a run
  the daemon runs the rules on the newest completed run of the same project and agent. If
  they give a suggestion with the action "set the context size to N", the new run starts
  with N. It is set for this run only (level R). Why level R: Aviary writes no project file
  by itself, and the change ends with the run.
- **B2. Conditions, all needed.** `auto.context` resolves to `apply` for the new run. No
  level sets `run.context.size` to a number (a person's value always wins). The agent has a
  size control and N is inside its range. The earlier run completed.
- **B3. Never during a turn.** The size is a start argument of the agent, so it is applied
  before the agent starts and at no other time. Compacting between turns is already covered
  by `run.context.atAct = compact` (amendment C47) and is not part of this level.
- **B4. The record.** An `advisor` event with result `applied` in the new run, and a record
  in the ledger with the signals and the size applied.
- **B5. Undo.** New call `undoAdvice` (XPC protocol 23), allowed only for a record whose
  choice is `applied`. It writes an `advisor` event `undone` and sets `auto.context` to
  `suggest` at the project level, through the path a click in the Settings tab uses. Later
  starts in the project then apply nothing. The running agent keeps its size until it ends,
  because the size is a start argument; the clients say so. Why this form: it needs no
  hidden state, and the person sees and reverses it in the Settings tab.
- **B6. The model never applies.** The applied action comes from the rules alone, also when
  `auto.provider` is `local-model`. Why: a model that was not judged on recorded runs must
  not change a run by itself.
- **B7. The gate.** `auto.context = apply` and `auto.provider = local-model` are accepted.
  Amendment C50 records the apply level and the `rankAdvice` and `undoAdvice` calls.

## 2. Tasks

| Task | Agent | Holds |
|---|---|---|
| ADV-1-D | builder-boundary | AviaryKit: the prompt, the answer check, the types of `rankAdvice` and `undoAdvice`, protocol 23. Daemon: the provider behind the availability check, the cache and the cap, the event, the gate row of `local-model`, tests of the fallback |
| ADV-2-D | builder-boundary | Daemon: apply at run start, the record, `undoAdvice`, the gate row of `auto.context = apply`, tests of each condition |
| ADV-APP | builder | The Context tab: the order from `rankAdvice` and who gave it, the applied row with Undo, render tests |
| ADV-CLI | builder | `aviary context`: the order and who gave it, `undo`, help text, the CLI reference |
| ADV-REVIEW | independent review | The model's input and output path, the apply conditions, undo |
| ADV-DOC | managing session | Amendment C50, the trace contract, the owner's test plan section 28, the handover, the ledger |

One full gate at the end. The managing session exercises the real model on this Mac with the
built daemon code, outside the repository's tests.
