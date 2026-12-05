# M5 wave 14: sign-in per agent

Fourth wave of `docs/plans/roadmap-after-wave10.md`. Asked by the owner on 4 December 2026.
Planned on 5 December 2026 under the standing go-ahead. Builders follow
`docs/plans/builder-rules.md`. One owner per file. The managing session runs the checks
after each task.

## What the owner said

- The person chooses the way to sign in (API key, subscription and others).
- Aviary runs the setup itself.
- The way can be changed in Settings, in the CLI and for one session.

## What exists (from `.build/w14-find-signin.md`, 5 December 2026, not committed)

- The VM never holds the secret (rule MC-4). The Keychain holds it, `av-injector` puts it
  on the request in place of a placeholder, and the guest gets the placeholder in
  `ANTHROPIC_API_KEY` or `CLAUDE_CODE_OAUTH_TOKEN`.
- One slot, `anthropic`, holds one secret with one header form. To change the way the
  person replaces the slot. So two ways cannot be stored together, and one run cannot pick.
- The definition's `credentials` block is not read. `RunAgentCredential.builtIn` repeats it
  in code. The slot name and the host are fixed in code in four places.
- The setup step only looks whether the slot has a secret. The person runs
  `claude setup-token` in Terminal and pastes the token.
- The CLI has `aviary credential set|list|remove`. No setting says which way to use.
- Only Claude Code's interactive login carries the account (the full model list). It keeps
  an access token and a refresh token in a file in the VM.

## Rulings

| # | Ruling | Why |
|---|---|---|
| N1 | The definition's `credentials` block is the sign-in block. Each choice gets `id`, `title`, `setup` and `hint`. The daemon reads it; `RunAgentCredential.builtIn` goes. | R1; the specification already names the block (12.1), so no second block |
| N2 | Claude Code has two ways in this wave: `api-key` and `subscription` (the token of `claude setup-token`). | Both keep the secret on the Mac |
| N3 | The interactive login, a Console login, federation, Bedrock, Vertex and Foundry are not built. | A refresh token or a cloud key would live in the VM (MC-4), or the request is signed over its body, which a header swap cannot do |
| N4 | A gateway bearer token (`ANTHROPIC_AUTH_TOKEN` with another base address) is not built. | It needs a model host other than the definition's; that is a rule change of its own |
| N5 | Each way has its own slot: `<slot>-<way id>` (`anthropic-api-key`, `anthropic-subscription`). The old slot `anthropic` still counts for the way whose header and format it has, while that way's own slot is empty. Nothing is moved or deleted. | Two ways stored together; no step on the owner's stored secret |
| N6 | A new key `run.agent.signIn` holds the way's id, at the levels G, A, P and R. `aviary run --sign-in <way>` sets it for one run. | R2; "for one session" |
| N7 | With no value the daemon takes the only way that has a secret; with two it takes the first in the definition's order. A named way without a secret refuses the start and says how to store one. | No silent change of account |
| N8 | The rule's credential name stays `anthropic`. At the start the daemon maps it to the slot of the run's way. The placeholder, the header check and the host check stay as they are. | The boundary code does not change shape |
| N9 | `setup` is `paste` or `hostCommand` with an argv from the definition. For `hostCommand` the app runs the command on the Mac in a terminal view of the setup step, reads the token from its output and stores it. The paste field stays beside it. | "Aviary runs the setup itself"; the paste is the way back when the output is not read |
| N10 | The token is found in the output by the `tokenPrefix` of the definition (`sk-ant-oat01-` for Claude Code) after terminal control codes are removed. The app keeps it in memory only, hands it to the daemon and clears it. The output is not logged. | Guessed fact G1; the secret takes the same path as a pasted one |
| N11 | The CLI gets `aviary sign-in [--agent <id>] [--way <id>]`: it lists the ways with their state, runs the host command in the person's terminal when the way has one, then asks for the secret with no echo. It reads nothing from the command's output. | C9: the CLI takes a secret from a no-echo prompt or stdin only |
| N12 | The Test button of specification 12.7 is not in this wave. | It is a new request path through the injector and needs a real key; recorded as left |
| N13 | The model list question of R4 stays open. | No way of N2 is known to carry the account |

