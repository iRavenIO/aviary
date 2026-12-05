# Context-window management

Asked by the owner on 4 December 2026 (his brief, and points 2, 6, 8 and 9 of his notes on
the real run of wave 11). This is a plan only. Nothing of it is built until the owner has
read it and answered section 9.

## 0. Verified and guessed

Read in the code on 4 December 2026 (facts with file and line: `.build/w13-find-context.md`,
not committed):

- Verified: the gateway counts nine byte sizes per Anthropic request, sizes only
  (`gateway/internal/anthropic/sizes.go:5-18`), and reads the exact token `usage` from each
  answer (`sse.go:144-172`, `:262-290`). Both go out on one `context` event per request.
- Verified: the series per run already exists. Every `context` event is kept; the app uses
  only the newest for the meter (`apps/Aviary/Core/Sources/SessionUse.swift:40-90`).
- Verified: no gateway code rewrites a request body.
- Verified: `hooks`, `configFiles`, `decoder` and `turnEnd` in the agent definition are
  accepted and read by nobody (`daemon/aviaryd/Images/AgentDefinition.swift:41-44`).
- Verified: Pause is refused while the agent is in its turn
  (`daemon/aviaryd/Runs/RunCoordinator.swift:577`).
- Verified: the VM's `~/.claude` is on the VM disk, not on the share; no XPC call reads or
  writes a file in a running guest; the Memory tab reads trace events, not files.
- Verified on the Mac's Claude Code 2.1.326 by `--help` only: `--autocompact <auto|tokens>`
  ("100k-1M tokens"), `--mcp-config`, `--strict-mcp-config`, `--settings`.

Two statements of the brief were wrong:

- The token totals do not come from the agent. They come from the gateway, exact. So point
  1 of the brief ("take the real count from the answer") is already done.
- The template `claude-code-managed.json` does not exist. The managed settings come from
  `imagebuilder/templates/base-user-data.tmpl:32-41` and hold one `env` entry.

Guesses, each to be checked in a VM with the pinned Claude Code (2.1.332) before its task:

- `/compact` typed into the terminal works while the prompt is empty and the agent is idle.
- The model suffix `[1m]` makes Claude Code ask for the 1M window.
- Hook names (`PreCompact`, `PreToolUse`, `PostToolUse`, `SubagentStop`), settings keys
  other than `env`, and the environment variables for compaction.
- A subagent's request can be the "newest" context event and move the meter.

### CTX-0 result (5 December 2026)

Checked against the Claude Code documentation (code.claude.com/docs/en) and `claude --help`
of 2.1.326 on the Mac. No session was started. Nothing below was exercised in a VM yet; the
owner's test plan names what a real run must show.

- `/compact [instructions]` and `/clear [name]` are ordinary commands of the prompt. Typed
  while a turn runs they are queued and run when the turn ends. So typing them cannot break
  a turn; ruling X6 (only when the turn ended) stays, for a plain result.
- `--autocompact <auto|tokens>` exists since 2.1.221 (the VM pins 2.1.332). It takes 100000
  or more and is capped at the model's window. `auto` is 400000 on models with a native 1M
  window and 200000 on the older ones. The environment variable
  `CLAUDE_CODE_AUTO_COMPACT_WINDOW` beats the flag; Aviary does not set it, so the flag
  decides.
- `[1m]` asks for the 1M window on `sonnet` and `opus` and changes nothing on a model that
  has 1M natively. Such a model still compacts at 400000 unless the size is raised.
- The hook events `PreCompact`, `PostCompact`, `PreToolUse`, `PostToolUse`, `SubagentStop`
  and `Stop` exist (34 events in all). A `PostToolUse` hook may replace a tool's output
  (`updatedToolOutput`). Hook input carries no context numbers.
- Managed settings on Linux: `/etc/claude-code/managed-settings.json`, with the keys `env`,
  `hooks`, `autoCompactWindow`, `allowedMcpServers`, `deniedMcpServers`. The flag beats a
  managed `autoCompactWindow`.
- `--strict-mcp-config` with `--mcp-config` loads only the named servers. The file holds one
  `mcpServers` object keyed by server name.
- Every request carries the header `x-claude-code-request-class` (`main`, `subagent`,
  `workflow`, `compaction`, `auxiliary`) on a direct connection to the Anthropic API. The
  guest reaches the API through the gateway without a changed base URL, so the header should
  be there; a real run must show it.

What this changes in the design:

- The meter's full mark is the compaction window, not the model's window: the size the run
  was started with, or for `auto` the default the definition names per model (`windows`
  gets a field `autoCompact`). This is where the agent compacts, so it is the number the
  person cares about.
- The gateway reads the request class (a closed list; any other value is `unknown`) and puts
  it on the `context` event. The meter shows the newest `main` request, so a subagent's
  request no longer moves it. The class is the agent's own word, so the warn and act marks
  look at every request whatever its class (review of CTX-GW-1, finding M1): an agent
  cannot hold a mark back by naming its requests `subagent`. Task CTX-GW-1 (boundary
  builder, reviewed).
