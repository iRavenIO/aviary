# Aviary: handover

Last updated 14 November 2026, after M0 tasks 1 to 29, **start at section 14**, for the agent that manages the project with the owner. It records the state of the work, what the owner decided, what is still waiting on him, and the traps already found. Read it before anything else, then `docs/project-definition.md` and `docs/v1-amendments.md`.

## 1. Where the project stands

Spike 1 is done, and the offline part of M0 is built beside the remaining spikes (ADR 0005, change of order).

| Item | State |
|---|---|
| Local repository `~/Sites/Gitlab/koushamad/aviary`, branch `main` | Exists; the documents are committed locally (13 November 2026) |
| `README.md`, `docs/project-definition.md`, `docs/v1-amendments.md`, `docs/adr/0001`, `0002`, `0005`, `0006`, `0007`, `docs/development-agent-prompt.md`, `docs/briefs/`, this file | Committed locally |
| `docs/agentbox-build-specification-r2.pdf` (166 pages), `docs/negahban-research-proposal.pdf` (41 pages) | Committed locally; identical to the originals in `~/Downloads`. Decide before the first push whether they belong in a public repository |
| GitLab project `koushamad/aviary` | Created on 13 November 2026, **private**, no licence yet. `main` is pushed. The remote `origin` is the SSH address, like the sibling repositories; on this Mac `gitlab.com` is not a known SSH host, so the push went over HTTPS with the token from Vault (`kv/platform/gitlab`), which is stored nowhere in the repository. |
| Design review | Done on 13 November 2026; its results are in the v1 amendments |
| Spike 1, the network door | **Done and passed** on 14 November 2026. Code in `spikes/s1-netdoor/`, finding in `docs/spikes/s1-network-door.md`, judged by the manager (section 12). Not committed yet |
| Spike 2, the file door | Brief written: `docs/briefs/spike-2-file-door.md`. **Not started**, waits for the owner's yes |
| Spike 2 code | Written and compiled in `spikes/s2-filedoor/` by a helper; **never run** |
| Spike 3, credentials and Claude Code | Brief written: `docs/briefs/spike-3-credentials.md`. Not started; needs a real credential |
| M0, foundations | Plan of record: `docs/plans/m0-plan.md` (31 tasks). **All 31 tasks are built and `make m0-gate` passes** (20 November 2026): lint, build, test (package tests in five bundles: 49, 69, 41, 260 with 12 known issues that belong to an old test-only YAML reader, 32 for the command; 44 Xcode tests), schemas, and six fresh render images. Tasks 1 to 24 are in commit `a51ac9c`, 25 to 29 in `cc37821`, both pushed. Tasks 30 and 31 and the fixes from the configuration review are in the working tree until the owner approves the commit. `docs/traceability.md` holds the M0 rows |
| M1, Linux VM and images | Plan of record: `docs/plans/m1-plan.md` (32 tasks, rulings in its section 1). **Tasks 1 to 23 (all offline tasks) are built**, two independent reviews are done and their 21 findings are fixed (20 November 2026, last commit `7b32568`). `make m0-gate` passes. No VM has been booted and nothing was downloaded up to that commit. Task 24 (approval point D1: Go modules and the Ubuntu signing key) is the next step; then tasks 25 to 28, then the boots B1 to B3 |
| Files outside the repository | `~/Library/Caches/aviary-spikes/s1/`, 4.3 GB (downloaded image, two base disks, logs of 23 boots). Spike 2 reuses `base-hvc0.raw` |
| Milestones | Not started |

## 2. What the owner decided

All on 13 November 2026, by Kousha Ghodsizad.