Guessed facts, to be checked by the owner's run (section 26 of the test plan):

- G1: `claude setup-token` prints the token with the prefix `sk-ant-oat01-` in plain text.
- G2: the command works when Aviary starts it in a pseudo terminal that is not a login shell.
- G3: with both variables possible, Claude Code takes the one the run sets and asks nothing
  new at the first start.

## Tasks and owners

| Task | Agent | Files | Holds |
|---|---|---|---|
| W14-DEF | builder | `daemon/aviaryd/Images/AgentDefinition*.swift`, its tests, `apps/Aviary/Resources/agents/claude-code.json`, `daemon/aviaryd/Runs/RunParts.swift` (`RunAgentCredential`), `LiveRunParts.swift:640-656` | N1, N2: the block decoded with its checks; the built-in copy removed |
| W14-KEY | builder-boundary | `SettingsTypes.swift`, `SettingKeyTable.swift`, `RunTypes.swift`, `ProtocolVersion.swift`, `schemas/defs-v1.schema.json` and generated files, `ProjectSettings.swift`, `RunCoordinator.swift`, `LiveRunParts.swift` (`RunGateways.prepare`), tests | N5 to N8: the key, the start field, the slot of a way, the refusal; protocol 21; the call that lists the ways of an agent with their state |
| W14-APP | builder | `apps/Aviary/Core/Sources/CredentialsModel.swift`, `SetupModel.swift`, a new `SignInSetup.swift`, `Features/Settings/CredentialsSection.swift`, `Features/Setup/*`, tests | N9, N10: ways from the daemon, the host command in the setup step, the token read, the paste field |
| W14-CLI | builder | `cli/aviary/SignInCommand.swift`, `Run/RunCommand.swift`, the command list, tests, `docs/cli-reference.md` | N6, N11 |
| W14-REVIEW | independent review | `RunGateways.prepare`, the slot mapping, the refusal, the token read and its clearing | before the commit |
| W14-DOC | managing session | amendment C48, `docs/adding-an-agent.md`, test plan section 26, handover | |

Order: W14-DEF, then W14-KEY, then W14-APP and W14-CLI together, then the review, the fix
round and one full gate.

## Checks

After each task the tests of its package. One full gate at the end
(`zsh .build/w6-gate.sh w14`).

## Result (5 December 2026)

Built: W14-DEF, W14-KEY (in two parts: the key and the slot of a way; the `signInWays`
call), W14-APP (the Core, then the views), W14-CLI, the review and its fix round. Amendment
C48. XPC protocol 21.

Choices made while building, where the plan was silent:

- A stored way slot with a header or format that is not its way's is refused even when no
  way is named. A wrong record never makes the daemon fall back to another account.
- With several credential slots in a definition, a way id that belongs to another slot
  leaves this slot to the choice of N7.
- The app's host command gets a short environment (`HOME`, `USER`, `LOGNAME`, `SHELL`,
  `LANG`, `LC_*`, `TMPDIR`, `TERM`, `PATH`), only absolute PATH folders, and a program name
  without `/`.
- The token reader takes the longest run of token characters after the prefix (at least 20),
  a newline or a cursor move ends a run, and the pseudo terminal is never under 200 columns,
  so a token is not cut by the width.
- `aviary sign-in` runs the host command only at a terminal. With a piped secret it does
  not run it.

The independent review (`.build/w14-review.md`, not committed): no high finding, 3 medium,
8 low. Fixed: M1 to M3, L1 to L6. Left:

- L7: `RunGateways` lists every stored record to find the ways' slots, so one record that
  does not decode refuses every start of an agent with a sign-in block. It fails closed. The
  fix needs a call in `daemon/aviaryd/Credentials` that reads one slot's metadata.
- L8: the run's record does not name the way it took. With N7, storing an API key later
  changes the account of the next run without a trace of it. To do with the trace contract
  in a later wave: the way id on the `Run started` event.

Not exercised: the real app, a real VM, a real credential, `claude setup-token` (G1 to G3).
The views were compiled with `make app` and never opened.