- Without the header (an older agent, another agent) every request counts as `main`, as
  today.

Two rules stand in the way and need the owner's word (section 7):

- Ruling H5 (`docs/trace-contract.md:49-53`): the sizes carry no names and "must never
  decide anything (no limit, no policy, no cost)".
- A tab that shows or edits files of the agent in a running VM needs a new path through the
  VM boundary (roadmap R3).

## 1. What the owner said

- Settings such as the context size and compacting belong in the side bar's Context part,
  and whatever else the agent offers (point 2).
- In Claude Code each part of the context can be opened, read and edited. Aviary should do
  the same, perhaps in its own tab after Memory. Other agents will differ (point 6).
- The aim: the person manages their whole context, as well as or better than the best
  tools today. Aviary recommends and does not impose. Nothing hardcoded. Per agent (point 8,
  the brief).
- Where the panel shows "Context window" twice, show the context size as a control the
  person can raise and lower (point 9).

## 2. Rulings

- **X1 One Context tab.** The run page gets a tab Context after Memory (order: Terminal,
  Timeline, Network, Changes, Memory, Context, Settings). It has five parts, top to bottom:
  Now, Over time, Parts, Suggestions, Settings. The side bar keeps one meter and the
  context size control; its second "Context window" heading goes (point 9).
- **X2 Now.** The meter with exact tokens of the newest main request, the window, and the
  compaction size when set. Under it the split in "about" tokens: each category's share of
  the bytes times the request's input tokens (input, cache read, cache write). The label
  says "about", because the split is measured in bytes. Bytes stay in the help text.
- **X3 The one number.** "Fixed overhead": system prompt, tool definitions, MCP tool
  definitions and reminders, as a share of the request and in about-tokens, with one line of
  meaning: "Paid on every request. The rest grows with the conversation." It shows in the
  Context tab, in the side bar under the meter, and in the CLI (X9).
- **X4 Over time.** A chart of context tokens per main request over the run, with the
  window and the compaction size as lines and each compaction marked. A second small chart
  shows the fixed overhead share. A line of text says what the run does: "holds steady",
  "grows about N tokens a turn", "compacted M times". Subagent requests are drawn apart.
  How to tell a subagent's request from the main one is open until checked in a VM; until
  then the chart uses the rule the meter uses today.
- **X5 Context size (point 9).** A new setting, the size at which the agent compacts:
  Auto, or a number of tokens. It is a launch argument from the agent definition
  (`launch.contextArgs`, for Claude Code `--autocompact {size}`), as model and effort are
  (C33). It holds from the next start or Resume; the control says so. A larger window
  (1M) is a property of the model entry, not a second control: the model list marks which
  entries have it.
- **X6 Compact now.** A button "Compact now" in the Context tab and the side bar. It types
  the agent's own command (definition key `context.compactCommand`, for Claude Code
  `/compact`) into the agent's terminal through the app's terminal link, with Enter. It is
  on only when the run is Running and the agent's turn has ended. The same for "Clear"
  (`context.clearCommand`), behind a confirmation. Aviary never types while a turn runs.
- **X7 Parts.** A row per category with its size, what it is, and what the person can do
  about it. Stage 1 shows sizes and the actions that need no new path (context size,
  compact, the MCP allowlist of X11). Stage 2 lets the person open and edit the files
  behind a part (memory files, the agent's MCP list, skills, the agent's settings): it
  needs proposal P3.
- **X8 Thresholds.** Two settings: warn at a share of the window, act at a share. At the
  warn mark the meter turns amber and a notice shows. At the act mark Aviary does what the
  person chose: notify (default), compact at the end of the turn, or pause at the end of
  the turn. It never stops a turn (Pause cannot) and never rewrites a request. The marks
  use the exact tokens, not the sizes, so H5 is not touched.
- **X9 CLI.** `aviary context <run>` prints the Now part, the fixed overhead, the trend
  and the suggestions (`--json` too). `aviary context <run> compact` does X6 for a run the
  CLI is attached to. The settings are flags of `run` and keys of `aviary settings`
  (wave 12): `--context-size`, with no short form (`-C` belongs to `--block-country`,
  amendment C45).
- **X10 Suggestions.** Section 6. Each suggestion states the measurement it rests on, what
  it would change and at which level, and has one action, "Apply", that writes the setting
  through `setProjectSetting` (wave 12) or sets it for this run. Nothing is applied by
  itself.
- **X11 MCP allowlist.** A list of MCP server names per project that the agent may load.
  The daemon turns it into the agent's own argument (definition key `context.mcpArgs`, for
  Claude Code `--strict-mcp-config` with a generated config). Default: no list, the agent
  loads what it has. This cuts fixed overhead before a run starts.
- **X12 Hooks.** The definition's `hooks` key gets its meaning: a named hook set shipped in
  the image, root owned, switched on by the managed settings file. The set "aviary-context"
  caps over-long tool output and reports compaction and subagent ends to the trace. It is
  off by default and comes last (section 5).
