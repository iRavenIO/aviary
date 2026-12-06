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

In development. The run path works on the owner's Mac: `aviary run` starts Claude Code in a
fresh VM, the terminal is the user's own, and the changes come back as an output folder. The
network gateway, the keys kept on the Mac, the review of changes and the timeline are not built
yet. The state of the work is in [docs/HANDOVER.md](docs/HANDOVER.md), the order of the rest in
[docs/plans/roadmap.md](docs/plans/roadmap.md).

## Preview build

Every run of the preview goes through its gateway, and your keys stay on this Mac: the VM
gets only placeholders. The Dashboard warns while a run has an open network (amendment C61).

The preview is an unsigned Debug build of the app for the owner's own Mac. It is not a release
and is not handed to anyone else.

What works in it:

- The app starts its own background service at launch and removes it at quit.
- Dashboard, Runs (list, details, Stop, the output folder), Images (the base image and its
  build, with the build output) and Settings (read-only).
- `~/.aviary-preview/bin/aviary run`, typed in a project folder, starts a run. The app changes
  no shell file and no `PATH`.

What does not work yet, and is shown as "Coming soon" with no control: Review, Timeline,
Gateway.

The preview keeps its files apart from a later release: `~/.aviary-preview` and
`~/Library/Application Support/Aviary Preview`.

To build and open it (needs Xcode, Go and `xcodegen`):

```sh
make app
open .build/xcode/Build/Products/Debug/Aviary.app
```

The steps to test it by hand are in [docs/owner-test-plan.md](docs/owner-test-plan.md),
section 5.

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

Aviary is source-available under the Functional Source License 1.1 with an Apache 2.0 future
licence (SPDX: FSL-1.1-Apache-2.0), see `LICENSE`. Any use other than a competing use is
allowed. Each version also becomes available under the Apache License 2.0 two years after its
release.
