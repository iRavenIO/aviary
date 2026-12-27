# start-plan

The vectors of the start plan: what `RunStartPlan.make` in
`daemon/aviaryd/Runs/RunStartPlan.swift` takes, and what it gives. Another language that ports the
function reads these.

| Path | What it is |
|---|---|
| `claude-code.json`, `codex.json` | One case for each start of the golden set (`../agent-start/`) that configures a guest |
| `texts/` | Each string of 200 bytes or more, named by its SHA-256. A case holds `@text:<name>` |

A case has `name`, `input` and `result`:

- `input`: `agent` (the id of a definition in `apps/Aviary/Resources/agents/`), `config`
  (`RunStartPlan.Config`) and `choices` (`RunStartPlan.Choices`).
- `result`: `configureRun` (the payload of the guest message) and `memoryNote` when there is one.

Run ids, placeholders, times and the project folder are fixed made-up values. No vector holds a
secret; a test checks it.

The files are generated: never edit them by hand. `make vectors` compares them with the code, and
`make vectors-write` writes them again. The suite is `RunStartPlanVectorTests` in `AviaryRunsTests`.
