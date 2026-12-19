# Aviary development roadmap

State on 2 December 2026. This file says what is built, what is left, in which order, and
what it costs. The detail of each milestone is in its own plan (`m0-plan.md`, `m1-plan.md`);
the day-to-day state is in `docs/HANDOVER.md` section 14. Milestone content and order come
from amendment C2 in `docs/v1-amendments.md`.

Percentages and dates are estimates by the managing session. Counts of tasks, tests and
commits are measured.

## 1. Summary

| Milestone | Content | Weight | Done | State |
|---|---|---|---|---|
| Preparation | Design review, amendments, ADRs, spike 1 | (outside the weights) | 100% | Done |
| M0 | Foundations | 10% | 100% | Built, reviewed, pushed |
| M1 | Linux VM and images | 15% | 97% | Built and run on real VMs; the optional load timing is left |
| M2 | Run path | 15% | 97% | M2a built and run on real VMs, 8 of 8 scenarios. M2b waves A and B (attach, the terminal recording, sleep and disk pauses, the folder access check, the tracked-file warning, the login service wrapper) built, reviewed and run on real VMs; wave C (image commands behind XPC, saved agent state) built, reviewed twice and run on real VMs. Left: the owner's hand tests |
| M3 | Gateway | 17% | 95% | Waves A to C built, reviewed and run on a real VM (the `gateway` scenario, 19 of 19 checks). Task 23, Claude Code with a real credential, waits on the owner |
| M4 | Changes | 12% | 92% | Waves A to C built, reviewed and run on real VMs (`run-checkpoint`, `run-apply-undo`, `run-hostile-workspace`); `make m4-gate` passes. Left: the Review window has not been seen on screen, apply progress, the retention sweep, the 10,000-file timing |
| M5 | Record | 10% | 30% | Wave 1 built (plan `docs/plans/m5-plan.md`): host events, the pulled `events` call, the Timeline and Network tabs, the trace page with the session panel and the agent contract (`docs/trace-contract.md`). Not run on a real VM. Next: wave 2, the Anthropic decoder |
| M6 | Screens | 10% | 55% | Part a (the preview) built and tried on real VMs. Part b, first wave built: Credentials with the subscription token, the Review page, the Info tab, the Setup window, `make install-preview`. Left: Timeline and Network (need M5), Projects, History, New Run sheet, settings that write `config.yaml` |
| M7 | Verification | 7% | 0% | Not planned; fuzzing and traceability started in M1 |
| M11 | Release | 4% | 0% | Not planned |
| **All of v1** | | 100% | **about 59%** | |

## 2. What is done

### 2.1 Preparation

- Design review of the specification (13 November 2026). Result: amendments A1 to A9, B1 to
  B20, C, D, E.
- ADRs 0001 (the name Aviary), 0002, 0005, 0006 (screens), 0007 (disk thresholds), 0008
  (OpenPGP library and the Ubuntu key).
- Spike 1, the network door: run and passed (14 November 2026).
- Spike 2, the file door: code written, never run. Spike 3, credentials: brief only.
- Licence: Apache-2.0 since 19 December 2026 (amendment C93); FSL-1.1-Apache-2.0 before. The repository is private.
- Working method: `docs/plans/builder-rules.md`, the `builder` and `builder-boundary` agents,
  the milestone ledger, `scripts/test-wrap.sh`.

### 2.2 M0, foundations (31 of 31 tasks)

- Repository layout under the Aviary names; Swift packages, the Xcode project, the Go
  workspace, the `Makefile` and `make m0-gate`.
- Configuration: the Global and Project kinds, JSON schemas, the loader, precedence with
  origins, the frozen effective configuration, the share boundary.
- Database and the data folder with its lock.
- Design tokens and the app shell: sidebar, empty Runs page, menu bar popover, dark and light.
- The command `aviary config` (`path`, `validate`, `show`, `edit`) with the exit statuses of
  specification 14.2.
- One independent review: 15 findings, 14 fixed, one closed by the owner.

### 2.3 M1, Linux VM and images (31 of 32 tasks)