1. **The product is named Aviary.** He rejected AgentBox and Negahban. The name had to fit the iRaven family: iRaven (brand), Muninn (memory), Huginn (the model for the people of one tenant), Aviary (agents in VMs on the Mac), SUSU (the assistant, introduced later). Rename table: ADR 0001.
2. **The repository is on GitLab under `koushamad`.** ADR 0002.
3. **Spikes come before M0.** Three throwaway experiments after the amendment. ADR 0005.
4. **The first version is a cut of the specification:** Linux guest, Claude Code, the unprivileged user, Isolated workspace with manual apply, HTTP and HTTPS only, a host-observed record. ADR 0006. His wish: find the flaws and fix them to a reasonable extent without piling on detail; a first product that works, where a few exceptions may stay TODO.
5. **The corrections of the design review may be written into the documents.** Done: the v1 amendments and the edits to the definition, the README and ADRs 0001 and 0005.
6. **Minimal behaviour for six failure cases** (crash, sleep, full disk, gateway crash). ADR 0007.
7. **The work is divided.** Research, planning and project management stay with the managing session. A separate development agent does the building, started by the owner with the text in `docs/development-agent-prompt.md`.
8. **The managing session runs the work itself from 14 November 2026.** His words: take the work over, cut it into small tasks, give them to helper models with effort that fits each task, and carry on until it is done. The manager now starts the builders as helper agents with a brief each, instead of the owner carrying messages. Read as a go-ahead for the work inside the repository; commits, pushes, downloads, VM boots and real credentials are still asked.

His earlier instruction "for now just document and define the project" still holds for everything that is not a document: no spike, no code, no download and no VM starts without his yes for that step.

## 3. Waiting on the owner

Ask these one at a time, in this order. Do not act on any of them without a yes.

1. Commit and push tasks 30 and 31 and the review fixes? They are built and pass the gate (20 November 2026). Each commit so far had its own yes (`a51ac9c`, `cc37821`).
2. Accept ADR 0004 (schema checks generated from the schemas, no validator package), already built on that basis?
3. Run spike 2? It downloads Ubuntu packages (node, npm, git), one open-source test project (proposed: `eslint/eslint`) and its npm dependencies, and boots one local Linux VM several times.
4. Answered on 20 November 2026: `images.autoRebuild` stays on and ungated (finding L7 closed). The other answers on M1 are in the rulings at the end of section 1 of `docs/plans/m1-plan.md`.
5. Later, before the project is made public: the licence, the check of the name, and whether the two PDFs stay in the repository.

Further open questions are in section 12 of the project definition.

## 4. How much of the source documents was actually read

Be honest about this with the owner.

- **By the review:** five reviewers (a model one tier below the lead) read the specification and the proposal in full between them, each a part, and checked some facts about macOS and the agents on the web. Their reports were not committed; their findings are in the v1 amendments.
- **By the lead:** specification sections 1, 7.1 to 7.7, 15, 16, 18 and 19 in full, and the passages behind amendments A1, A2, A3, A4, A6, B1, B2, B4, B5, B7 and C1.
- **Tested in a real VM:** the network door only (spike 1, 23 boots). The other amendments of the review still carry "verify in" notes.

Before planning or building a step, read every section it implements in full (the list is in part C of the amendments).

The PDFs are large. The quickest way to read them is text extraction, into a temporary folder and not into the repository:

    pdftotext -layout docs/agentbox-build-specification-r2.pdf <temp>/spec.txt

The result is about 8,000 lines. Section starts: 1 at line 12, 2 at 221, 3 at 590, 4 at 918, 5 at 1418, 6 at 2347, 7 at 2559, 8 at 3119, 9 at 3666, 10 at 4148, 11 at 4614, 12 at 4926, 13 at 5121, 14 at 5966, 15 at 6314, 16 at 6591, 17 at 6822, 18 at 7544, 19 at 7860. The figures are images and do not survive extraction; open the PDF pages for those.

## 5. Rules that come from the specification

- The specification is the source of truth for behaviour. For the first version the v1 amendments win where they differ. Where the research proposal differs, the specification wins (section 11 of the project definition lists the differences).
- Every open choice is already made in the specification's Decisions table (D1 to D16). Do not reopen one without the owner's approval and a decision record. D1 is replaced (ADR 0001); D3, D5, D6, D7 and D9 are limited for the first version (ADR 0006).
- Nothing marked TODO-n may be filled in by an implementer. It needs the owner's yes and a decision record first. ADR 0007 decides the minimum for six of them and lists what stays open.
- Every MUST in the specification maps to a test in section 17. A step is done only when its named tests pass.
- Decision records go in `docs/adr/NNNN-title.md`. Numbers **0003** and **0004** are reserved by the specification itself (0003: the sandbox launcher, spec 15.5; 0004: the JSON Schema validator, spec 15.2). The next free number is **0008**.

