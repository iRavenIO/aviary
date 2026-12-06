# Model and token use plan (owner's request, 6 December 2026)

State: request recorded, not planned in detail, not built. The usage mark was 81% of 85% when
it came in, so the plan waits for the owner's go-ahead or the weekly reset.

## What the owner asked

1. When the run's model is Auto, Auto also picks the model of each subagent.
2. Under the Model card, show which model Auto picked for each prompt.
3. Show the token use of the whole session and of each turn: input, cache read, cache write
   and output. A second bar, like the Context window bar, shows the parts of each turn in
   their own colour with a number for each.

## What exists

- Every `context` event of the trace carries `inputTokens`, `outputTokens`,
  `cacheReadTokens` and `cacheWriteTokens` of its call (`docs/trace-contract.md:57-60`).
  `SessionUse` (`apps/Aviary/Core/Sources/SessionUse.swift`) already sums them for the
  session. Point 3 needs no new data, only grouping by turn and the bar.
- Auto writes `auto.model` into the run's settings (`daemon/aviaryd/Runs/RunParts.swift`,
  near line 1517). Nothing picks a subagent's model yet.

## Open before planning

- Point 1: how Claude Code takes a subagent's model (a setting or an environment value),
  checked in a VM, as for CTX-0.
- Point 2: where the pick per prompt is recorded; likely a field on the turn's trace event,
  which is a trace contract change and needs an amendment.
- Point 3: what counts as a turn for a run whose agent reports no turn end.

## Second request: a guide for the agent (owner, 6 December 2026)

Recorded, not planned, not built.

4. Research the habits that cut Claude Code's token use, for example: give side work to a
   subagent on a smaller model, have it write its output to a file, and read only the part
   of the file that is needed.
5. Tell the agent at the start where it runs (the Aviary sandbox: a VM behind Aviary's
   gateway) so it knows its surroundings. This helps it work; it does not help an escape,
   because the boundary is the VM and the gateway, not secrecy.
6. Add the hooks that cost the agent no tokens.
7. When the person picks Auto as the model, inject the guide from point 4, so the agent
   learns how to work best with the models.

Exists today: the `aviary-context` hook set (`apps/Aviary/Resources/hook-sets/claude-code/`)
adds only a hook that cuts long tool output; nothing tells the agent where it runs.