Built and tested with fakes:

- The guest protocol: frames, four vsock channels, control and event messages, 132 shared
  fixtures read by both the Swift and the Go side.
- The Linux guest `aviary-guest`: agent, provisioning steps, manifest, cleaning, disk, health,
  Rosetta, the vsock listener, the systemd unit.
- The image builder `avx-imagebuilder`: download, signature check against the pinned Ubuntu
  key, checksum, qcow2 conversion, seed image.
- The daemon parts: image key, steps, manifest, retention, build queue and log, image store,
  base images, VM configuration, VM manager, memory budget, disk watch, build network, guest
  channels, event ingest, heartbeat, helper supervision.
- The base netstack `av-netstack` and the build relay (Debug only).
- The commands `aviary image` and `aviary image build`.
- The integration runner with 15 scenarios and its self-test (46 checks).
- `make m1-gate`: lint, build, tests, schemas, renders, release network check, six fuzz
  targets. It passes.
- Two independent reviews: 21 findings, all fixed. Approval point D1 passed (Go modules and
  the Ubuntu key pinned).

Run on real VMs on 27 November 2026 (approval points B1 to B3), under load:

- The Ubuntu image downloads, passes the signature and checksum checks, converts and boots.
- The base image builds in 109 s (target 600 s) and takes 2.65 GB (target 8 GB). It holds
  Claude Code 2.1.332 with the pinned SHA-256, Node.js 22.23.5 and the `agent` user.
- The suite `make m1-integration` passes 13 of 13 scenarios: a clone says hello in 3.2 to 4.0 s
  (target 10 s), stopping deletes the clone, the A1 probe, two cold boots, the sealed digest after
  ten boots, GI-1 with apt, Lua and shfmt, failed and cancelled builds, the status sequence,
  retention, a rebuild after one apt package in 73 s (target 180 s), and Rosetta.
- The real runs showed five faults; each is fixed with a test (`m1-plan.md`, rulings of 27
  November).

Not verified by anyone: timings on a quiet Mac, boot timing under a set load (task 32), and the
owner's own pass through `docs/owner-test-plan.md` section 3.

## 3. What is left

### 3.1 M1, what is left

- Task 32 (B4), boot timing under a set load: optional, not run.
- Spike 2 (the file door), because M2 depends on it.

Known open points: the load rule of the runner is switched off with `AVIARY_LOAD_WARN_ONLY=1`
while the owner's apps keep the load above 8; the pinned qcow2 reader handles zlib only; hashing a
sealed disk takes about 50 s in Debug, which is most of a small project build (55 s).

### 3.2 M2, run path (specification 3.1 to 3.4, 9.1 to 9.4, 9.13, 12.3, 12.8, 14)

- XPC between the app, the command line and the daemon.
- The shims and the command `aviary run`, with the rest of the command line of section 14.
- The terminal relay with the output filter and pipe mode.
- The Isolated workspace: the copy of the project, the share boundary, folder access.
- Bringing up Claude Code inside the VM.

Depends on: M1 real boots, spike 2. Spike 3 needs a real credential; if Vault has none, the
step with a real account stays for the owner.

### 3.3 M3, gateway (specification 10, 7.7 to 7.9)

- `av-netstack` in full, `av-proxy`, `av-injector`, each under its own sandbox profile.
- Both modes for HTTP and HTTPS; the run CA.
- Credential slots; checks on model API requests.
- The build network policy and the sandbox of the image builder.

All of it is trust-boundary code: `builder-boundary` and an independent review. Open question
for the owner before it starts: the Allow answer for `run.network.disable`.

### 3.4 M4, changes (specification 3.5 to 3.8, 9.5 to 9.8, 9.10, 9.11)

- Checkpoints and `av-diff`.
- Review.
- The apply engine with its journal, conflicts and undo (trust-boundary code).

### 3.5 M5, record (specification 11.1 to 11.3, 11.5, 11.7)

- The Anthropic decoder; flow and file events.
- The trust labels of amendment A3.
- The event store and its chain; the Timeline.