- **X13 No rewriting.** The gateway does not change request bodies, here or anywhere. It
  verifies and refuses (`gateway/internal/inject/inject.go`). Cutting context is the
  agent's work, driven by the agent's own switches.

## 3. Settings keys

Level A is refused in v1 (ADR 0006), so "per agent" means G or P today. All keys get the
Settings tab and CLI treatment of roadmap R2.

| Key | Values | Levels | Default | Aviary's advice |
|---|---|---|---|---|
| `run.context.size` | `auto` or 100000 to 1000000 | G P R | `auto` | from the run's trend (section 6) |
| `run.context.warnAt` | 50 to 95 (percent of the window) | G P | 70 | 70 |
| `run.context.actAt` | 60 to 99, above `warnAt` | G P | 90 | 90 |
| `run.context.atAct` | `notify`, `compact`, `pause` | G P R | `notify` | `notify` until the person has seen a run |
| `run.agent.mcp.allow` | list of server names, at most 32 | P R | not set | from the fixed overhead |
| `run.agent.hookSet` | `none` or a set the definition names | G P | `none` | `none` in this stage |

Window per model and the compaction size the agent uses by itself are not config keys.
They come from the agent definition (section 4) and, for the window, from what the gateway
sees in the request, which wins when both exist.

## 4. Per agent

Everything agent-specific comes from the agent definition. New block `context`:

```json
"context": {
  "usage": "anthropic-messages",
  "windows": [{ "model": "*", "tokens": 200000 }, { "model": "*[1m]", "tokens": 1000000 }],
  "sizeArgs": ["--autocompact", "{size}"],
  "sizeRange": [100000, 1000000],
  "compactCommand": "/compact",
  "clearCommand": "/clear",
  "mcpArgs": ["--strict-mcp-config", "--mcp-config", "{file}"],
  "hookSets": ["aviary-context"],
  "managedSettings": "/etc/claude-code/managed-settings.json"
}
```

- An agent whose definition names no `sizeArgs` has no context size control; the same for
  each other key. The tab shows only what the agent offers.
- `usage` names the reader of token use. Today the gateway picks its decoder by host and
  path (`gateway/internal/anthropic/limits.go:60-75`), not by the definition. The context
  event's keys are already agent-neutral (`docs/trace-contract.md:40-47`); a second agent
  needs its own decoder that fills the same keys. That decoder is new code per protocol,
  not per agent: an agent that speaks a known protocol needs none.
- Places that name Claude Code today and that this work touches: the window constants
  (`gateway/internal/anthropic/limits.go:51-56`), the managed settings in the base
  template, the memory file names (`apps/Aviary/Core/Sources/FileWrites.swift:19-22`). Each
  moves to the definition when its task touches it; `docs/adding-an-agent.md` gets a
  Context section.

## 5. The interventions, by risk

| # | Intervention | Risk | In the first stage |
|---|---|---|---|
| 1 | Observe and notify: tab, chart, fixed overhead, thresholds with `notify` | none: display only | yes |
| 2 | Context size as a launch argument; Compact now through the terminal | low: the agent's own switches; needs the VM checks of section 0 | yes |
| 3 | Suggestions with Apply | low: writes only settings the person confirms | yes |
| 4 | MCP allowlist | medium: a wrong list takes a tool away; needs a VM check of the flags | second stage |
| 5 | Compact or pause at the act mark, at the end of a turn | medium: acts without a click; off by default | second stage |
| 6 | Hook set and managed settings | higher: code that runs inside every tool call in the VM; image change; review | third stage |
| 7 | Open and edit the files behind a part | higher: new path through the VM boundary (P3) | third stage, if P3 is granted |
| 8 | Rewriting a request at the gateway | against the gateway's design | never |

Recommended for the first stage: 1, 2 and 3.

## 6. The suggestions

What Aviary can say honestly from what it measures, and what each Apply writes:

| Measured | Suggestion | Apply writes |
|---|---|---|
| Fixed overhead above 40% of the request for 5 requests | "Most of each request is fixed. Fewer MCP servers or tools would cut it." | opens the MCP allowlist (stage 2); until then, text only |
| The run compacted 2 or more times within 20 turns | "This run compacts often. A larger context size would keep more." | `run.context.size`, larger, or a model entry with the 1M window |
| The peak stayed under 40% of the compaction size over a whole run | "This project never comes near its limit." | nothing; a note only |
| Tool results above 50% of the request | "Tool output fills the context. Compact now, or cap long output." | Compact now; the hook set in stage 3 |
| Cache read share under 20% after the tenth request | "Little of the context is reused between requests." | nothing; a note with the likely cause |
| The context passed the warn mark | "N% of the window is used." | Compact now |

The numbers are first values and live in one table in code, not spread about. Rows that
read the nine sizes need proposal P2. Two findings the brief names, cost per MCP server and
unused tools, need proposal P1; without it the first row says only "MCP tool definitions
are N% of each request".

## 7. Amendment proposals: the owner decides

None of these is assumed. The plan works without each of them, with the loss stated.

