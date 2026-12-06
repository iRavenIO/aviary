# Model and token use plan (owner's request, 6 December 2026)

State (6 December 2026): point 3 (the token bar) is built in `0352ab8`. Points 1 and 4 to 7
are built as amendment C74 (a guide in Claude Code's managed memory, a smaller subagent model
with Auto), without the `auto.subagentModel` key. Point 2 (the model per prompt) is not built.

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

## Research result (6 December 2026)

Sources: code.claude.com/docs/en/costs, /best-practices, /sub-agents, /claude-md,
/model-config, /env-vars; Claude Code issues 10993, 57718, 85592 on GitHub. Not exercised in
a VM.

Habits that cut tokens, from the official docs:

- Give simple side work (finding files, checking links, reading logs, running tests) to a
  subagent on a smaller model (`model: haiku` in the subagent's definition). Its long output
  stays in the subagent's context; only a short summary comes back.
- Ask subagents for a short summary. Write long output to a file and read only the lines
  needed (Read with offset and limit, or grep).
- Keep the standing instructions short (under about 200 lines); put rare workflows in skills,
  which load only when used.
- Clear the context between unrelated tasks; every request resends the whole conversation.
- Lower effort for routine work; be specific in prompts so the agent reads fewer files.
- Agent teams cost more than subagents.

Subagent model: `CLAUDE_CODE_SUBAGENT_MODEL` sets the model of subagents that name none.
Since 2.1.251 the order is: the model passed for one call, then the subagent's own `model`,
then this variable, then the main model. Older versions and some reports treat it as a hard
override. `CLAUDE_CODE_SUBAGENT_MODEL_FORCE=1` makes it win over all. It can be set in the
`env` block of the managed settings. The VM pins 2.1.332, so the documented order should hold;
a real run must show it.

Hooks: a hook runs outside the model. A hook that prints nothing costs no tokens. A hook that
returns `additionalContext` (SessionStart, UserPromptSubmit) adds its text to the context
once; that text is then cached. Aviary already sets hooks through the managed settings
(`/etc/claude-code/managed-settings.json`, keys `env` and `hooks`).

## Design (proposal, to be built after the owner's go-ahead)

- **D1. Sandbox note, every Claude Code run.** A SessionStart hook in the `aviary-context` set
  returns a short note (under 15 lines) as `additionalContext`: the agent runs in an Aviary
  VM; the network goes through Aviary's gateway and only allowed hosts answer; the project
  folder is shared with the Mac; what is blocked shows on the person's Network page; ask the
  person instead of working around a block. One time, cached, about 300 tokens.
- **D2. Token habits, only with Auto.** When `run.agent.model` is `auto`, the same hook adds
  the habits above (under 20 lines). Without Auto nothing is added, so a person who picked a
  model keeps a clean context.
- **D3. Subagent model with Auto.** When Auto is on, the daemon writes
  `CLAUDE_CODE_SUBAGENT_MODEL` into the run's managed `env` (no FORCE, so a subagent that
  names its model keeps it). The model comes from Auto's pick for the run, one step smaller
  (an Opus run gives Sonnet subagents, a Sonnet run gives Haiku). A schema key
  `auto.subagentModel` (`off`, `smaller`, `same`) lets the person change it; default
  `smaller`.
- **D4. No new hook that speaks.** The existing cap-output hook already cuts long output. Any
  new hook must print nothing unless it has to, so it costs no tokens.

Amendment needed: D1 to D3 change what the agent is told and its subagent model. Each is a
line in `docs/v1-amendments.md`. Size: one guest file (the hook's text), one daemon change
(the env value and the key), tests; about two small tasks.