### 3.6 M6, screens (ADR 0006)

- Part a is done (plan `docs/plans/m6-plan.md`): the preview app. The colour pairs are fixed
  (amendment C5).
- Part b: the rest of ADR 0006 on top of it, listed in section 3 of the M6 plan: the New Run
  sheet, Projects, History, run detail tabs, the Setup window, settings that write
  `config.yaml`, `SMAppService`, image actions behind XPC.

### 3.7 M7, verification (specification 17.10, 7)

- The security suite for v1, more fuzzing, full traceability.

### 3.8 M11, release (specification 15.5, 15.6, 16.12)

- Signing, notarization, the disk image, setup, uninstall.
- Needs the owner: a Developer ID, and the decision to publish.
- What the installer must do and check so that Aviary works on every supported Mac, and what
  is still unknown: `docs/installer-notes.md`.

### 3.9 Coming soon, not started (owner, 6 December 2026)

Four later features, planned in `docs/plans/coming-features-plan.md`. Nothing of them is built.

1. Always-on runs: a run stays up and comes back after a Mac restart.
2. Live folder: the project folder itself is shared into the VM, with no review step.
3. Containers in the VM: Docker inside a run's VM, behind Aviary's gateway.
4. Docker Sandboxes (`sbx`) as a second engine, after a spike. The research is in
   `docs/research/sbx-engine.md`. The plan lists what a person loses with sbx.

Each one waits on decisions of the owner; the plan lists them at its top.

## 4. Two releases

The owner wants an app with every section visible, some marked "Coming soon", before the full
v1. The owner confirmed the scope below on 27 November 2026; it is amendment C4.

| Part | Preview | Full v1 |
|---|---|---|
| Run Claude Code in a disposable VM, terminal, images | Real | Real |
| Dashboard, Runs, Images, Settings | Real | Real |
| Review and apply | Coming soon; changes leave as an output folder | Real |
| Timeline and record | Coming soon | Real |
| Full gateway: proxy, credential injection, network policy | Coming soon; traffic goes through the base netstack | Real |
| Signing and notarization | No | Yes |

The preview keeps network control and keys out of the VM, as the release does. It warns only
while a run has an open network (amendment C61).

## 5. Schedule and budget

Limit: 70% of the weekly quota. Measured so far: the M1 code used most of 37% of one week.
With the new working rules the estimate is 2% of weekly quota for each 1% of the project.

| Week | Quota | Work | Result |
|---|---|---|---|
| To 27 November | 33% | Finish M1 | Done: a real VM runs with Claude Code installed |
| 27 November to 4 December | 70% | Spike 2; M2; the M6 shell with every screen | **Preview** |
| 4 to 11 December | 70% | M3 | Controlled network, credential injection |
| 11 to 18 December | 70% | M4, M5 | Review, apply, Timeline |
| 18 to 25 December | 70% | Rest of M6, M7, M11 | **Full v1** |

What can move the dates: what the first real boots show; the owner's answers; a week with
less quota.

## 6. Waiting on the owner

1. (Done on 27 November: the preview scope is confirmed.)
2. Confirm the Ubuntu key fingerprint (`docs/owner-test-plan.md` step 3.4).
3. Go through `docs/owner-test-plan.md` sections 1 and 3.
4. A real credential for spike 3 and the Claude Code bring-up, if it is not in Vault.
5. (Decided on 2 December by M3 ruling G1: Allow adds the rule.) A real Claude credential for task 23 of the M3 plan: Vault names `kv/platform/anthropic` but holds no current value.
6. Before M6: the 13 colour pairs.
7. Before any public step: the check of the name, the two PDFs, a Developer ID.

## 7. Rules that keep cost down

In force from commit `a2d9b03`; the text is in `docs/plans/builder-rules.md`.

- Sonnet builders by default; Opus only for trust-boundary code and reviews.
- Briefs give `path:line` ranges, not excerpts.
- Gates run through `scripts/test-wrap.sh`.
- One ledger per milestone; a fresh session at each milestone boundary.
