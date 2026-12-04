# Roadmap after wave 10

Asked by the owner on 4 December 2026, after his real run of wave 10. He asked for all of it
to be looked into, planned and built. This file orders the work. Each wave has its own plan
with its rulings; this file holds only the order and the decisions that span waves.

The facts behind it are in two findings files of 4 December 2026 (in `.build/`, not
committed): `w11-find-models.md` and `w11-find-config.md`. Their main points are repeated in
the wave plans.

## What the owner asked for

1. The Model picker shows three models; the VM's `/model` shows five; a request to
   `/api/claude_code/settings` answers 404. Use exactly the names the agent uses.
2. The base image builds by itself when it is missing or out of date. There will be several
   images.
3. The button of the shell part moves to the bottom and works like the side bar toggles.
4. A Settings tab per run: ports from the VM to the Mac, further folders of the Mac in the
   VM at the same path, and a notice when the Mac's copy changed.
5. All of it as CLI flags, short and long, with full documentation in the CLI.
6. Sign-in: the person chooses the way (API key, subscription and others); Aviary runs the
   setup itself; changeable in Settings, in the CLI and for one session.
7. A firewall in Settings: by domain, address and country; North Korea blocked from the
   start; a list of hosts that bypass the proxy.
8. A golden image and settings per project.
9. Later: other agents (Codex, Droid, opencode). Everything per agent, modular.

## Order

| Wave | Content | Why here |
|---|---|---|
| 11 | Model list from the newest Claude Code with the agent's own names; base image built by the daemon, by itself, also beside a run; shell toggle in a bottom bar | Faults of the real run; small; no specification change |
| 12 | Run Settings tab; settings model per run and project; CLI short and long flags, `aviary help` reference, cpus and memory; further folders (volumes); notice of a changed Mac copy | The frame the later waves put their settings into |
| 13 | Port forwarding; firewall by address, range and country with the default block; bypass list | New paths through the VM boundary; each needs an amendment and a review |
| 14 | Sign-in per agent: the definition's sign-in block, the ways of Claude Code, Aviary's own setup step, Settings, CLI, one session | Needs the settings frame; real credentials |
| 15 | Golden image per project; more than one base image | Changes ADR 0006 points; needs the daemon's own base build of wave 11 |
| 16 | A second agent, to prove the per-agent parts | Needs 14 and 15 |

## Decisions that span the waves

- **R1 Per agent.** Each new part reads what is agent-specific from the agent definition
  (`AgentDefinition`, `apps/Aviary/Resources/agents/*.json`): sign-in ways, the model list
  reader, network rules, the decoder. No new code names `claude-code` outside the definition
  and the code the definition selects by a key. Hard-wired places that exist today
  (`docs/adding-an-agent.md`) are moved when a wave touches them, and all of them by wave 16.
- **R2 Settings have one model.** A setting is a schema key with its levels (G, A, P, R).
  The Settings tab and the CLI flags are two faces of the same keys. A flag has a long name
  and, where it is used often, a short one. The CLI reference is made from the same text as
  `--help`.
- **R3 The boundary rules stay.** A new path into or out of the VM (ports, a further share,
  passthrough) is an amendment with its reason, built by a boundary builder, and reviewed
  independently before its commit. The defaults stay closed: no port, no further folder, no
  bypass host unless the person names it.
- **R4 The cause of the short model list in the VM.** The gateway and the 404 are not the
  cause (the 404 is Anthropic's answer for "no managed settings"; the gateway passed the
  request unchanged). The VM signs in with the token of `claude setup-token`, which
  seems to carry no profile scope, so Claude Code shows its built-in rows. This is a
  well-supported guess, not proven. A full model name can still be passed; whether the
  account's models then work with that token is a step of the owner's test plan. A
  sign-in that carries the account is part of wave 14. A bypass list does not help here.
- **R5 Real credentials.** A step that needs a real account or key looks in Vault first; if
  it is not there the step is left and written into the owner's test plan.
