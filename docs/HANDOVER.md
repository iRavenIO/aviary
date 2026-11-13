# Aviary: handover

Last updated 13 November 2026, after the design review, for the agent that manages the project with the owner. It records the state of the work, what the owner decided, what is still waiting on him, and the traps already found. Read it before anything else, then `docs/project-definition.md` and `docs/v1-amendments.md`.

## 1. Where the project stands

Definition phase. There is no code.

| Item | State |
|---|---|
| Local repository `~/Sites/Gitlab/koushamad/aviary`, branch `main` | Exists; the documents are committed locally (13 November 2026) |
| `README.md`, `docs/project-definition.md`, `docs/v1-amendments.md`, `docs/adr/0001`, `0002`, `0005`, `0006`, `0007`, `docs/development-agent-prompt.md`, `docs/briefs/`, this file | Committed locally |
| `docs/agentbox-build-specification-r2.pdf` (166 pages), `docs/negahban-research-proposal.pdf` (41 pages) | Committed locally; identical to the originals in `~/Downloads`. Decide before the first push whether they belong in a public repository |
| GitLab project `koushamad/aviary` | Created on 13 November 2026, **private**, no licence yet. `main` is pushed. The remote `origin` is the SSH address, like the sibling repositories; on this Mac `gitlab.com` is not a known SSH host, so the push went over HTTPS with the token from Vault (`kv/platform/gitlab`), which is stored nowhere in the repository. |
| Design review | Done on 13 November 2026; its results are in the v1 amendments |
| Spike phase (ADR 0005) | Accepted by the owner, **not started** |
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

His earlier instruction "for now just document and define the project" still holds for everything that is not a document: no spike, no code, no download and no VM starts without his yes for that step.

## 3. Waiting on the owner

Ask these one at a time, in this order. Do not act on any of them without a yes.

1. Start spike 1?
2. Later, before the project is made public: the licence, the check of the name, and whether the two PDFs stay in the repository. It writes throwaway code under `spikes/s1-netdoor/`, downloads the Ubuntu 24.04 arm64 cloud image (about 600 MB) and Go modules, and boots one local Linux VM.

Further open questions are in section 12 of the project definition.

## 4. How much of the source documents was actually read

Be honest about this with the owner.

- **By the review:** five reviewers (a model one tier below the lead) read the specification and the proposal in full between them, each a part, and checked some facts about macOS and the agents on the web. Their reports were not committed; their findings are in the v1 amendments.
- **By the lead:** specification sections 1, 7.1 to 7.7, 15, 16, 18 and 19 in full, and the passages behind amendments A1, A2, A3, A4, A6, B1, B2, B4, B5, B7 and C1.
- **Tested in a real VM:** nothing. Several amendments carry "verify in" notes for that reason.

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

- Apple silicon, macOS 26.5.2, 16 GB of memory, about 22 GB of free disk.
- Xcode 26.6, Swift 6.3.3, Go 1.27.1, XcodeGen and `qemu-img` are installed and meet spec 15.1. An Apple Development signing identity is present. (Recorded by the first session; not checked again.)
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

1. Before going public: decide the licence, check the name, decide about the PDFs.
2. The development agent runs spike 1 and writes its finding to `docs/spikes/`; the manager judges it.
3. Spikes 2 and 3 as in ADR 0005. Spike 3 uses a real credential and needs its own approval.
4. The manager reads the sections for M0 in full and writes its plan, with the repository layout of spec 15.3 under the Aviary names.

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
| The file-handle network device on a userspace stack does not behave as the specification assumes | The network door has to be redesigned | Spike 1 |
| virtio-fs is too slow for real projects with many small files, or shows host edits late | Isolated workspace needs another approach for heavy folders | Spike 2 |
| Claude Code's first-run behaviour in a fresh VM cannot be pre-answered, or it rejects a placeholder | The run path of M2 and M3 changes | Spike 3 |
| The corrections of the design review were made from reading, not from tests | An amendment turns out wrong when built | Each carries its step; the development agent reports any that fail |
| Too little memory and disk on the development Mac | One VM at a time; image builds may fail (spec TODO-5) | Amendments B7 and part D |
| Privacy prompts for project folders are attributed to an unexpected process | Runs fail on projects under Documents or Desktop | M2 (amendment B9) |
| The name "Aviary" clashes with an existing tool or mark | Rename of the command or the product | Check before going public |
| Scope creeps back toward the full specification | The working product arrives late | Hold to ADR 0006; anything more needs a decision record |

### What "moving forward" means right now

The project is waiting on the owner at section 3, question 1. The manager's next job is to get him through the pending questions in order, then hand spike 1 to the development agent.
