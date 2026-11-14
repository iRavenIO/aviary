# ADR 0005: a spike phase before milestone M0

Date: 13 November 2026. Status: accepted; spike 1 done on 14 November 2026, spikes 2 and 3 not started. Amended the same day after the design review (see the end). Decided by: Kousha Ghodsizad.

## Context

The specification starts at M0: repository, configuration system, database, design system and app shell. None of that tests the assumptions the design rests on. If one of them fails, the specification has to change, and it is cheaper to learn that before the configuration system and screens are built around it.

## Decision

Before M0, run three spikes. A spike is throwaway code under `spikes/`; it is never reused in the product. Each spike ends with a short written finding under `docs/spikes/`, and a failed spike leads to a decision record that changes the specification.

| # | Spike | Method | Passes when |
|---|---|---|---|
| 1 | Network door | A small Swift launcher boots Ubuntu 24.04 with its only network device on a datagram socket pair (spec 8.2), served by a Go process on gVisor's network stack (spec 10.2). | The guest gets DHCP and DNS and fetches an HTTPS page. Killing the Go process cuts the guest's network completely. |
| 2 | File door | A virtio-fs share mounted at the project's own absolute path in the guest (spec 9.3). | `npm install` and `git status` on a real project are measured on the share and on the VM's local disk, and the time to clone a project folder is measured. It is known whether the guest sees host-side edits promptly. The numbers are written down; the owner judges them. |
| 3 | Credentials and Claude Code bring-up | TLS interception with a per-run certificate authority; Claude Code in the guest holds only a placeholder; the host adds the real credential (spec 7.8, 10.8, 12.3). | Claude Code answers a prompt in a fresh VM with an API key, and with the long-lived token from `claude setup-token`, in interactive mode and with `-p`. Written down: every first-run dialog and how it is pre-answered, the placeholder format it accepts, and every host and path it contacts. |

Order: 1, 2, 3. Spike 2 reuses the launcher of spike 1, and spike 3 builds on its gateway.

## Consequences

- Visible product work (M0) starts a few days later.
- Spike 1 downloads the Ubuntu cloud image (about 600 MB) and boots a local VM. Spike 3 uses a real credential. Each needs the owner's go-ahead when it starts.
- The spikes run on Linux guests only.
- The findings of spike 3 feed M2 and M3, which the specification would otherwise leave unverified until M8 (v1 amendments, C1).

Numbers 0003 and 0004 are not used here: the specification reserves ADR 0003 for the sandbox launcher (spec 15.5) and ADR 0004 for the JSON Schema validator (spec 15.2).

## Amendment of 13 November 2026

- The former spike 3 (replacing the share of a running VM, spec TODO-15) is dropped: warm VMs and Direct mount are deferred by ADR 0006.
- The former spike 4 is now spike 3. It names the token from `claude setup-token`, which spec 12.3 already chooses, in place of an open question about subscription login, and it takes over the first-run facts about Claude Code that the run path depends on.

## Result of spike 1 (14 November 2026)

Passed: the guest works on the userspace stack, and with the host process killed it has no network while the VM keeps running. Finding: `docs/spikes/s1-network-door.md`. It led to amendments B14 to B18; the specification's network design stands. Two runs ended with a corrupt guest; the likely cause and the changed disk settings are in amendment B14.

## Change of order (14 November 2026)

The owner asked for development to go on while the runs of spikes 2 and 3 wait for his approval of their downloads, VM boots and credential. M0 therefore starts beside them. M0 (repository, configuration, database, design tokens, app shell) does not depend on what spikes 2 and 3 test, and the assumption with the widest reach, the network door, has passed. M1 and later still wait for the spikes they depend on.