## 6. Names

The PDFs say AgentBox, AgentMicro or Negahban. Everything built here uses the Aviary names of ADR 0001: `aviaryd`, the `aviary` command, `~/.aviary/`, `com.iraven.aviary.*`, helpers `av-netstack`, `av-proxy` and so on. Never create a file, type or identifier with `agentbox` or `ab-` in it.

The name "Aviary" has not been checked against existing tools, command names or trademarks. Do that check before the GitLab project is made public or anything is released.

## 7. Design constraints for later

- The owner may later bring the isolation of SUSU's agent, and of other agents, into Aviary. Those agents are long-lived and have no terminal. The first version does not widen to them. Keep the door open cheaply: the VM, gateway and record core must not assume "a coding agent in a Terminal"; that assumption lives only in the layer that launches coding agents. Apply this when laying out M0.
- What ADR 0006 defers must be able to return. The data model does not assume one agent, one guest system or one guest user; the first version refuses the other values in validation.

## 8. The development Mac, as of 13 November 2026

- Apple silicon (M1 Pro), macOS 26.5.2, 16 GB of memory. Free disk moves a lot: 4 GB on the morning of 14 November 2026, 20 GB after the owner cleared the Go build cache (`go clean -cache`, 15 GB). Check it before every step that boots a VM; other sessions on this Mac fill it again.
- Xcode 26.6, Swift 6.3.3, XcodeGen and `qemu-img` are installed and meet spec 15.1. Go 1.27.1 is Homebrew's; the `go` first on the PATH is 1.22.0 in `/usr/local/go`, so call Homebrew's by its full path. An Apple Development signing identity is present. (Recorded by the first session; not checked again.)
- The specification's defaults do not fit this Mac; the amendments change them (B7). A macOS guest with Xcode does not fit at all.
- The owner also runs another VM on this Mac at times, so expect one or two Linux guests at once.
- Never use Docker Desktop or any `docker` command on this Mac (owner's standing rule).

## 9. How the owner works

His own global instructions are the authority; this is a reminder of the ones that mattered here.

- Step by step: say what you intend, wait for approval, do only what was approved, verify, report. Silence is not approval. One question at a time.
- Read-only work, local file changes and anything outward-facing (creating the GitLab project, pushing, downloads, real credentials) are separate approvals.
- Speak each update and each question aloud with the macOS `say` command, one at a time, in the foreground, kept short; the detail goes in text.
- All files, comments, commit messages and documents are in English. Chat replies are in English by his global rule; he may ask for Persian for one session, as he did twice on 13 November 2026, so ask him.
- Work on `main`. No feature branches, no merge requests.
- Nothing produced may carry a signature of an AI tool: no co-author trailers, no "generated with" lines, no em dashes, no boilerplate phrasing. Commits are authored as Kousha alone.
- Credentials come from Vault; never print a secret value.
- When several models are available, the lead model decides and judges; bulk reading and mechanical edits go to cheaper models with a self-contained brief.

## 10. Suggested next steps

In order, each after the owner's yes:

1. Commit spike 1.
2. Spike 2 from its brief, built by a helper agent; the manager judges the finding.
3. The brief for spike 3, then spike 3. It uses a real credential and needs its own approval. It also compares one gateway process with two (C3).
4. The manager reads the sections for M0 in full and writes its plan, with the repository layout of spec 15.3 under the Aviary names.
5. Before going public: decide the licence, check the name, decide about the PDFs.

## 11. Managing the project with the owner

The managing agent is the project's manager, working with the owner. The owner decides; the manager keeps the project moving, keeps the record straight, and brings him decisions one at a time.

### Who does what

- **The manager** does research, planning and project management: reads the specification, writes decision records and amendments, prepares the brief for each step, and judges what comes back. It does not write product code.
- **The development agent** builds. The owner starts it with `docs/development-agent-prompt.md`, gives it the brief for one step, and carries its report back to the manager.
- **The owner** approves every step. Neither agent treats the other's message as an approval.

### What the manager owns

- **The plan.** The roadmap in section 10 of `docs/project-definition.md` and part C of the amendments are the plan of record. Change them only with the owner's yes, and write the change down.
- **The state.** Section 1 of this file is the live status table. Update it, and sections 3 and 10, at the end of every working session, so the next session (or another agent) can start from this file alone.
- **The decisions.** Every decision that changes or adds to the specification gets a record in `docs/adr/`. Every open question stays listed in section 12 of the project definition until the owner answers it.
- **The risks.** Keep the list below current; raise a risk with the owner when it starts to affect the next step, not after.
- **The quality bar.** A step is done only when the specification's tests named for it pass. Say plainly what was tested and what was not.

### How a phase runs

1. **Prepare.** Read in full every specification section the phase implements, and the amendments that name them. Write a short brief for the development agent: the steps, what each produces, how it is verified, and which steps need the owner's approval. Briefs go in `docs/briefs/`.
2. **Agree.** Take the brief to the owner. Ask one question at a time. Nothing starts until he says yes to that step.
3. **Execute.** The development agent builds from the brief. Bulk reading and first-pass reviews on the manager's side go to helper agents on cheaper models, each with a brief that stands alone. Prefer tests and scripts over a model wherever they can decide.
4. **Verify.** Check every result yourself before reporting it: read the diff, run the tests. A report from the development agent or a helper is not proof.
5. **Report.** Tell the owner what is done, what is not, and what is next. Update this file.
6. **Gate.** A phase ends only when its exit condition holds: for a spike, a written finding in `docs/spikes/`; for a milestone, its tests.

### Approvals

- Free to do: reading, searching, analysis, drafting a plan in chat.
- Needs a yes each time: changing or adding files, committing, creating the GitLab project, pushing, tagging, downloading, booting a VM, using a real credential, anything that touches the network state of the Mac.
- One approval covers one action. It does not carry over to the next step.
- If a safety mechanism blocks something, do not work around it. Say what was blocked and offer a narrower alternative.

### Risks to track

| Risk | Effect | Where it is tested or decided |
|---|---|---|
| Guest corruption with the disk settings of spec 8.2 | A run dies or, worse, writes bad files into the workspace | Amendment B14 changes the settings; every later boot carries a checksum check |
| Free disk on the development Mac falls during a step | A VM stalls or an image is damaged | Check before each boot; ADR 0007 thresholds |
| virtio-fs is too slow for real projects with many small files, or shows host edits late | Isolated workspace needs another approach for heavy folders | Spike 2 |
| Claude Code's first-run behaviour in a fresh VM cannot be pre-answered, or it rejects a placeholder | The run path of M2 and M3 changes | Spike 3 |
| The corrections of the design review were made from reading, not from tests | An amendment turns out wrong when built | Each carries its step; the development agent reports any that fail |
| Too little memory and disk on the development Mac | One VM at a time; image builds may fail (spec TODO-5) | Amendments B7 and part D |
| Privacy prompts for project folders are attributed to an unexpected process | Runs fail on projects under Documents or Desktop | M2 (amendment B9) |
| The name "Aviary" clashes with an existing tool or mark | Rename of the command or the product | Check before going public |
| Scope creeps back toward the full specification | The working product arrives late | Hold to ADR 0006; anything more needs a decision record |

### What "moving forward" means right now

The project is waiting on the owner at section 3, question 1. After his yes the manager starts spike 2 with a helper agent.

## 12. The manager's judgement of spike 1

Made on 14 November 2026 from the code, the finding and an audit of the logs of all 23 boots (by a helper model, with scripts; the lead read the code and the finding).

- **Verdict: passed.** The launcher has one network device, on the socket pair. In both kill runs every network check failed and the VM kept running; in the control runs that reached phase B cleanly, 7 of 7, the same checks passed. Counts, boot times and throughput in the finding match the logs.
- **Corrections to the finding** (it is the builder's document and was left as written): the HTTPS fetch took 0.053 to 0.173 s, not 0.06 to 0.13 s; one boot took 33.6 s and is not mentioned; "checks 1 to 4 passed in all 8 loaded runs" holds for phase A only, since the two corrupt runs returned program crashes in phase B; the logs show the disk settings only from the eighth boot on, so for the first seven, the two corrupt ones included, the settings are known from the code's default and not from a log line.
- **The corrupt guest.** In the second corrupt run the gateway still answered ping, the link was up and the counters showed no errors, so the network door was healthy while the guest was not. The symptoms match the known corruption of Linux guests with automatic disk caching (sources in amendment B14). Ruling: change the settings (B14), carry a checksum check in every later boot, and do not spend a day reproducing the fault. This is a likely cause, not a proven one.
- **Not tested, carried forward:** a kill under traffic and a helper that hangs (M3), default socket buffers, upload and UDP, IPv6, more than one VM.
- **One step outside the approved list:** the builder ran `networkQuality` once and said so.

## 13. How M0 is being built

- One task per helper agent, from `docs/plans/m0-plan.md`, under the rules in `docs/plans/builder-rules.md`. Tasks of one group run at the same time; after each group the manager runs `make build`, `make test`, `make lint` and `make schemas` itself and reads what the helpers reported as deviations.
- Model per task: the cheaper model for direct translation of specification tables and for views; the stronger one for validation, the precedence fold, the scope gate, the generator and every review.
- Independent checks that found real faults: a review of the models and the database schema against spec 13.10 (two wrong, four risky, fixed), and the reference model of task 15, which showed the fold let level 5 set `image` keys (fixed by the manager, with both tests updated).
- Rulings made by the manager while building are at the top of the plan. Beyond those: the scope gate applies to files only, and `V1Defaults` switches every deferred feature off in the built-in defaults (9 keys; `installScripts` is true in v1 because enforcement is deferred).
- Open after tasks 1 to 24: build logs have no owning run in `blob_refs` (spec 13.11 gap, before task 29); an Allow of a rule whose id is in `run.network.disable` is still added (decide before M3); the configuration hash depends on the Mac's memory (Q14); 13 colour pairs miss the contrast ratio (Q5, before M6); the placeholder prefix (`avx_ph_` in the spike 3 brief) is not in ADR 0001; no screen has been looked at in a real window, only off-screen renders.

## 14. Resume point (written 20 November 2026, during M1)

Read `.claude/rules/project.md` first (the owner's standing go-ahead: carry the project forward without waiting, report each step, keep `docs/owner-test-plan.md` up to date), then this section, then sections 1, 3 and 13.

### What is true right now

- M0 is built and committed (`2f63f54`). M1 tasks 1 to 23 and the fixes of both M1 reviews are built and committed; the last commit of that work is `7b32568`, pushed. `make m0-gate` exits 0, run by the manager after every group.
- M1 so far, all tested with fakes and never against a real VM: the vsock message layer in Swift and Go with 132 shared contract fixtures; the image key, step format and manifest; storage records; image status and retention; the Linux VM configuration with its inspection; disk operations; the helper supervisor; the image builder's download and checksum; the base seed template; the guest (manifest, clean, disk grow, health loop, Rosetta, session, provisioning); the host's guest channels; `VMManager`; the Golden Image build driver and queue; the base image build; `aviaryd` foreground mode with `aviary image build, status, list, logs`; the integration runner with 15 scenarios (`aviary-integration --list`); the Release build network guard.
- Decisions made while building are in section 1 of the M1 plan (rulings, later rulings, pin sources). The ones a reader would not guess: the build VM's network is our own netstack, never NAT; Claude Code enters the base image as the native binary from `downloads.claude.ai` at a pinned version with a pinned SHA-256 (amendment B20), not through the upstream install script; build VMs get no Rosetta share; the guest protocol number stays 1 until something ships; health reports go to the console only.
- Not verified by anyone: every code path that needs Linux or root in the guest, the real Virtualization.framework driver, the real vsock connector, the image builder's convert and seed commands (task 25), the build network (task 27). The first real boot is task 29.
- Tests that failed once under load were made independent of timing: three in the helper supervisor and VM manager tests, one in the memory budget test, one in the data folder lock test. If another appears, fix the test's race, do not raise a timeout blindly.
- The commit script of this session runs the gate first and refuses to commit when it fails, when a changed file holds a long dash or an old product name, or when a real-home folder exists. One commit (`c59e17a`) went out while the gate was red because of a racy test; the next commit fixed the test.

### Next steps, in order

1. Task 24 (D1): fetch and pin the Go modules and the Ubuntu key; the fingerprint and the signature check go into ADR 0008 and the owner's test plan.
2. Tasks 25, 26, 27 (signature check, qcow2 to RAW and the seed ISO; the guest's vsock listener and the A1 probe; the build network), then task 28 (the M1 gate and traceability rows).
3. B1, B2, B3 (tasks 29 to 31): the Ubuntu image download and smoke boots, the base image build, the VM and Golden Image suite. Before each: free disk against ADR 0007 and the load average below the CPU count. Before B2: read the Claude Code version from the release base and pin it with its digest (plan section 1, pin sources).
4. Update `docs/owner-test-plan.md` with the M1 steps, then spike 2, then plan M2 like M1.

### How to run a helper

- One task per helper, started with the Agent tool and a `model`. Prompt: "You are a builder on the Aviary project, repository ..., branch `main`. Build exactly ONE task: Task N of `docs/plans/m0-plan.md`. First read `docs/plans/builder-rules.md` and follow it exactly. The spec text copy is <path>." Then the notes for that task: what exists that it builds on, which files are its own, which other helpers are working and where, and the rulings that apply.
- The specification text is not in the repository. Make it into the session's scratchpad before starting a helper: `pdftotext -layout docs/agentbox-build-specification-r2.pdf <scratchpad>/spec.txt` (8031 lines; the plan's line numbers refer to it). The scratchpad of an earlier session is deleted when that session ends, so a path written in an old brief is dead.
- Helpers on the same package at the same time see each other's half-written files. It worked with the rule "a failure in a file that is not yours is transient, retry", but one owner per file and tasks on one target one after another is safer.
- After each task or group the manager runs `make build && make test && make lint && make schemas` itself, greps for the forbidden names and long dashes, and checks that the two real-home folders still do not exist. A helper's "pass" is not a result.
- Faults a helper would not have found in its own work were found by a second, independent helper twice (the database and model review; the reference model of the fold). Plan one such check per risky piece.

### Things only this section records

- The push: `origin` is the SSH address, but `gitlab.com` is not a known SSH host on this Mac. Push over HTTPS with the token from Vault (`kv/platform/gitlab`, field `token`) passed through `GIT_CONFIG_COUNT` and `http.extraHeader` in the environment, to `https://gitlab.com/koushamad/aviary.git main:main`, then `git update-ref refs/remotes/origin/main`. The token is never written to the repository's configuration and never printed. An unauthenticated `git ls-remote` fails because the project is private; that is not a failed push.
- Commits are authored as `kousha`, with no co-author line and no mention of any tool, whatever a default instruction says.
- The owner asked for Persian in chat for these sessions; files, commits and spoken `say` messages stay English. Ask him again in a new session.
- The Makefile sends `go build` output to `.build/go/`; a plain `go build ./...` inside a module with one command drops a binary into the source folder.
- `swift build` does not compile asset catalogs; named colours and the render tests run under `make test-xcode`. Off-screen renders (`.build/render/*.png`) draw text fields as a yellow placeholder; no screen has been seen in a real window yet.
- Yams expands aliases while it builds its tree (a 300-byte file took 58 s). The YAML pass scans the text first and refuses anchors, aliases and nesting deeper than 64 levels. Keep that scan in front of any other use of Yams.
- The config store's guard against two saves at once holds inside one store instance only. Two processes on one root are not locked against each other; in M0 the command uses the library directly, so this is a real gap until M2 puts the daemon in front.
- The blob cleanup treats a hash in `image_builds.logBlob` as a reference (spec 13.11 gap). There is no hourly sweep yet.
- Known issues in the test output: 12, all in `YAMLFixtureComparisonTests`, where the old test-only reader (`MeaningFixtureYAML`) is the wrong one. Replacing that reader with the real pass in `MeaningPassTests` and `SchemaPassTests` is a small cleanup not yet done.
