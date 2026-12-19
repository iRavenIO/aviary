# Aviary: project definition

Date: 13 November 2026. Owner: Kousha Ghodsizad.

This document defines the project in a few pages. It does not replace the build specification (`agentbox-build-specification-r2.pdf`, called "the specification" below); it says what the project is, what was decided after the specification was written, and in what order the work happens. Section numbers such as "spec 7.1" point into the specification.

## 1. What Aviary is

Aviary is a native macOS app that runs coding agents inside disposable virtual machines, while the user keeps typing `claude`, `codex` or `droid` in their own Terminal.

By default the agent:

- works on a copy of the project, not the project itself;
- reaches only the network destinations its rules allow;
- runs as an unprivileged user inside the VM;
- never holds the user's real credentials.

Each project can relax any of these on purpose. Aviary always shows which choices are in effect, and what it can and cannot see.

The first version is smaller than the full design: Linux guests, Claude Code, the unprivileged user and a copy of the project only (section 8 and [ADR 0006](adr/0006-first-version-scope.md)).

## 2. The problem

- A coding agent runs with the user's rights: it can read every secret, change any file and reach any server.
- Permission prompts do not hold up in practice; people approve almost all of them.
- After a run it is hard to know what the agent did, because its transcript is written by the agent itself.
- Projects differ. One needs Node and a registry, another needs Xcode, root or the open internet. One fixed sandbox fits none of them well.

## 3. Who it is for

Developers on Apple silicon Macs who use coding agents daily, often several at once, and want them to work unattended without risking the Mac, their secrets or their repositories. Version 1 is for a single user; team policy is out of scope.

## 4. Principle

Maximum security by default, flexibility by choice, transparency always.

A less restrictive choice is a feature. A silent downgrade, a hidden limitation or an overstated guarantee is a defect. A relaxed setting comes only from a file the user edits or a control the user operates, is shown before every run, and is recorded with the run.

## 5. What always holds

The specification lists thirteen mandatory controls (spec 7.1) that no setting can change. The ones that shape the product most:

- The agent runs only inside a VM. Aviary has no way to run it on the Mac.
- A run VM has exactly one share of host files: the run's copy of the project, or the project folder itself. Nothing else on the Mac is reachable.
- Real credentials never enter a VM. The VM holds placeholders; a host process adds the secret, only for the rule that names it.
- All guest traffic passes through a host gateway and is recorded. Monitoring has no off switch.
- The Mac's own addresses, loopback and link-local addresses are never reachable from a VM. Other private ranges are reachable only when a project lists them.
- Policy is read only from the user's configuration folder. Files inside a repository are never policy.
- Every recorded event carries who observed it; nothing reported from inside the VM is shown as observed by the host.

Two limits belong beside these. "Real credentials" means the ones in Aviary's store: a secret the user left in the project's files or git history, or put into an image, is readable by the agent. And the record is protected from the agent, not from other software running as the user on the Mac.

## 6. What the user can choose

Four independent dimensions (spec 7.2). The strict value is the default for each.

| Dimension | Strict (default) | Relaxed | What relaxing costs |
|---|---|---|---|
| Filesystem | Isolated workspace: the VM sees a copy | Direct mount: the VM sees the project folder, read-write | No review and no undo; secret files in the folder become readable |
| Network | Allowlist: deny unless a rule allows | Open: any public destination | The agent can send data anywhere public |
| Guest user | `agent`: unprivileged, no sudo | `root`, or a declared user with sudo | Evidence from inside the VM can be forged; escape needs one fewer bug |
| Change handling | Manual: review before apply | Automatic: apply at run end after checks | Changes that pass checks reach the project without review. Only has meaning with an Isolated workspace |

Named profiles are shortcuts for common mixes: Strict (all four strict), Open network (network open, the rest strict), Direct (direct mount and open network, user `agent`) and Full access (direct mount, open network, `root`).

The first version offers the network dimension only. The other three are fixed at their strict value, so the profiles are Strict and Open network ([ADR 0006](adr/0006-first-version-scope.md)).

## 7. How it works

Host side: a menu bar app, a per-user daemon, a command line with shims for each agent, and a few small sandboxed helpers. No component runs as root on the Mac.

Guest side: one VM per run, booted fresh from a clone of the project's Golden Image and deleted afterwards. Linux (Ubuntu 24.04, arm64) is the default guest; macOS is available per project for Xcode work.

A VM touches the Mac through three doors only, and each door is served by a host process that records what crosses it:

| Door | Carries | Host side |
|---|---|---|
| virtio-net | All network traffic | A userspace TCP/IP stack, a proxy that applies policy and decodes HTTP, and a process that adds credentials |
| virtio-fs | The one share | The workspace engine: copies, checkpoints, diffs, apply and undo |
| vsock | Terminal, control, telemetry | The daemon |

Other parts:

- **Golden Images.** Each project has its own versioned VM image, built once from a per-agent base image by declarative provisioning (packages, runtimes, tools).
- **Configuration.** YAML files in the user's configuration folder, validated against schemas, with a fixed precedence: built-in defaults, global, agent, project, run.
- **Record.** A timeline per run built from model API traffic seen by the gateway, process and file events from the guest, and agent hooks. Each event has a trust class: host, guest, guest while the agent was root, or the agent itself.
- **Review.** In Isolated workspace mode the user reviews the run's changes and applies them, with conflict checks and undo.

Languages: Swift for the app, daemon, command line, workspace engine and macOS guest; Go for the network gateway, image builder and Linux guest.

## 8. Scope

The specification describes the complete product in twelve milestones (spec 16). The first version is a cut of it, decided in [ADR 0006](adr/0006-first-version-scope.md):

| In the first version | Deferred |
|---|---|
| Linux guest | macOS guest |
| Claude Code | Codex, Droid, custom agents |
| Guest user `agent` | `root` and declared users |
| Isolated workspace, manual apply with undo | Direct mount, automatic apply |
| Allowlist and Open network modes for HTTP and HTTPS | Other protocols, the registry guard, system proxy support |
| A record of what the host observed | Sensors and hooks inside the VM |
| A base image and project images from packages and steps | Other provisioning kinds, automatic rebuilds, warm VMs |
| About eight screens | The remaining screens |

The corrections the design review made to the specification, and the build order for the first version, are in [the v1 amendments](v1-amendments.md).

Never in scope (spec 2.5):

- a terminal emulator or chat window inside the app;
- a general-purpose VM manager;
- Docker or OCI compatibility;
- Intel Macs, or hosts other than macOS;
- team policy, accounts or cloud sync;
- deciding for the user: Aviary flags risky changes and settings but does not judge whether code is correct or a configuration is wise;
- protecting what the agent legitimately sends to its model provider: prompts contain code by design;
- per-turn review, per-turn apply and applying single hunks.

Considered for later, not planned yet:

- **Other kinds of agent.** The owner may bring the isolation of SUSU's agent, and of other agents, into Aviary. Those agents are long-lived and have no terminal, which the specification's notion of a run (one terminal session, launch to exit) does not cover. Version 1 does not widen to them. To keep the door open, the VM, gateway and record core must not assume "a coding agent in a Terminal"; that assumption belongs only in the layer that launches coding agents.

## 9. Decisions made after the specification

| Date | Decision | Record |
|---|---|---|
| 13 Nov 2026 | The product is named Aviary. This replaces decision D1 of the specification. | [ADR 0001](adr/0001-product-name-aviary.md) |
| 13 Nov 2026 | The repository is `koushamad/aviary` on GitLab. | [ADR 0002](adr/0002-repository-on-gitlab.md) |
| 13 Nov 2026 | A spike phase comes before milestone M0. | [ADR 0005](adr/0005-spike-phase-before-m0.md) |
| 13 Nov 2026 | The first version is a cut of the specification. | [ADR 0006](adr/0006-first-version-scope.md) |
| 13 Nov 2026 | Minimal behaviour after a crash, sleep, a full disk and a gateway crash (parts of TODO-1, 2, 3, 5, 6 and 8). | [ADR 0007](adr/0007-minimal-failure-behaviour.md) |

Every other decision of the specification (D2 to D16) stands. ADR 0006 limits D3, D5, D6, D7 and D9 for the first version only.

## 10. Roadmap

### Phase 0: definition (now)

Documents only. Done when this definition and the decision records are agreed.

### Phase 1: spikes

Three throwaway experiments that test the assumptions the whole design rests on. Details in [ADR 0005](adr/0005-spike-phase-before-m0.md).

| # | Spike | Question it answers |
|---|---|---|
| 1 | Network door | Does a VM whose only network device is a file handle work end to end on a userspace stack, and does the network die when that process dies? |
| 2 | File door | Is a virtio-fs share mounted at the project's own path fast enough for real work? |
| 3 | Credentials and Claude Code bring-up | Does Claude Code work in a fresh VM through TLS interception holding only a placeholder, with an API key and with the long-lived token of `claude setup-token`, and what does it need at first run? |

