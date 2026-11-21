# Aviary

Aviary runs coding agents (Claude Code, Codex, Droid) inside disposable virtual machines on a Mac, with limits on what they can touch and a record of what they did that is kept on the Mac, outside the agent's reach, and says for every event who observed it. The user keeps launching and talking to the agent in their own Terminal.

Aviary is part of the iRaven product family:

| Name | What it is |
|---|---|
| iRaven | The brand |
| Muninn | Memory |
| Huginn | The model for the people of one tenant |
| Aviary | Agents running in VMs on the Mac, with limits and monitoring |
| SUSU | The assistant (to be introduced later) |

## Status

Spike phase. There is no product code yet, only throwaway experiments under `spikes/`. The first of three technical spikes is done (the network door, `docs/spikes/s1-network-door.md`); after the spikes come the milestones of the build specification, cut to a first version (ADR 0006).

## Documents

| Document | What it holds |
|---|---|
| [docs/project-definition.md](docs/project-definition.md) | What Aviary is, its scope, guarantees, architecture, naming, roadmap and open questions. Start here. |
| [docs/agentbox-build-specification-r2.pdf](docs/agentbox-build-specification-r2.pdf) | The build specification, revision 2 (12 November 2026), 166 pages. Written under the working name AgentBox. It is the source of truth for behaviour. |
| [docs/negahban-research-proposal.pdf](docs/negahban-research-proposal.pdf) | The research proposal the specification grew from, written under the working name Negahban. Background and sources only; where it differs from the specification, the specification wins. |
| [docs/v1-amendments.md](docs/v1-amendments.md) | Where the first version differs from the specification: corrections from the design review, the build order, and what is deferred. |
| [docs/adr/](docs/adr/) | Decisions that change or add to the specification. |
| [docs/development-agent-prompt.md](docs/development-agent-prompt.md) | The brief for the agent that writes the code. |

## Names in the older documents

The specification and the proposal use older names. Read them as follows:

| In the documents | In this project |
|---|---|
| AgentBox, AgentMicro, Negahban | Aviary |
| `agentboxd`, `negahband` | `aviaryd` |
| `agentbox` (command) | `aviary` |
| `~/.agentbox/` | `~/.aviary/` |
| `ab-netstack`, `ab-proxy`, and the other `ab-` helpers | `av-netstack`, `av-proxy`, and so on |

The full mapping is in [ADR 0001](docs/adr/0001-product-name-aviary.md).

## Licence

PolyForm Noncommercial 1.0.0, see `LICENSE`. Personal and other noncommercial use is allowed;
commercial use is not.