**P1. Names of MCP servers and tools in the context event (changes H5).**
- Carried: for each request, a list of at most 32 entries: the MCP server name (the part
  between `mcp__` and the next `__`), the count of its tool definitions and their bytes;
  and per run the count of tools defined and the count of tools called. Names are cut to 64
  ASCII characters.
- Still not carried: tool names of built-in tools beyond what the trace already shows for
  a call, any description, any schema, any argument, any content.
- Reason: "notion costs 8k a request" and "41 tools defined, 6 called" are the two findings
  a person can act on. Privacy: a server name is what the person configured themself, and
  tool calls already carry their tool's name in the trace today.
- Without it: only the sum of all MCP definitions.

**P2. The sizes may feed advice (changes H5's "must never decide anything").**
- New wording: the sizes may feed suggestions shown to the person. They still never decide
  a limit, a policy, a cost or any automatic action. Thresholds (X8) use exact tokens.
- Without it: the suggestions that rest on the split (rows 1, 4 and 5 of section 6) are
  left out; the split is still shown.

**P3. Reading and writing the agent's context files in a running VM (roadmap R3).**
- A new guest call lists, reads and writes a fixed set of files named by the agent
  definition (memory files, the MCP list, skills, the agent's user settings), each at most
  1 MiB, as the agent's user, with no path from the client. A write is recorded in the
  trace. Built by a boundary builder, reviewed independently.
- Reason: point 6 of the owner's notes, to open and edit each part.
- Risk: what the guest answers is untrusted and is shown as text only. A write changes
  what the agent reads next; it is the person's own act.
- Without it: the Parts rows show sizes and actions, not file contents.

## 8. Tasks and gates

First stage (after the owner's answers), in this order:

| Task | Agent | Owner files |
|---|---|---|
| CTX-0 VM checks | managing session | a real VM with Claude Code 2.1.332: `--autocompact`, `/compact` typed in, `[1m]`, subagent requests; results into this file |
| CTX-CFG-1 | builder | `schemas/*`, generated config code, `daemon/aviaryd/Config/*`: the keys of section 3 that stage 1 needs (`size`, `warnAt`, `actAt`, `atAct` with `notify` only) |
| CTX-DAEMON-1 | builder-boundary | the definition's `context` block, `launch.contextArgs` in the run start, the keys in `setProjectSetting`, `StartRunRequest.contextSize`, tests |
| CTX-APP-1 | builder | `RunContextTab.swift` (Now, Over time, Parts stage 1, Settings), the side bar change of point 9, the series model in `Core/Sources`, render tests |
| CTX-APP-2 | builder | Compact now and Clear, the suggestions table and Apply, notices at the marks, tests |
| CTX-CLI-1 | builder | `aviary context`, `--context-size`, the reference |

Gates: per task the package's tests and lint; per group the full gate; an independent
review of CTX-DAEMON-1 (a launch argument from a setting). The amendments that follow from
the owner's answers are written before the first task. The owner's steps go into
`docs/owner-test-plan.md`.

## 9. Questions to the owner (answered on 5 December 2026, see section 10)

1. P1: may the gateway carry MCP server names and tool counts?
2. P2: may the sizes feed suggestions (never automatic actions)?
3. P3: may Aviary read and write the agent's context files in a running VM?
4. Is the first stage (interventions 1, 2 and 3 of section 5) the right cut?
5. Where in the order of `docs/plans/roadmap-after-wave10.md`: right after wave 12, or
   after the firewall and sign-in waves?

## 10. The owner's answers and the auto frame (5 December 2026)

The owner answered section 9 and gave a standing go-ahead for the whole plan, stage 1 to
stage 4 (`.claude/rules/project.md`). Where this section and an earlier one differ, this
section holds.

### Goal, in order

1. A complete management system: a person sees everything and sets everything themself.
   Nothing is hardcoded. Every setting is a schema key (R2), read per agent from
   `AgentDefinition` (R1).
2. Suggestions from counters and rules, each with its reason and one action.
3. A local on-device model that makes the suggestions smarter. Off by default; turned on
   per domain.
4. Every call Aviary makes for this (rule or model) is visible in the timeline, in its own
   colour, apart from the agent's calls.

### A. Answers

1. **P1 granted.** Reason for the amendment: the trace already carries the full tool name
   and a cut input on every `tool` event (`docs/trace-contract.md:24,84,85`), so P1 adds
   strictly less at the counting layer. "Tools called" is computed from existing `tool`
   events, needs no amendment and is part of stage 1.
2. **P2 granted.** Thresholds keep exact tokens; sizes feed only suggestions a person
   reads (`put` in `sizes.go` writes nothing when the count is `bad`). The wording must say
   that a suggestion never becomes an action without a click, unless a person set that
   key's auto level to `apply`. The `apply` level has its own amendment.
3. **P3 granted for reading only.** Writing is deferred: `importFromHost` already carries
   the Mac's files, so a person edits there and restarts. The read path is built by the
   boundary builder with an independent review (R3).
4. **P4 granted.** The advisor may read the task text the person typed on the host.
5. **The `advisor` event** in the trace contract and **the `apply` level** with the limits
   of part B are granted. Each gets its amendment in `docs/v1-amendments.md`.
6. **The stage 1 cut is right**, with two additions: record each suggestion with what the
   person chose and what happened after; emit the `advisor` event from the first
   rule-based suggestion on.

### Stages

| Stage | Holds | After |
|---|---|---|
| 1 | interventions 1, 2, 3 of section 5, the record, the `advisor` event, `auto.*` keys with `off` and `suggest` | wave 12 |
| 2 | MCP allowlist, compact or pause at the act mark | wave 13 |
| 3 | hook set, managed settings, P3 read | waves 13 and 14 |
| 4 | local model advisor, then the `apply` level | stage 1 has recorded real runs; memory items that need P3 read wait for stage 3 |

A dependency on wave 13 or 14 reorders the work, it does not stop it. A guessed fact
(CTX-0, ADV-0) is checked in a VM or in the SDK by the managing session, written into
this file, and the design follows the result. An open design choice is decided by R1 to
R5 and these limits, with one line on why.

### B. The auto frame

One pipeline for all domains: observe, candidate, show with its reason, one action writes
a schema key at a level (G, A, P, R), record the suggestion, the choice and the outcome.

Each domain has one key `auto.<domain>`:

| Value | Meaning |
|---|---|
| `off` | Default. Aviary shows data only. |
| `suggest` | Aviary shows a suggestion. Nothing changes without a click. |
| `apply` | Aviary applies it and shows what it did, with one-click undo. |

Rules for `apply`:

- Only for keys that touch no boundary. Firewall, ports, shares and credentials never get
  `apply`.
- Only at run start or between turns, never during a turn.
- Only reversible actions. Every applied action is an event in the timeline.
- `auto.provider` picks `rules` or `local-model`. `local-model` is off by default and
  falls back to `rules` when the model is unavailable.

### C. The domains

- **Context (`auto.context`).** Signals: the gateway split, exact tokens, tools defined
  against tools called, MCP servers by name (P1). Suggests: the MCP servers this run
  needs, the autocompact mark, when to hand off to a fresh run. Apply: the MCP set at run
  start (`--mcp-config`, `--strict-mcp-config`) and the autocompact value; depends on
  stage 2.
- **Memory (`auto.memory`).** Signals: the size of each file loaded on every request
  (`CLAUDE.md`, memory files, skills, agents, commands) and which skills and agents were
  ever used. Suggests: the `importFromHost` items this run or project needs, a large file
  to trim, skills never used. Apply: the import set at run start only (a host-side
  choice, no write into the VM). Files that exist only in the VM need P3 read (stage 3).
- **Model (`auto.model`).** Signals: the task text, past runs of the project (model,
  effort, outcome, tokens), the weekly usage mark. Suggests: a model and an effort level,
  only from `models` and `effortLevels` of the agent definition. Apply: at run start only;
  never a model switch inside a run.
- Network is not part of this plan. If added later it gets `suggest` only.

### D. The local model advisor

- Apple `FoundationModels` on the host, behind `SystemLanguageModel.default.availability`
  at run time and `#available` (the package targets macOS 15, the model needs macOS 26).
- ADV-0 before any build: the real context window and the availability states, checked in
  the local SDK. The 4k window is a guess until then.
- Input: host-side data only: the task text the person typed (P4), names, counts, sizes.
  Never tool results, never content from inside the VM.
- Output: a typed choice from a closed list (`@Generable`), checked against the schema
  before use. A wrong or empty answer falls back to the rule.
- The model only ranks and picks among candidates the rules already allow.
- Nothing leaves the Mac. No tokens are spent.
- Fine-tuning is later, on the recorded data; an adapter is tied to the OS base-model
  version.
- If the model is not available on this Mac: build the provider behind the availability
  check, test the fallback to rules, and say what was not exercised.

### E. Aviary's own calls in the timeline

- A new event kind `advisor` in `docs/trace-contract.md`. Fields: `domain`, `provider`
  (`rules` or `local-model`), `modelVersion`, `inputBytes`, `durationMs`, `suggestionId`,
  `result` (`shown`, `accepted`, `dismissed`, `applied`, `undone`, `fellBack`).
- No content in the event: no task text, no model answer text.
- `TraceLanes` shows it in a lane of its own with a colour token of the design system.
- Each row opens the suggestion, its reason and the undo action.

### F. Recording

- One record per suggestion: the signals used (names and numbers only), the candidate,
  the provider, the person's choice, and the outcome of the run (tokens, turns,
  compactions, finished or not).
- Stored locally through `daemon/aviaryd/Telemetry/`. Export is the person's own action.
- This record judges the rules and is the only data set for the local model.

### New tasks

| Task | Stage | Holds |
|---|---|---|
| CTX-REC-1 | 1 | the record of suggestion, choice and outcome |
| CTX-TRACE-1 | 1 | the `advisor` event, the trace-contract amendment, the lane and its colour |
| CTX-AUTO-1 | 1 | `auto.<domain>` and `auto.provider` in the schemas, the Settings tab and the CLI as two faces of the same keys (`off` and `suggest` only) |
| ADV-0 | before 4 | the FoundationModels facts, checked in the SDK |
| ADV-1 | 4 | the local-model provider behind the same pipeline |
| ADV-2 | 4 | the `apply` level, its amendment, an independent review |

Each finished and tested task is committed and pushed. No tag. A report to the owner at
the end of each stage: what changed, what was and was not exercised, what is left.

### Stage 1 state (5 December 2026)

Built: CTX-0, CTX-CFG-1, CTX-DAEMON-1, CTX-APP-1, CTX-APP-2, CTX-CLI-1, CTX-CLI-2 (the
suggestions and the export in the CLI), CTX-REC-1, CTX-TRACE-1, CTX-AUTO-1.

Left, with the reason:

| Part | Ruling | Why it is left |
|---|---|---|
| `aviary context <run> compact` | X9 | No daemon call tells the CLI that the agent's turn has ended, and X6 allows typing only then. It needs a daemon call that types into the agent terminal after its own check. |
| A Compact button in the side bar | X6 | The Context tab has it; the side bar shows the numbers only. |
| Compact and Clear for an agent definition the person wrote | R1 | The command text comes from the bundled definitions only, so no text from a file the VM or a project can reach is ever typed. |
| Suggestions in the app at `auto.context = apply` | section 10 B | `apply` is refused by the daemon until stage 4 (ADV-2). |

Decision on the turn check (review of CTX-APP-2, finding M2): the app takes the turn as
ended only when the newest main request stopped with `end_turn` and nothing of any class
came after it. It fails closed, because C44 forbids a reader to ignore an event for its
class. Cost: a side request after the turn keeps Compact and Clear off until the next turn.

### Stage 2 plan (5 December 2026)

Survey by a read-only agent on 5 December 2026; its findings are in the briefs. Amendments
C46 and C47 hold the behaviour. Choices, each with its reason:

| # | Choice | Why |
|---|---|---|
| S1 | The allowlist uses `--strict-mcp-config` with a generated file sent as a home file (`ConfigureRun.homeFiles`), not the managed key `allowedMcpServers` | no new guest message and no image rebuild; the managed layer comes with stage 3, which plans managed settings anyway |
| S2 | An empty list means no server | "allow nothing" is a real wish; "not set" already means no change |
| S3 | The servers come from the project's `.mcp.json` on the Mac only | it is the only source the daemon sees, and the agent cannot change the Mac's copy |
| S4 | The file is `/home/agent/.aviary/mcp.json`, mode 0644 | no root path exists per run; the limit is written in C46 |
| S5 | Somebody typed since the turn ended: the daemon does not type and records `fellBack` | Aviary must not mix its command into the person's text |
| S6 | An act is an `advisor` event (`passedActMark`, `applied` or `fellBack`) | one place in the timeline for what Aviary did by itself; no new result value |
| S7 | Pause at the mark also with a person attached | standby wakes at the first key |
| S8 | `aviary context <run> compact` and `clear` are built now | the daemon's check for `atAct` makes them possible; closes a stage 1 gap |

Tasks: CTX2-CFG (schema, key, the two refusals lifted), CTX2-XPC (protocol 20), CTX2-MCP
(boundary: the `.mcp.json` reader, the home file, the arguments), CTX2-ACT (boundary: the
daemon types, the act mark), CTX2-APP, CTX2-CLI. CTX2-MCP and CTX2-ACT get an independent
review.

Guessed, to be shown by a real run with a signed-in agent (in the owner's test plan):
G1 strict mode loads only the file and ignores every other source; G2 the file's form;
G3 no approval prompt under strict mode; G4 the file is read at start only; G5 `/compact`
and Enter typed in one frame at an idle prompt run a compaction (or Enter needs its own
frame); G6 what typing into half-typed text does; G7 the compaction shows in the trace and
resets the mark.

### Stage 2 state (5 December 2026)

Built: all six tasks and CTX2-FIX, the fixes of the independent review (10 findings, all
fixed). Choices the review added, each with its reason:

| # | Choice | Why |
|---|---|---|
| S9 | Input counts as sent only when it ends with Enter; unsent input blocks the daemon's typing also after the turn ends | the daemon must never send the person's half-typed text (review N1) |
| S10 | The turn end counts only for a request of class `main`; no class does not count; the XPC call has the same check | a subagent's end must not open the door (F1, N3); it fails closed |
| S11 | `--mcp-config={file}` as one argument | the switch takes several values and would take the next argument (N4) |
| S12 | An allowlist on an agent without `mcpArgs` refuses the start | an ignored list looks like a limit (N5) |
| S13 | At 200,000 events the daemon does not act | reading only the newest events could act twice on one crossing (F3) |
| S14 | A held-back act is recorded once per crossing | the record's cap of 200 steps is shared with the clients (N6) |

Not verified: G1 to G7, and whether the class `main` reaches the gateway from the real
agent. Both are in section 25 of `docs/owner-test-plan.md`.

### Stage 3 plan (5 December 2026)

Findings from the code and facts from the Claude Code documentation
(code.claude.com/docs/en: hooks, managed-settings, managed-mcp), checked on 5 December 2026.
Nothing below ran in a VM.

Checked facts:

- A `PostToolUse` command hook replaces a tool's output with
  `hookSpecificOutput.updatedToolOutput`. For Bash the value is the object
  `{stdout, stderr, interrupted, isImage}`; for an MCP tool a string or a list of content
  blocks. A value of the wrong shape leaves the original output. Hook input: `tool_name`,
  `tool_input`, `tool_response`, `tool_use_id`. The `timeout` of a hook is in seconds.
- Managed settings also load `/etc/claude-code/managed-settings.d/*.json`, after the main
  file, in alphabetical order. Lists combine, single values are replaced.
- `allowManagedHooksOnly: true` blocks user, project and local hooks.
- `allowedMcpServers` holds entries `{"serverName": "<name>"}`. It also filters servers of
  `--mcp-config`. `allowManagedMcpServersOnly: true` makes the managed list the only one.

Rulings:

| # | Ruling | Why |
|---|---|---|
| S1 | The guest protocol goes to 6. `ConfigureRun` gets `systemFiles` (root-owned files under `/etc`, at most 4, 8 KiB in all) and `contextFiles` (the entries of S6). An image with protocol 5 still starts; these parts are off for it. | The pattern of protocols 4 and 5; the guest stays agent-neutral (R1) |
| S2 | The per-run managed settings are one drop-in file. The definition's `context.managedSettings` names it (`/etc/claude-code/managed-settings.d/50-aviary-run.json`). The daemon renders it and sends it at every start, with an empty object when nothing is set, so an old file never stays. The image's base file is not touched. | No merge in the guest; the checked drop-in folder |
| S3 | The file holds `allowedMcpServers` and `allowManagedMcpServersOnly` when `run.agent.mcp.allow` is set, and `hooks` when a hook set is on. The strict config of stage 2 stays. | Closes the "Limit" of C46: the agent's user cannot change a root-owned file |
| S4 | The hook set "aviary-context" has one hook in this stage: `PostToolUse` runs `/usr/local/libexec/aviary-guest hook cap-output`. It cuts Bash output and MCP text over 32 KiB to the first and last 12 KiB and a line that says how much was cut. Any other shape is left as it is. The hook's part of the settings file is a resource of the app, one file per agent and set. | The guest binary is already root-owned and in the image; no script, no interpreter; a wrong shape fails safe |
| S5 | The hook set does not report compaction and subagent ends to the trace. | The gateway already gives both (the request class, the context drop). A report needs a new channel from the agent's user to the root guest |
| S6 | P3 read: the definition's `context.files` names the entries (id, title, base `home` or `workspace`, a relative path, file or folder). The daemon sends them in `ConfigureRun`. A new request lists an entry (a folder: its regular files, three levels, at most 64, sorted) or reads one file by entry id and number. No path comes from the client. | The owner's answer to P3 |
| S7 | A read returns at most 256 KiB of the file's start and the file's full size. | A control frame holds 1 MiB with its JSON and base64; the bulk channel carries one transfer and belongs to the start and the end of a run |
| S8 | The guest reads as the agent's user, in a child process with the agent's uid and gid, with `O_NOFOLLOW` at every step, regular files only. | A link or a file the agent cannot read must not be read with root's rights |
| S9 | The daemon treats the answer as untrusted: counts and sizes are checked against the limits, the text is decoded as UTF-8 with replacement. The app shows it as plain text and the CLI removes control characters. XPC protocol 22. | R3 |
| S10 | `run.agent.hookSet` at G and P: `none` or a set the definition names. A set with an image of protocol 5 refuses the start and says to rebuild. | Section 3 |

Tasks, in this order (S3-APP and S3-CLI together):

| Task | Agent | Files |
|---|---|---|
| S3-PROTO | builder-boundary | `ControlMessage.swift`, `proto/{run,control,limits}.go`, the fixtures, the tests that pin 5 |
| S3-GUEST | builder-boundary | `run/systemfiles.go`, `run/contextfiles.go`, the `hook cap-output` command, `agent/control.go`, tests |
| S3-KEY | builder | the key `run.agent.hookSet`, the definition's `context.files`, `claude-code.json`, the hook resource |
| S3-DAEMON | builder-boundary | the rendered file and `ConfigureRun`, `GuestChannels` request and answer, the XPC calls, protocol 22 |
| S3-APP | builder | the files of the Parts section and their text view |
| S3-CLI | builder | `aviary context <run> files` and `show` |
| S3-REVIEW | independent review | the guest's writes and reads, the hook, the daemon's handling of the answer |

### Stage 3 state (5 December 2026)

Built: S3-PROTO, S3-KEY, S3-GUEST (in two parts: the system files and the hook; the read of
the files), S3-DAEMON (in two parts: the rendered file; the read path and XPC 22), S3-APP,
S3-CLI, the review and its fix round. Amendment C49. Guest protocol 6, XPC protocol 22.

Choices made while building, where the plan was silent:

- The system files of a start are at most 8 KiB in all (the plan's first number was 64 KiB),
  so the largest `configureRun` stays inside one frame; the daemon's rendered file is at
  most 6 KiB.
- `managedSettings` must lie under `/etc/<agent id>/`. A hook set or agent name that starts
  with `.` is refused.
- File names are compared by their bytes on both sides, so two names that only differ in
  their Unicode form are two files.
- Invisible format characters are replaced like control characters. A joined emoji is
  therefore shown as its parts.
- A hook input over 16 MiB is passed on uncut: the hook must never fail a tool call.
- `aviary context <run> show` replaces control characters itself and does not rest on the
  daemon's cleaning.

The independent review (`.build/ctx3-review.md`, not committed): no high finding, 1 medium,
8 low. All fixed, each with a test that fails without its guard, except:

- L7 (a request that could wait for ever) has its second guard and a comment, but no test:
  the fakes cannot deliver an answer between the two steps.
- L1 keeps a very small gap: the child is reaped and its exit is not yet taken.
- A refused context answer closes the run's control channel for that boot. A test now
  states this outcome; whether a dropped answer would be better is open.

Not exercised: a real VM, the guest as root, the change to the agent's user, the real
Claude Code (its reading of the drop-in folder, the MCP limit and the hook's output), the
real app. Section 27 of the owner's test plan lists the steps.

Measured: 13 agents, about 1,196,000 tokens, 737 tool calls and 102 minutes of agent time;
one full gate.

### ADV-0 result (5 December 2026)

Checked in the local SDK (macOS SDK 27.2, `FoundationModels.swiftinterface`) and with a small
compiled probe on this Mac (macOS 27.2.1, build 26B131).

| Fact | Result |
|---|---|
| Availability | `SystemLanguageModel.default.availability` is `available` or `unavailable(reason)`. The reasons are `deviceNotEligible`, `appleIntelligenceNotEnabled` and `modelNotReady`. The API needs macOS 26.0. |
| On this Mac | `available`. So the provider can be exercised here. |
| Context window | `contextSize` is 4096 tokens on this Mac. The SDK returns the fixed number 4096 before macOS 27 and the model's own number from macOS 27 on. The guess of 4k was right. |
| Counting tokens | `tokenCount(for:)` exists from macOS 26.4 and is async. Aviary does not need it: it limits the prompt by bytes. |
| Typed answer | `@Generable` on a Swift enum and `LanguageModelSession.respond(to:generating:)` give a value of that enum. The probe got one of three cases back. |
| Time | 3.6 s for the first call, about 0.5 s for the next. |
| Errors | `LanguageModelError` (macOS 27) and the older `LanguageModelSession.GenerationError`: context size exceeded, rate limited, guardrail violation, refusal, unsupported language, assets unavailable, decoding failure, concurrent requests. Each one means "fall back to the rules". |
| A second model | The SDK also has `PrivateCloudComputeLanguageModel` (macOS 27). It sends data off the Mac. Aviary must never name it. |

The design follows: stage 4 is planned in `docs/plans/context-stage4-plan.md`.

### Stage 4 state (5 December 2026)

Built: ADV-0, ADV-1-D, ADV-2-D, ADV-APP, ADV-CLI, the independent review and its fix round.
Plan and rulings: `docs/plans/context-stage4-plan.md`. Amendment C50. XPC protocol 23.

Choices made while building, where the plan was silent:

- The applied record is kept also when its event cannot be written. Undo works past the 200
  steps of a run.
- A cut event list of the earlier run applies nothing; the read stops at 20,000 events.
- The rules read the earlier run at the level `apply`, so a run that started at `off` or
  `suggest` still gives its numbers.
- The CLI asks for an order only with two or more suggestions. The app asks once per set of
  ids and clears the old order until the answer comes.
- A second undo answers "nothing to undo" and exits 70 in the CLI.

The review (`.build/adv-review.md`, not committed): no high finding, 4 medium, 7 low.
Fixed: M1 (both clients took the act at the act mark for an applied size), M2 (the applied
size now holds from run to run), M3 (the model is asked outside the run's ledger hold), M4
(undo lowers the level only from `apply`), L1 (a size switch in the person's agent arguments
counts as a size a person set), L2 (a resumed run gets nothing applied), L4 (the limit of
20,000 events).

Left from the review:

- L3: the agent can cause a larger size for the next run through its own compactions. The
  size stays in the agent's range; said in C50.
- L5: a model call that fell back is kept for the run and its ids until the daemon
  restarts, also when the cause was the deadline.
- L6: a call counts as a step when the model is not available; said in C50.
- L7: `rankAdvice` reads the run's rule events before it looks in its cache.

Not exercised: the real app and daemon, a real VM, the write of the project file by undo
(a stand-in was used), a Mac without the model (a stand-in was used). The real model was
asked three times through `LocalModelRanker` and picked a suggestion each time.
