# ADR 0006: the scope of the first version

Date: 13 November 2026. Status: accepted. Decided by: Kousha Ghodsizad.

## Context

The specification describes a complete product: twelve milestones, two guest systems, three agents, four dimensions each in two settings, about twenty-five views and eleven test suites. A design review on 13 November 2026 (five reviewers, both source documents read in full) put the whole of it at roughly a year of work for one developer, and found that parts of it cannot run on the development Mac (16 GB of memory, about 22 GB of free disk).

The owner wants a first product that works and keeps its core promises, not a complete one. A few exceptions left as TODO are acceptable.

The core promises are: the agent runs in a VM; its network is limited and recorded; credentials stay on the host; changes are reviewed before they reach the project; the record is honest about who observed what.

## Decision

The first version (called v1 below) is cut as follows. Nothing here changes a mandatory control (spec 7.1). Each control holds unchanged, or holds trivially because the relaxed option does not exist yet.

| Area | In v1 | Deferred |
|---|---|---|
| Guest system | Linux (Ubuntu 24.04, arm64) | macOS guest (M10) |
| Agents | Claude Code | Codex, Droid, custom agents, the Agent configuration level, import of host settings |
| Guest user | `agent` (unprivileged, no sudo) | `root`, declared users, the `guest-root` trust class |
| Filesystem | Isolated workspace | Direct mount |
| Change handling | Manual apply at run end, with journal and undo | Automatic apply |
| Network | Allowlist and Open modes, HTTP and HTTPS only. Any other protocol is blocked and recorded | Opaque TCP and UDP relays, tcp rules, TLS passthrough, QUIC, `av-egress`, system proxy support |
| Supply chain | None beyond the allowlist | `av-registry`, the cooldown, enforced `ignore-scripts` |
| Record | Host-observed only: gateway flows, the Anthropic decoder, share file changes, VM lifecycle, the hash chain | Guest sensor, hook bridge, OpenTelemetry receiver, correlation nesting, monitor pause rules, canaries |
| Images | One base image for Claude Code; a project image built from `image.packages`, `image.steps` and `image.verify`; current and previous version kept | Typed sections for runtimes, tools, users, files and env; custom base images; weekly automatic rebuilds; version pins; concurrent builds; warm VMs |
| Configuration | YAML in `~/.aviary/`, kinds Global and Project, schema validation, precedence defaults, Global, Project, Run, with origins; the frozen effective configuration stored with each run | Migrations, save history, the file watcher, forms that rewrite YAML |
| Screens | Runs, Run detail (Timeline, Network, Info), Review, Projects with the YAML view, Settings (credentials, terminal), Setup, notifications, a minimal menu bar | Dashboard, Files and Logs tabs, History, New Run sheet, Agents page, Virtual Machines page, project forms and Builds tab |
| Tests | The suites of spec 17 for what is in v1, run as `agent` in Isolated workspace | S-13 and S-14; cases for deferred features; 24-hour fuzzing for every parser (kept only for the frame, HTTP and vsock parsers before release) |

This limits decisions D3 (guest OS), D5 (filesystem access), D6 (change application), D7 (network policy) and D9 (guest user) of the specification for v1 only. The decisions themselves stand; the deferred options return in later versions without a new design.

## Consequences

- Milestones M8 (other agents), M9 (scale) and M10 (macOS guest) leave v1. The remaining milestones are trimmed and reordered in [the v1 amendments](../v1-amendments.md).
- The profiles `direct` and `full-access` do not exist in v1. `strict` and `open-network` do.
- Spike 3 of ADR 0005 (replacing a running VM's share) is dropped, because warm VMs and Direct mount are deferred.
- The schemas and the daemon must still not assume a single agent, a single guest system or a single guest user in their data model, so the deferred options can return. The assumption lives in validation ("other values are refused in this version"), not in the types.
- Everything deferred is listed in the v1 amendments so it is not mistaken for a gap.

## Amendment (6 December 2026, premium plan phase E)

The Images row changes. In v1: one base image per agent; a project image built from
`image.packages`, `image.steps` and `image.verify`; golden images made by hand per project
path and agent, with versions and a tag. Version pins by tag are in v1. The rest of the
deferred list stays. Details and the MC-2 wording: amendment C58 in
[the v1 amendments](../v1-amendments.md).

## Amendment (6 December 2026, premium plan phase F)

Agents: Claude Code and Codex (API key only). Codex signs in with an OpenAI API key and has no
ChatGPT sign-in. The record row "the Anthropic decoder" becomes "a decoder per model API".
Details: amendment C59 in [the v1 amendments](../v1-amendments.md) and
[the Codex facts](../agents/codex-facts.md).