### Phase 2: the first version

The specification's milestones, trimmed by ADR 0006 and reordered by the v1 amendments (part C). The numbers are the specification's.

| Milestone | Content in the first version |
|---|---|
| M0 | Foundations: repository, configuration, database, design tokens, app shell |
| M1 | Linux VM, the Claude Code base image, project images |
| M2 | Run path: shims, terminal relay with its filter, Isolated workspace, Claude Code bring-up |
| M3 | Network gateway with its sandbox profiles, both modes for HTTP and HTTPS, credentials |
| M4 | Changes: checkpoints, review, manual apply, undo |
| M5 | Record: the model API decoder, flow and file events, timeline |
| M6 | The screens of the first version |
| M7 | Verification: security suite, fuzzing |
| M11 | Release |

Each milestone gets its own short plan when it starts, after the sections it implements are read in full, and closes on named tests of the specification (spec 17).

### Phase 3: later versions

M8 (other agents), M9 (scale) and M10 (macOS guest), and the options deferred by ADR 0006. Not planned yet.

## 11. What the specification changed from the research proposal

The research proposal is the strongest design with no compromises; the specification is what gets built. The differences, so nobody mistakes a research idea for a requirement:

Dropped:

- the Cedar policy language and its formal proofs (rules are YAML and JSON);
- session taint;
- prompt-injection and behaviour classifiers;
- the Merkle tree signed by the Secure Enclave, and sending log commitments off the Mac (replaced by a local hash chain);
- shadow git and a checkpoint after every tool call (Aviary never runs git on the host; checkpoints are at run end);
- the hardened Linux profile with gVisor around the agent, Tetragon and dm-verity;
- a short-lived, scoped token minted for each session (the user's own token is injected);
- encryption of stored blobs;
- three of the eight experiments (the others became test suites of spec 17).

Reduced or reversed:

- guest OS: macOS first became Linux first, with macOS last (M10);
- the inner Seatbelt ring around the agent remains only for macOS guests, as a damage limiter;
- daemon and gateway under a separate macOS user became the logged-in user with a sandbox profile per helper; the daemon itself has none;
- one strict posture became four dimensions the user can relax;
- warm slots restored from saved VM state became warm VMs that are booted fresh and used once (spec OD-5);
- hunk-level and per-turn review became file-level review at run end (spec OD-2);
- the project's `.git`, not copied in the proposal, is copied into the workspace with its configuration cleaned.

Added by the specification: strict request checks on the model API, and agent state that is saved at run end and restored into the next run.

Kept: the three doors, the userspace gateway with TLS decryption, host-side credential injection, canaries, the registry cooldown, the kill switch, quarantine on applied executables, and the timeline with correlation.

This comparison rests on one reviewer's full reading of the proposal on 13 November 2026.

## 12. Open questions

From the specification (spec 18.3), for the owner:

| ID | Question | Default until decided |
|---|---|---|
| OD-1 | Which projects rebuild automatically after a weekly base image update | Mark dependent images Outdated; rebuild on next use if enabled |
| OD-2 | Per-turn review and apply | Run end only |
| OD-3 | Root and other guest users on macOS guests | `agent` only |
| OD-4 | One guest OS per project, or both | One per project |
| OD-5 | Saved machine state for faster starts | Never |

The specification also lists nineteen TODOs (spec 18.1 and 18.2) for behaviour that is undecided, about half of it failure handling. Nothing marked TODO may be filled in without a decision record. ADR 0007 decides the minimum for six of them.

From the design review (v1 amendments):

- Whether the network stack and the proxy run as one process per run or two (amendments, C3). Spike 1 did not decide it; to settle in spike 3.

New, from this definition:

- Is the GitLab project private or public? (The licence is decided: Apache-2.0, amendment C93.)
- Continuous integration: the specification assumes GitHub-hosted runners for unit tests and a self-hosted Apple silicon Mac for suites that boot VMs. On GitLab both need a decision.
- Has the name "Aviary" been checked against existing tools, command names and trademarks? Not yet.
- Which Mac builds and tests the macOS guest (M10), when it returns? The current development Mac has too little free disk for a macOS image with Xcode.

## 13. Development machine, as of 13 November 2026

Recorded because it constrains the plan. Apple silicon, macOS 26.5, 16 GB of memory, about 22 GB of free disk. Xcode 26.6, Swift 6.3, Go 1.27 and XcodeGen are installed and meet the specification's minimums (spec 15.1). The free disk is enough for Linux guests and not for a macOS guest.
