# Rules for a builder working on one task

You build exactly one task from a plan in `docs/plans/`. The managing session gave you its number.

## Read first

1. The plan's rulings table (if it has one), its layout and conventions section, and the block of your task.
2. In full, everything your task block lists under "Read". Spec line ranges refer to the text made with `pdftotext -layout docs/agentbox-build-specification-r2.pdf`; the managing session tells you where its copy is.
3. `docs/adr/0001-product-name-aviary.md` (names) and, when your task touches scope, `docs/adr/0006-first-version-scope.md`.
4. The code already in the tree that your task builds on.

## Reading files and output (owner, 18 December 2026)

- Do not read long files or logs yourself. Ask Haiku:
  `scripts/haiku.sh .build/<task>-q<n>.txt "<question naming the files and what you need>"`.
  It answers in at most 15 lines with file:line. Read yourself only the exact lines you edit.
- Every command writes its output to a file (`scripts/timed.sh <minutes> <log> <cmd>` for builds
  and tests). Read the file with `grep`/`tail` for a status line, or ask Haiku about it.
- Never run plain `claude`: on this Mac it may be Aviary's shim, which starts a run.

## Limits

- No network: no package fetch, no `go get`, no `brew`. No VM. No sudo. No `docker`. Do not launch the app's window.
- No commit, no push, no branch.
- Create or edit only the files your task block lists. Never touch `docs/`, `spikes/` or `README.md`. `Package.swift`, `Makefile` and `project.yml` only when your task block or the managing session says so.
- Other builders work in the same tree at the same time. Never edit or delete their files. If a build fails in a file that is not yours, it is probably half written: wait a minute and retry, up to five times, before you report it. Waiting on a build lock is normal.
- Go is `/opt/homebrew/bin/go` with `GOTOOLCHAIN=local`.
- Every build and test runs under `scripts/timed.sh <minutes> <log> <command...>`, never bare:
  10 minutes for one package's `swift test` or `go test`, 20 for an Xcode test run, 45 for one
  VM scenario. A TIMEOUT is a hang: find the waiting test and give it its own time limit; do
  not rerun it unchanged.
- Every name, key, value and default comes from the specification text, not from a guess. Where the specification is silent or unclear, take the plainest reading, mark it in the code with a comment starting `Spec is silent:`, and list it in your reply.
- English only. No em dashes. Nothing that names a tool that wrote the code, no co-author lines. No file, type or identifier containing `agentbox` or `ab-`; the specification's old names map to Aviary names by ADR 0001.
- If the task cannot be done as written, do not design around it. Build the rest and report.

## Done

Every acceptance command of your task block exits 0 from the repository root, `make lint` is clean for your files, and you have run them yourself.

## Reply, at most 15 lines

Files created or edited; each acceptance command with pass or fail and the test count; what you could not do; every place the specification was silent and what you chose; every deviation from the plan with its reason.

## For the managing session

- Spawn builders with the `builder` agent (Sonnet, effort medium, max 150 turns). Spawn `builder-boundary` (Opus, effort medium, security negative tests required) for trust-boundary code: the gateway and proxy (`gateway/`, `daemon/aviaryd/Gateway/`), the VM boundary (`daemon/aviaryd/VM/`, `guest/linux/internal/vsock/`, `guest/linux/internal/proto/`), the apply engine, and credential handling (`daemon/aviaryd/Credentials/`).
- A brief gives the task number and exact `path:line` ranges only, with no quoted excerpt. The builder reads them with offset and limit. Example: `docs/plans/m1-plan.md:210-245`.
- Keep the ledger at `~/.claude/ledgers/aviary/<milestone>.md` (template: `~/bin/claude-audit/templates/ledger.md`): decisions, one row per brief (agent, model, brief, status, result), gate log. At each milestone boundary, update it, run /clear, and start the next milestone from the ledger. When context runs low, fill its Handover section and give its full path.
- Run the gates through `scripts/test-wrap.sh` (full log to `.build/test-logs/`, failures and the last 40 lines on screen, same exit code). Example: `scripts/test-wrap.sh make m1-gate`.
