# Aviary: handover

Last updated 20 November 2026, with M0 built and the code of M1 built but never run in a VM. **Start at section 14**, then read `.claude/rules/project.md`. This file is for the agent that manages the project with the owner. It records the state of the work, what the owner decided, what is still waiting on him, and the traps already found. Then read `docs/project-definition.md` and `docs/v1-amendments.md`.

## 1. Where the project stands

Spike 1 is done. M0 is built. The code of M1 is built (28 of 32 tasks); its last four tasks boot real VMs and have not run. M2 to M7 and the release step are not planned yet.

| Item | State |
|---|---|
| Local repository `~/Sites/Gitlab/koushamad/aviary`, branch `main` | Everything is committed and pushed; `main` equals `origin/main` (check with `git status` and `git log -1`) |
| Documents | `README.md`, `docs/project-definition.md`, `docs/v1-amendments.md` (A1 to A9, B1 to B20, C, D, E), ADRs 0001, 0002, 0005, 0006, 0007, 0008, the plans `docs/plans/m0-plan.md` and `m1-plan.md`, `docs/plans/builder-rules.md`, `docs/traceability.md`, `docs/owner-test-plan.md`, `.claude/rules/project.md`. ADR 0003 and 0004 are numbers without a file |
| `docs/agentbox-build-specification-r2.pdf` (166 pages), `docs/negahban-research-proposal.pdf` (41 pages) | Committed locally; identical to the originals in `~/Downloads`. Decide before the first push whether they belong in a public repository |
| GitLab project `koushamad/aviary` | Created on 13 November 2026, **private**. Licence: Apache-2.0 (`LICENSE`, `NOTICE`), set by the owner on 19 December 2026 (amendment C93); before that FSL-1.1-Apache-2.0, set on 6 December 2026. `main` is pushed. The remote `origin` is the SSH address, like the sibling repositories; on this Mac `gitlab.com` is not a known SSH host, so the push went over HTTPS with the token from Vault (`kv/platform/gitlab`), which is stored nowhere in the repository. |
| Design review | Done on 13 November 2026; its results are in the v1 amendments |
| Spike 1, the network door | **Done and passed** on 14 November 2026. Code in `spikes/s1-netdoor/`, finding in `docs/spikes/s1-network-door.md`, judged by the manager (section 12) |
| Spike 2, the file door | Brief written: `docs/briefs/spike-2-file-door.md`. **Not started**, waits for the owner's yes |
| Spike 2 code | Written and compiled in `spikes/s2-filedoor/` by a helper; **never run** |
| Spike 3, credentials and Claude Code | Brief written: `docs/briefs/spike-3-credentials.md`. Not started; needs a real credential |
| M0, foundations | **Built, reviewed and committed** (`2f63f54`, 20 November 2026). Plan `docs/plans/m0-plan.md`, 31 tasks. An independent review found 15 faults; 14 fixed, one closed by the owner (L7). `docs/traceability.md` holds its rows |
| M1, Linux VM and images | **Code built, never run in a VM.** Plan `docs/plans/m1-plan.md`, 32 tasks; tasks 1 to 28 are built and committed, two independent reviews are done and their 21 findings fixed, approval point D1 (Go modules, the Ubuntu key) is passed. `make m1-gate` passes. Tasks 29 to 32 (approval points B1 to B4) boot VMs and are the next work: section 14 |
| Files outside the repository | None that the project needs. The spike 1 cache `~/Library/Caches/aviary-spikes/` no longer exists. The Go module cache holds the pinned modules (about 930 MB in all). Integration runs will use `~/Library/Caches/aviary-m1/` and `aviary-m1-projects/` |
| M2 to M7, M11 | Not planned, not started. Order and content: amendment C2 |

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

9. **Standing go-ahead of 20 November 2026.** His words, in short: plan and carry the project forward yourself, step by step, decide open points from the specification, the standards and the goals, report at every step but do not wait for me, bring the whole project to an acceptable state, and have a complete test plan ready so I can test and then approve or correct. The rule text is `.claude/rules/project.md`: commits, pushes, the downloads a plan names and local VM boots are covered; anything destructive, irreversible or outward-facing, real credentials not in Vault, `sudo` and system settings are still asked. He also changed his global rules that day: no voice at all (never `say`), everything in text; replies in English unless he asks for another language in that conversation (he asked for Persian in the session of 20 November; ask again in a new one).
10. **Answers on M1 of 20 November 2026:** the build VM's network is our own netstack, never NAT; Ubuntu's signature is checked with `ProtonMail/go-crypto` (ADR 0008); Claude Code enters the base image natively, not by npm (amendment B20); Rosetta stays in v1; `images.autoRebuild` stays on; the image builder's sandbox comes in M3. They are in section 1 of the M1 plan with the manager's own rulings.

The instruction of 13 November "for now just document and define the project" is replaced by items 8 and 9.

## 3. Waiting on the owner

Nothing blocks the work. These wait for him; ask one at a time when he is there, and go on meanwhile.

1. Confirm the Ubuntu signing key fingerprint in ADR 0008 against Ubuntu's own page (it is also in `docs/owner-test-plan.md`). The manager checked it from the key itself and from a good signature over Ubuntu's published checksums.
2. Accept ADR 0004 (schema checks generated from the schemas, no validator package)? M0 is built on that basis; the ADR file is not written.
3. Go through `docs/owner-test-plan.md` and approve or correct.
4. Spike 3 and anything in M3 that needs a real Claude credential: look in Vault first; if it is not there, he has to provide it.
5. Before the project is made public: the check of the name, and whether the two PDFs stay in the repository. (The licence is decided: Apache-2.0. The copyright line in `NOTICE` says "the Aviary authors" until the owner names the legal holder.)
6. Before M3: whether an Allow for a rule whose id is in `run.network.disable` is still added. Before M6: the 13 colour pairs that miss the contrast ratio.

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

- Under the standing go-ahead (section 2, item 9, and `.claude/rules/project.md`) the manager works step by step without waiting and reports each step in text. For what the go-ahead does not cover, the older rule holds: say what you intend, wait for approval, do only what was approved, verify, report; silence is not approval; one question at a time.
- Read-only work, local file changes and anything outward-facing (creating the GitLab project, pushing, downloads, real credentials) are separate approvals.
- No voice. His global rules of 20 November 2026 forbid `say` and every other spoken output; everything is text.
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
5. Before going public: check the name, decide about the PDFs.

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

## 14. Resume point (written 20 November 2026, before a restart of the Mac)

The owner asked for this handover so he can compact the session and restart the Mac, which was heavily loaded, and then tell the manager to continue. Read `.claude/rules/project.md` first, then this section, then sections 1 to 3 and 13.

- 19 December 2026 (newest; read this first): the agent browser (stage G) is planned and cut
  into tasks BR1 to BR12. Start from `docs/plans/agent-browser-tasks.md`, section 0, and the
  last section of this file.
- 11 December 2026: next version plan stages T and A built (commits 301f6b8 to 6cc0b7e), amendment C82, reader-thread stack fix a9b811a. Next: stage B (`docs/plans/next-version-plan.md`).
- 11 December 2026: next version plan stage C built (the agent asks for access, the person answers), amendment C84, records in the owner test plan section 57. Independent review in `docs/reviews/stage-c-access-review.md`.
- 11 December 2026: next version plan stage D built (a block list beside the allow list), amendment C85, records in the owner test plan section 57.

### Resume point, 11 December 2026 evening (newest; read this first)

The owner will clear the session and say "go on". Read `.claude/rules/project.md` (new rules of
11 December: `scripts/timed.sh` for every build and test, one test run checked by its log,
small reads and edits to a Haiku agent, Farsi replies to the owner), then this list.

Done and pushed (next version plan): T, A, B, C, D, E (E1 to E6), F (F1 to F4), R (root on
request, C86), resume with undecided Changes (C87, migration 11), the GitLab-style changes
review (file tree, folder ticks), the docked bottom shell panel, Delete in the Terminal bar,
the run title after a rename, and the chain rule (one live run per resume chain; Play on a live
chain attaches; resume goes from the newest ended run with an agent session).

Open, in this order (each point is cut into detailed tasks in `docs/plans/remaining-tasks.md`):
1. VM scenarios (12 December): `c9-access-session`, `r-root-once`, `r-root-session`,
   `r-root-deny` and the new `e7-mac-sync` pass on real VMs (owner test plan, section 58).
   Left: `f5-codex-chatgpt` waits for the owner's yes to use his ChatGPT sign-in.
2. Resume review leftovers: done (S4 a and c, N1 to N3; N4 is recorded). `make lint` fails with
   62 swift format errors in 20 old files (gate A's "2"); `swift format -i` on them fixes it.
3. Stage K, containers (plan section 10e): Podman rootless with `docker` and Compose, a
   pull-through image cache on the Mac, the Containers tab with logs, the Images page with VM
   and Container tabs and a new VM images design. Spikes SK-1, SK-2 first.
4. Stage S, the Mac's SSH key on request (section 10d). 5. Stage H, herdr (section 10b).
6. A short review of the chain rule (`RunCoordinator` resumeCheck, chainRuns, liveRun; `DaemonAPI.startRun`), not yet done. Full gate on a quiet machine (`make test`, `make lint`, `make test-xcode`,
   `make test-integration`); gate A's lint result (2) was never explained. 7. Screenshots of
   every changed screen to the owner; release only after his OK. Stage G gets its own plan.

The owner's own data: the Skein chain (preview data) has runs A to D; he applied A's changes;
no run is live. Docker Desktop was seen running on the Mac (not ours, left alone).
The last build for the owner: `.build/kept/Aviary-4fc5edf.app`, installed with `scripts/reinstall-preview.sh --from` it (keeps data).

### State on 3 December 2026, M5 wave 1 built (the live trace)

This subsection is the newest of section 14. Where they differ, this one is right.

- The owner asked for a live trace of a run. Plan `docs/plans/m5-plan.md` (rulings E1 to
  E12), survey `docs/plans/m5-survey.md`, review `docs/plans/m5-review-a.md`.
- Built: events for run lifecycle, requests, blocked requests, DNS and alerts, written by the
  daemon from data it already had (`EventAppend.swift`, `RecordSink.swift`,
  `LiveRunParts.swift`); the pulled calls `events` and `networkCoverage` (protocol 3,
  amendment C13); the Timeline and Network tabs of the run detail.
- Not run on a real VM and not seen in a live window. Plan task T6 (the scenario) is open.
- Next: wave 2, the Anthropic decoder in `av-proxy` (survey, "Wave 2"). It gives the rows the
  owner really asked for: prompt, assistant text, tool calls and results.
- A test that fails now and then, not from this wave:
  `LiveImageServicesTests.aClientCancelLeavesABuildARunStarted` (it sleeps 50 ms and then
  unwraps the first build).
- Open from the fix round: a first page that hits the 4 MiB cap gives fewer events and does
  not set `hasMore`; lifecycle times use the real clock in the live wiring (tests inject
  one); the Network table still scrolls sideways in the 340 pt pane; review findings A-8 and
  A-10 (plan ruling E13).
- The owner let this wave go on past the 70% usage mark (rule file, 3 December).
- Wave 1b, the trace page, built the same day (plan section 3b, rulings E14 to E17): the
  Runs page has a list mode and a trace mode (run list left, trace in the middle, session
  panel right). The contract between any agent and the app is `docs/trace-contract.md`; the
  panel is the pure function `SessionUse`. The agent's numbers stay "Not reported" until the
  decoder of wave 2 writes `context`, `user` and `tool` events. Checked by tests and renders
  only; no review (view code and one pure function). Open: the panel polls the run with its
  own feed, so an open run is polled twice; `RunDetailPane.swift` and `RunInfoTab.swift` are
  no longer used and can go; Return and Escape are not tested.
- The raven icon (amendment C14) is made but waits for the owner's yes before its commit.

### State on 2 December 2026, M6 part b first wave built and installed

This subsection was the newest of section 14 until 3 December.

- Plan `docs/plans/m6b-plan.md` (rulings P1 to P8), review `docs/plans/m6b-review.md`. Built: Credentials in Settings with the subscription token of `claude setup-token` (`apps/Aviary/Core/Sources/CredentialsModel.swift`, `Features/Settings/CredentialsSection.swift`), the Review page of the sidebar (`ReviewListModel.swift`, `Features/Review/ReviewPage.swift`), the Info tab of the run detail (`RunInfoRows.swift`, `Features/Runs/RunInfoTab.swift`), the Setup window (`SetupModel.swift`, `Features/Setup/SetupWindow.swift`), and `make install-preview` (`scripts/install-preview.sh`).
- Checks: `make m4-gate` passed in full on the wave before the review fixes; after the fixes the app tests, lint and the Xcode tests were run again. No screen was seen by a person.
- The preview is installed on the owner's Mac: `~/Applications/Aviary.app` and the link `~/.local/bin/aviary`. Nothing was started. Its folders are `~/.aviary-preview` and `~/Library/Application Support/Aviary Preview`.
- The owner's steps are section 10 of `docs/owner-test-plan.md`, the subscription steps included. No real token was used by anyone.
- The owner's first run failed on the model API schema (`context_management`). His decision: open everything for now (amendment C12, temporary). In open mode the agent's own rules lose schema, method and path limits and keep the credential. The preview's `config.yaml` sets `run.profile: open-network`. Not run on a VM yet. To take back later: follow the agent's real requests in the schema files, write `anthropic-account`, then remove `AgentRules.opened`. Known fault: `aviary config show` and `validate` ignore `AVIARY_ROOT`.
- Open: the gateway rule `anthropic-account` (amendment B13); review finding R-6; the next wave of M6 part b (Projects, History, New Run sheet, settings that write `config.yaml`); Timeline and Network wait for M5.
- Usage: the weekly limit stood at 69% (all models) when this wave ended. The owner's rule stops new work at 70% until the reset on 4 December 2026, 06:00 UTC. The exception in `.claude/rules/project.md` covered only this wave and the install.

### State on 2 December 2026, M4 wave C built, M4 closed


- Wave C of M4 is built, reviewed once and committed. The daemon's change API (`changeSets`, `changeSet`, `fileDiff`, `apply`, `undo`, `discard`, `resumeApply`; XPC protocol version 2; `daemon/aviaryd/Changes/Service`), `aviary review <run-id>` and the count line at run end (`cli/aviary/Run/ReviewCommand.swift`), the Review window with the chip on the Runs page and the URL scheme `aviary://review/<run-id>` (`apps/Aviary/Features/Review`, `apps/Aviary/Core/Sources/ReviewModel.swift`), the real VM scenarios `run-apply-undo` and `run-hostile-workspace`, and `make m4-gate`.
- Review: `docs/plans/m4-review-c.md` (C-1 to C-8). Fixed in one round: C-1 and C-5 by ruling H36 (each run records the identity of its project folder in `runs/<id>/project-root.json`; Apply, Undo and resume check against it), C-2 (after Undo only restored rows are ticked) and C-8 (a real backslash is doubled in the display form). Accepted for M7 in H36: C-3, C-4, C-6, C-7. No second review pass was made.
- Found by the first real run and fixed in the product (ruling H35): the project record kept the folder identity from project creation, so a folder deleted and made again could never be applied to. The record is refreshed at each run start.
- Checked by the managing session after the fixes: `make m4-gate` passed in full (`m0` to `m3` gates, the helper's tests with the race detector and its fuzz targets, `tests/security/sandbox-diff.sh` with 26 checks), and on real VMs `run-checkpoint`, `run-hostile-workspace` and `run-apply-undo` (15 of 15, run again after the H36 fix). `run-checkpoint` and `run-hostile-workspace` were not run again after the review fixes.
- Open fault: inside the VM `chmod` on a file that came from the project fails with "Operation not permitted", because the guest shows project files as owned by root. Edit, replace and delete work. The fix belongs to the guest's mount (user mapping) and is not planned. The scenario makes its mode change by copy, `chmod`, move.
- Open, recorded in `docs/owner-test-plan.md` 9.3: nobody has seen the Review window on screen; conflicts show only after an apply reports them; no line counts per row; unified diff only; apply progress is not sent over XPC; cancelling a diff; the retention sweep (H30); the 10,000-file checkpoint timing (H31). The guest test `TestTheAgentInheritsOnlyItsOwnDescriptors` is unstable.
- This is the agreed stopping point for a first hand trial by the owner: a run, a review, Apply and Undo work end to end with the fake agent. Not usable yet as a product: Claude Code with a real credential is untested (M3 task 23), there is no installer and no signing for other Macs, and M5, M6 part b, M7 and M11 are not built.
- Next: the owner's hand test of sections 5 to 9.3 of the test plan. Then M5 (record) needs a plan. Check the weekly usage first (`.claude/rules/project.md`); the reset is 4 December 2026, 06:00 UTC.

### State on 2 December 2026, M4 wave B built

- Wave B of M4 is built, reviewed and committed: the apply planner (`daemon/aviaryd/Changes/Plan`), the apply executor with recovery and Undo (`Changes/Apply`), the sandboxed `av-diff` runner and the change set builder (`Changes/Diff`, `sandbox/diff.sb`), the final checkpoint (`Changes/Checkpoint`) and its wiring into the daemon (`LiveRunCheckpoints` in `daemon/aviaryd/Runs/LiveRunParts.swift`, `VMManager.pauseForCheckpoint`).
- Review: `docs/plans/m4-review-b.md` (0 High, 3 Medium, 10 Low, by reading). Fixed in one round: B-1, B-2, B-3, B-5, B-6, B-10 (sync only), B-13 and the first half of B-12. Accepted as ruling H34 of the plan: B-4, B-7, B-8, B-9, B-11 and the second half of B-12. No second review pass was made; the managing session read the rollback and Finish paths after the fix.
- Checked by the managing session after the fixes: full build, `AviaryChangesTests` (244), `AviaryRunsTests` (146), `AviaryVMTests` (155), `AviarydTests` (136), `AviaryStorageTests` (104), `make lint`, `tests/security/sandbox-diff.sh` (26 checks), and the real VM scenario `run-checkpoint` twice (`make m4-integration`, needs `AVIARY_ALLOW_VM=1`). Not run: the full Swift suite, `make m3-gate`, Go tests (no Go file changed in wave B).
- Measured on the real VM for a project of 10 entries: flush 2 ms, pause 0 ms, clone 1 ms, diff 15 ms. The 10,000-file timing of H31 is not measured.
- Open for wave C: task 11 must call the engine function that rebuilds an apply whose journal is complete but has no stored row, beside `interruptedApplies`, at daemon start (H34). `tests/security/sandbox-diff.sh` is in no make target yet; task 15 adds it to `make m4-gate`. Cancelling a running diff is not wired. Apply and Undo have not run against a real VM run.
- Usage rule of the owner (2 December): stop at 70% of the weekly usage of all models and go on after the reset (`.claude/rules/project.md`).
- Next: wave C, tasks 11 to 15.

### State on 2 December 2026, M4 wave A built


- Wave A of M4 is built, reviewed and committed: the helper `av-diff` (`helpers/av-diff`, its own Go module), safe file operations (`daemon/aviaryd/Changes/SafeFS`), the apply journal (`daemon/aviaryd/Changes/Journal`), the storage functions for change sets, and the guest messages `flush` and `flushed`. The guest protocol number is now 2, so the base image must be rebuilt before a real checkpoint (wave B, task 10).
- Reviews: `docs/plans/m4-review-a.md` (0 High, 5 Medium, 10 Low) and a second pass on the SafeFS fix, `docs/plans/m4-review-a2.md` (0 High, 3 Medium, 6 Low). All Medium findings are fixed. What stays open is ruling H33 of the plan: accepted limits and the points handed to tasks 8 and 10.
- Checked by the managing session: full build, `AviaryChangesTests` (90), `AviaryStorageTests` (104), `AviaryKitTests` (172), `AviaryTelemetryTests` (136), `AviaryImagesTests` (219), guest and helper Go tests with the race detector, four fuzz targets of the helper for 30 s each, `make lint`. Not run: the full Swift suite, `make m3-gate`, any VM.
- Unstable test, older than M4: `TestTheAgentInheritsOnlyItsOwnDescriptors` in `guest/linux/internal/run` failed once under the race detector (the test's log function is called after the test ended) and passed in four later runs. A fault of the test; to fix when the file is next touched.
- Not answered by the guest fix: a failed process listing in `flush` still answers success.
- Next: wave B, tasks 7 and 9 first, then 8 and 10.

### State on 2 December 2026, M4 planned

An older subsection; the one above is newer.

- M3 is closed: `make m3-gate` passed, commit `a8c1818` is pushed. Two unstable tests were fixed on the way; both were faults of the test.
- M4 (changes) is planned and not started: `docs/plans/m4-plan.md` with rulings H1 to H32, and `docs/plans/m4-survey.md` (requirements in parts A to G, the code in part H, the files each task owns at the end). Amendment C11 adds the call `resumeApply`.
- The plan has three waves. A: `av-diff`, safe file operations, the journal, storage functions, the guest flush message. B: the apply planner and executor with undo and recovery, the `av-diff` runner under `diff.sb`, the checkpoint in the run path. C: the daemon API, `aviary review`, the Review window, the scenarios on real VMs and `make m4-gate`.
- Open and not in M4: the hourly retention sweep for old workspaces, checkpoints and undo data (ruling H30). It must be built before the full v1.
- Ledger for M4: `~/.claude/ledgers/aviary/m4.md`.
- Next: wave A of M4, tasks 1 to 6.

### State on 2 December 2026, after M3 wave C

An older subsection; the one above is newer.

- M3 wave C is built: the daemon starts a gateway (`av-netstack`, `av-proxy`, `av-injector`) for every run VM and build VM, stores the helpers' records, and has the credential commands (`aviary credential set`, `list`, `remove`) and the daemon call that adds an allow rule to a running gateway (no command or screen for it yet). Rulings G21 to G25 are in `docs/plans/m3-plan.md`.
- Real VM: the `gateway` scenario passes. It builds the base image through the build gateway, then runs a probe in allowlist mode and in open mode against real hosts that need no credential (ruling G22). 19 of 19 checks passed on 2 December 2026 (macOS 27.2.1), in the fifth run. Runs one to three stopped at the two faults of rulings G24 and G25; run four failed one check through a fault of the scenario's own query.
- Two faults showed only on a real VM, and both are fixed. (1) macOS loses a socket handed to another process when the sender closes it first; the proxy now waits for the injector's confirmation (G24). (2) A base build downloaded over HTTPS before the guest had the gateway's CA; the host now runs the Node.js and agent installs as build steps (G25).
- Reviews: `docs/plans/m3-review-c.md` (0 High, 1 Medium, fixed) and `m3-review-c2.md` (0 High, 0 Medium). G25 came after the reviews and had none; it moves two existing scripts from cloud-init to build steps and changes no boundary.
- Not done: task 23 (Claude Code answers a prompt through the gateway). It needs a real credential; Vault `kv/platform/anthropic` holds none. See `docs/owner-test-plan.md` section 8.
- Known limits, all recorded in the plan or the reviews:
  - No shipped helper can use a fake upstream, so the credential path on a real VM waits for task 23.
  - The `anthropic-account` rule waits for spike 3.
  - A model API request body is limited to 32 MiB.
  - There is no git credential helper.
  - `agentRuleIDs` is not passed to the resolver, so a project rule with an agent rule's id fails at run start, not at config load.
  - Review findings accepted as Low: C-2 (a record reader and a reused descriptor), C-5 (Keychain accessibility, to confirm on a signed build), C-6 (16 home files plus the pre-seeded one), C2-1 to C2-3 (the stream channel's lock and limits, the rule limit on a push).
  - A blocked exchange is stored with no status; the 403 the agent sees is Aviary's own.
- Next: M4 (changes) by `docs/plans/roadmap.md`. It is not planned yet. Section 8 of the owner test plan waits on the owner and does not block it.

### State on 2 December 2026, after M3 waves A and B

An older subsection; the one above is newer.

- M3 waves A and B are built (plan `docs/plans/m3-plan.md`, rulings G1 to G20). Wave A: the policy engine, the address guard, the wire format, the run CA and the credential store. Wave B: `av-netstack` in full (`gateway/internal/netstack`, `dnsgate`), the canonical HTTP layer (`httpcanon`), the model API checker (`modelcheck`, rule files in `apps/Aviary/Resources/rules/`), `av-proxy` (`gateway/internal/proxy`), `av-injector` (`gateway/internal/inject`) and the four sandbox profiles (`sandbox/`). The development relay is deleted.
- Reviews: `docs/plans/m3-review-a.md` (with its second pass), `m3-review-b1.md`, `m3-review-b2.md` and `m3-review-b-pass2.md`. No path was found for a secret to reach a wrong host or for guest traffic to pass the hand-off.
- Exercised: Go tests with the race detector in every gateway package, `make lint`, `make build`, and the four `tests/security/sandbox-*.sh` scripts on macOS 27.2.1. Not exercised: anything on a real VM. No VM can boot until task 13 of wave C: `daemon/aviaryd/VM/BuildNetwork.swift` still starts `av-netstack` with the old `--fd 3` flag, and the relay is gone.
- Known limits of v1, recorded so nobody "fixes" them by accident:
  - B2-6: `av-injector` does not repeat the schema check of `av-proxy`. It would need the rules folder and a second parser in the process that holds the secrets.
  - B2-7: `av-proxy` holds the run CA key as a string in memory.
  - Answer masking in `av-injector` covers the secret as sent, percent-encoded, JSON-escaped and in base64 of the basic pair, also across reads and frames. It does not cover a server that changes the secret in another way, nor a cut-off start shorter than 8 bytes at the end of a body or of a WebSocket frame.
  - HTTP/2 in `av-proxy`: at most 256 requests in flight per run, 16 streams per connection, 16 KiB of headers per request. A guest can still make the proxy hold about 148 MiB of header memory (about 648 MiB under heavy load). A real model API request uses 2 to 4 KiB of headers; if the real agent needs more, task 23 will show it.
  - A guest that answers HTTP/2 PINGs and sends no data can hold a stream open. It costs at most 64 KiB and one of the guest's own connections.
  - The new injector alerts (compressed answer, an allow-rule that names a credential) use the alert kind `placeholder-misuse` with their own detail text.
- Carried into wave C:
  - Task 13: the new helper flags and descriptors; removing Keychain items with no row (A-5); `TMPDIR` inside the image builder's work folder and an output folder that exists before it starts; `av-proxy` and `av-injector` exit 1 on SIGTERM before their first control frame, where their text says 0.
  - Wire: `InjectorConfig` has no rules and `Credential` has no host, so the injector reads `allow-rule` frames after `start`; give the wire both, and a third alert kind.
  - The `credentials` table has no kind and no prefix column (a migration).
  - Task 21: the relay lines left in `Makefile`, `project.yml` and `tests/security/release-network.sh`.
  - Task 24: the new fuzz targets are not in the Makefile yet.
- The API field list of the two rule files was read from the public reference on 2 December 2026 (`checkedOn`). `temperature`, `top_p`, `top_k` and `mcp_servers` were not on that page and are refused; check them with the real agent in task 23.

### State on 2 December 2026, after M2b wave C

- M2b wave C is built: plan `docs/plans/m2b-plan.md`, rulings T14 to T18, tasks 12 to 22, amendment C7. The image commands go through the daemon (`imageStatus`, `buildImage`, `buildBase`, `cancelBuild`, `listBuilds`, `readBuildLog`; one build queue shared by clients and runs). The agent's state is saved after each run and restored before the next: `projects/<project-id>/agent-state/<agent-id>/state.bin`, mode 0600, with limits (20,000 files, 64 MiB per file, 256 MiB in all). `aviary run --no-saved-state` neither restores nor saves.
- Three independent reviews: `docs/plans/m2b-review-c.md` (0 high, 4 medium, 7 low; rulings T16) and a second pass over the fixes, `docs/plans/m2b-review-c2.md` (0 high, 1 medium, 4 low; rulings T17), and a third pass over those fixes, `docs/plans/m2b-review-c3.md` (0 high, 1 medium, 6 low; rulings T18). All findings are fixed with tests or accepted in a ruling.
- Real VMs: on 2 December, after the T18 fixes, twelve scenarios ran on real VMs: `run-state`, `run-stop`, `run-attach`, `run-cast`, `run-version`, `run-shell`, `run-resize`, `run-pipe`, `run-workspace`, `run-boundary` and `run-filter` passed at once. `image-xpc` failed one check: a request right after a build ended joined that build and did not answer "Nothing was built". The fix is in `LiveImageServices.swift` (a client request that joins a build whose row says it ended waits for the registry and asks again), with a unit test; `image-xpc` then passed alone. Earlier the same day `run-stop` showed a real fault (exit 74 for a stopped run), fixed with `RunSummary.ending`.
- Not exercised: the hand steps of `docs/owner-test-plan.md` section 7; the limits of the saved state on a real VM; a saved state of the real Claude Code agent (needs a key, M3).
- Gates: `make m2b-gate` (no VM) and `make m2b-integration` (four scenarios, needs `AVIARY_ALLOW_VM=1`).
- Two old timing tests fail now and then when the whole Swift suite runs in parallel on a loaded Mac: `RunCoordinatorTests.vmThatStopsWhileTheRunStartsFailsTheRunAtOnce` and `GuestChannelsTests.aFloodIsLimited` (each once in four full runs on 2 December; alone they passed six of six). They are open: make them independent of timing before M3 adds load.
- The fixes of T18 had the manager's checks and the real runs, but no fourth review.
- Next: M3 (the gateway and the keys). The plan is `docs/plans/m3-plan.md` (rulings G1 to G18, amendments C8 and C9, three waves); its facts are in `docs/plans/m3-survey.md`. Nothing of it is built. The Allow question is closed by G1. Vault names `kv/platform/anthropic` but holds no current value (checked 2 December), so the run with a real credential (task 23) is an owner step.

### State on 2 December 2026, after M2b waves A and B

Older than the subsection above.

- M2b waves A and B are built: plan `docs/plans/m2b-plan.md`, rulings T1 to T13, tasks 1 to 11. Wave A: the git index reader (tracked and excluded files, amendment A5), the cast recorder, the sleep watcher with pause reasons, the folder access probe (amendment B9), the login service wrapper and plist. Wave B: the terminal fan-out with `attachRun`, the command `aviary attach`, the coordinator wiring, the run state Paused, the disk and sleep watches started by `aviaryd serve`.
- Two independent reviews: `docs/plans/m2b-review-a.md` (wave A, decisions in T10) and `docs/plans/m2b-review-b.md` (wave B: 0 high, 1 medium, 9 low; decisions in T13). All findings are fixed with tests or accepted in a ruling.
- Real VMs: before the fixes of review B, `run-attach`, `run-cast` and seven of the eight M2a scenarios passed (`run-filter` failed in the base build on an apt download). After the fixes, `run-attach` (9 checks, with the hangup of an attached terminal), `run-cast` and `run-filter` passed. The other seven M2a scenarios were not run again after the fixes.
- Not exercised: a real sleep, the live power-event source, the macOS folder prompt, a real `SMAppService` registration, a full disk on a real VM. The owner's steps are in `docs/owner-test-plan.md`, section 6.
- Gates: `make m2b-gate` (no VM) and `make m2b-integration` (needs `AVIARY_ALLOW_VM=1`).
- Next: wave C of M2b (the image commands behind XPC and saved agent state; `docs/plans/m2b-survey.md`, sections 5 and 7; its rulings are T14 and T15 and its task blocks are tasks 12 to 20 of the plan; nothing of it is built), then M3.

### State on 2 December 2026, after the preview app (M6 part a)

Older than the subsection above.

Notes for the later installer (M11), with each point marked tested, from the code or unknown:
`docs/installer-notes.md`. Aviary has run on one Mac only (macOS 27.2.1, Apple silicon).

- M6 part a is built and tried: plan `docs/plans/m6-plan.md`, rulings S1 to S18, tasks 0 to 8. The app (`make app`, a Debug build) registers its own `aviaryd serve` with launchd at launch and removes it at quit. Pages: Dashboard, Runs, Images, Settings; Review, Timeline and Gateway are "Coming soon" pages with no control. The command is the wrapper `~/.aviary-preview/bin/aviary`. Everything that is not a view is in the module `AviaryAppCore` (`apps/Aviary/Core/`).
- Tried on real VMs, with roots under `~/Library/Caches/aviary-m6-trial` (deleted afterwards): the launchd job and the daemon inside `Aviary.app`; a base image build through the live model (187 s with the download); `aviary run -- --version` through the wrapper; a run listed, stopped with `aviary stop`; quit by SIGTERM with no run and during a run (the app is gone in 1 s, no job, no process, the run ends); a build cancelled by SIGTERM (the child is gone in 1 s, the earlier image stays current).
- The trial found one fault, fixed: the SIGTERM handler called `terminate` from the main dispatch queue, where the wait for the shutdown can never end. It now goes through a run loop block.
- The independent review (2 high, 5 medium, 7 low) is fixed with tests except four low points, which are open: the command shown on the Dashboard is not quoted for a root with a space (the default has none); `LiveDaemonClient` retries any error once, so a `stopRun` can be sent twice; the wrapper does not pass a custom data folder to the CLI; a second copy of the app with the same root boots out the first one's daemon.
- Nobody has clicked the app. The managing session cannot. The steps are in `docs/owner-test-plan.md`, section 5. No screenshot of the real window exists; the render tests' PNGs are in `.build/render` after `make test-xcode`.
- The gate is `make m6-gate`.
- Next: M2b and M3 (the gateway and the keys), in the order of `docs/plans/roadmap.md`.

### State on 2 December 2026, after the real runs of M2a

Older than the subsection above.

- M2a is built and run: plan `docs/plans/m2-plan.md`, tasks 1 to 19. All eight run scenarios pass on real VMs (`run-version`, `run-shell`, `run-resize`, `run-pipe`, `run-workspace`, `run-boundary`, `run-stop`, `run-filter`). Cold start of `claude --version`: 4.6 s under load, budget 15 s.
- The real runs showed four faults, each fixed with a test: a terminal frame sent before the guest's channel was open ended the run (R21); an argument with a line feed was refused (R20); the guest got an empty list of VM-local folders, so `node_modules` written in the VM reached the output folder (R22); a link at the project's file folder was followed. Two more were faults of the test runner: its pty gave the program no controlling terminal, and a script longer than one argument.
- The owner asked for helper agents again (builders on a smaller model, the managing session checks and gates). "How to run a helper" below is in use, with `docs/plans/builder-rules.md`.
- For a run by hand: `aviary-integration run-hands-on` (owner's test plan, 4.2). It is in no gate.
- Next: the M6 shell for the preview, then M2b and M3. Open from M2a: runner review L3 to L6 (`.build/` holds no copy after a clean; the findings are low), `buildAndWait` has no deadline, FS-8 and the root half of FS-10, `project.yml` lacks the run modules for a Release build, each scenario builds the base image again (about 2 minutes each).

### State on 27 November 2026, after the real boots

This subsection is newer than the rest of section 14. Where they differ, this one is right.

- Tasks 29, 30 and 31 are done: B1 (smoke), B2 (base image) and B3 (`make m1-integration`, 13 of 13 scenarios) passed on real VMs. Task 32 (B4) is optional and has not run. The numbers and the five faults the runs showed are in `docs/plans/m1-plan.md`, rulings of 27 November 2026.
- Claude Code is pinned to 2.1.332 in `imagebuilder/internal/seed/pins.go` and `apps/Aviary/Resources/agents/claude-code.json`; a test holds the two equal. `gi1.yaml` holds real pins for Lua 5.4.9 and shfmt v3.14.1.
- The owner confirmed the preview scope (amendment C4) and told the managing session to do all work itself, with no helper agents. The section "How to run a helper" below is not in use.
- Every real run used `AVIARY_LOAD_WARN_ONLY=1`: the runner records the load and boots anyway. The owner's own apps keep the load near or above 8. All timings are "measured under load". The load rule itself is unchanged.
- The run command is `AVIARY_ALLOW_VM=1 AVIARY_LOAD_WARN_ONLY=1 scripts/test-wrap.sh make m1-integration`: about 25 minutes, about 70 boots, about 60 GB of sealed images at the end. Sealed images are read-only and flagged immutable; to delete the test images: `chflags -R nouchg`, `chmod -R u+w`, then `rm -rf`, on `~/Library/Caches/aviary-m1/images` only. The Ubuntu download (592 MB) stays in `~/Library/Caches/aviary-m1/downloads`.
- New open points: hashing a sealed disk takes about 50 s in a Debug build, most of a small project build (55 s); `TestClaudeCodeUnpinnedUntilB2` in `imagebuilder/internal/seed/pins_test.go` still passes but its name is out of date; the ledger of M1 is `~/.claude/ledgers/aviary/m1.md`.
- Next: spike 2 (the file door), then the plan of M2, then the preview (roadmap section 5).

### State on 3 December 2026, after M5 wave 2

M5 wave 2 is built, reviewed once and fixed once (plan `docs/plans/m5-plan.md`, sections 3c
and 3d, rulings E18 to E37). `av-proxy` decodes the agent's calls to `api.anthropic.com` into
events and captures headers and bodies; the daemon stores them and serves `eventBlob`,
`runPolicy` and `removeRule` (protocol 4); the app shows turns, lanes, a detail window for
each kind of row and the session settings. Nothing of it has run on a real VM. The steps for
the owner are in `docs/owner-test-plan.md`, section 12.

### State on 3 December 2026, after M5 wave 3

The owner's first real run found that every run ended at once: the run's reader refused
`event` and `capture` records from `av-proxy` (fixed in commit a9cb678, ruling E43). Wave 3
(plan section 3e, rulings E38 to E43, amendments C17 and C18) adds the `set-mode` control
message and the calls `setNetworkMode` and `setAgentPermissions` (protocol 5), passes the
agent's skip-permissions arguments for real, moves Review into a Changes tab of the run's
page and takes every button off the runs list. Nothing of it has run on a real VM. The
owner's steps are in `docs/owner-test-plan.md`, section 13.

### What is true right now

- `main` equals `origin/main` and the working tree is clean. The last commit is the one that holds this text. No helper agent, build, test or VM process is running. Neither `~/.aviary` nor `~/Library/Application Support/Aviary` exists; no test has touched the real home folder.
- `make m1-gate` exits 0, run by the manager on that commit. It runs the M0 gate with the Go proxy off, the Release build network guard, the integration runner's build, self-test (46 checks) and its one no-boot scenario, and 30 seconds of fuzzing on each of six Go parsers.
- M1's code is complete for tasks 1 to 28. Everything was tested with fakes. **No VM has been booted and no image downloaded.** Expect real faults at the first boots.
- What exists, by folder: `shared/AviaryKit/.../Guest/` and `guest/linux/internal/proto` (the vsock messages, 132 shared contract fixtures in `tests/fixtures/vsock/`, made by a scratch generator that is not in the repository); `daemon/aviaryd/Storage`, `Images` (key, steps, manifest, status, retention, build driver and queue, base build), `VM` (configuration, disk operations, `VMManager`, build network), `Telemetry` (guest channels), `Gateway` (helper supervisor), `Daemon` (foreground mode); `imagebuilder/` (fetch, signature, qcow2 to RAW, seed); `guest/linux/` (agent, provisioning, vsock listener, the A1 probe); `gateway/` (`av-netstack` with a Debug-only relay); `cli/aviary/` (`config` and `image` commands); `tests/integration/runner/` (15 scenarios, `aviary-integration --list`); `tests/security/release-network.sh`.
- Pins: Ubuntu `release-20261017` and its key are in the code; Node.js 22.23.5 is pinned in `imagebuilder/internal/seed/pins.go`; **Claude Code is not pinned yet**, so a base build refuses to start until B2 sets `ClaudeCodeVersion` and `ClaudeCodeSHA256` there and `install.version` in `apps/Aviary/Resources/agents/claude-code.json` (a Go test fails if the two differ). The sources are in the M1 plan, section 1, "Pin sources".

### State on 3 December 2026, after M5 wave 4

Wave 4 is in `docs/plans/m5-plan.md` section 3f (rulings E45 to E52), amendments C19 and
C20, and section 14 of `docs/owner-test-plan.md`. The decoder now reads real requests; check
it with `AVIARY_REPLAY_DIR` and private captures. The city table is not in git: run
`make geo-data` before `make app`; the month and hash are pinned in the Makefile and must
be updated by hand, because DB-IP removes old files. Left open: the parts in
`docs/adding-an-agent.md` under "Not yet modular", and a third agent permission
(`acceptEdits`).

### State on 3 December 2026, after M5 wave 5

Wave 5 is built, checked and pushed: turn lines and cut idle time on the lanes ("Turns" is
the default view), zoom and pan on lanes and map, one time range for the whole run page,
a live change set at each turn end (plan rulings E53 to E61, amendments C21 and C22), and
Files and Memory lanes with a Memory tab. Not run: a real VM, `make m4-gate`. The owner
tests with `docs/owner-test-plan.md`, section 15. Open from the review: cleanup of a
left-over live set at daemon start; a refresh on the app's request needs protocol 6.

### State on 3 December 2026, after M5 wave 6

Wave 6 is built, checked and pushed in eight commits: live Changes reload and one runs page
(step 1), the session page with pin, rename and sort (2), a history of each file's changes
(3), a Terminal tab and runs that go on in the background, with `run -i` and Ctrl-] to leave
(4, 5b), delete and resume (5), real disk use and clean-up after the Changes are decided
(5c), standby after 60 s idle and Pause (6). Plans: `docs/plans/m5-wave6-plan.md` and
`docs/plans/m5-wave6-step5c.md` (rulings E62 to E97), amendments C23 to C32. Protocol 11,
schema 6. Each daemon step had one independent review and one fix round. Not run: a real VM,
`make m4-gate`, real login items, real VM pause and resume. The owner tests with
`docs/owner-test-plan.md`, section 16. Open: review lows L4 and L6 of step 5c; the gateway
does not report an open exchange, so standby waits for a turn end instead (E95); tests that
depend on timing fail when other processes push the load average above about 60 (the Go
`TestSetMode...` tests and four `DiffRunnerTests`); they pass on a rerun when the load drops.

On 4 December 2026, after two reviews, E98 was settled: a turn with no seen end never leads
to standby by itself, and Pause by hand works 5 minutes after the last model request. The
owner's findings of that day are ruling E99: the main window has no toolbar, the panel
toggles are in a row under the page, the Terminal tab attaches when the run becomes Running,
and a tab takes a click on its whole pill. None of E99 was run in the real app.

Also on 4 December 2026, wave 7 (`docs/plans/m5-wave7-plan.md`) added to the run's right
panel a Tokens group, a Background tasks group with a detail window, and Model and Effort
pickers (protocol 12, amendment C33, from the next start), and redrew the Dashboard, Images,
Settings and Review pages. Nothing of it was run in the real app; see section 17 of
`docs/owner-test-plan.md`.

Also on 4 December 2026, wave 8 (`docs/plans/m5-wave8-plan.md`, rulings H1 to H6) answered
the owner's look at the preview: the right panel is a column of the Runs page only and the
run list has a toggle; the Model picker lists more names and an "Other" entry; the terminal
is more transparent; the pages use the whole width and the Dashboard shows more; the
`context` event carries the sizes of the request's parts and the panel shows a context
split; Settings can delete all ended runs. No protocol or schema change. Nothing of it was
run in the real app; see section 18 of `docs/owner-test-plan.md`.

Also on 4 December 2026, wave 9 (`docs/plans/m5-wave9-plan.md`, rulings I1 to I4): a file
dropped on the open run's page or pasted in the Terminal tab is copied by the daemon into
the run's inbox (`vms/<vm>/share/inbox/`, in the guest `/mnt/share/inbox/`) and its guest
path is typed into the terminal; `aviary run` and `aviary attach` do the same for a pasted
path of a file, with fixed refusals and `--no-paste-files`; the Model picker takes its list
from the Claude Code on the Mac (`initialize`, no model call), with the built-in list as the
fallback. Protocol 13, amendment C34. The VM's own `/model` list is short because the VM
logs in with a token that carries no account. Nothing of it was run in the real app or with
a real VM; see section 19 of `docs/owner-test-plan.md`.

Also on 4 December 2026, wave 10 (`docs/plans/m5-wave10-plan.md`, rulings J1 to J4): the
Terminal tab has a fourth button, "Shell terminals", that opens a part below the agent's
terminal with shell terminals in the run's VM, each in its own tab (`bash 1`, `bash 2`, a
"+", a close mark, rename by double click or the context menu). The guest listens on vsock
port 1019 (one connection, one `/bin/bash -l` as the agent's user), the daemon's `openShell`
relays it, at most 8 a run, nothing of a shell is recorded. Guest protocol 3, XPC protocol
14, amendment C35. The guest binary changed, so the base image and every project image are
out of date and are built again at the next start. Nothing of it was run in the real app or
with a real VM; see section 20 of `docs/owner-test-plan.md`.

Also on 4 December 2026, wave 11 (`docs/plans/m5-wave11-plan.md`, rulings K1 to K4), first
wave of `docs/plans/roadmap-after-wave10.md` (waves 11 to 16, asked by the owner after his
real run of wave 10). The Model picker asks every trusted `claude` on the Mac and keeps the
list of the newest version, shown with the agent's own names. The daemon owns the base
build: the image list says whether the base is missing, current, out of date or building;
a run start builds a missing or out-of-date base and waits; the app builds through
`buildBase`, also beside an active run, and by itself when the base is missing or out of
date. XPC protocol 15, amendment C36. The shell toggle sits in a bottom bar of the Terminal
tab. The gate found a real fault: a stream handed from av-netstack to av-proxy was
sometimes dead on arrival, because macOS drops a Unix socket that is closed while in
flight; the sender now keeps its copy until the receiver acknowledges it (K4). Nothing of
it was run in the real app or with a real VM; see section 21 of `docs/owner-test-plan.md`.

Also on 4 December 2026, wave 12 (`docs/plans/m5-wave12-plan.md`, rulings L1 to L13). The
run page has a Settings tab: the run's settings in groups, each with its value and its
level, saved for the project through two calls (`runSettings`, `setProjectSetting`; XPC
protocol 16, amendment C37). The CLI has short and long flags, `--cpus`, `--memory`,
`--volume`, `--model`, `--effort`, the `settings` command and `aviary reference`
(`docs/cli-reference.md`, checked by lint). Further folders of the Mac (`run.filesystem.volumes`,
at most 8) are cloned into the run's share and bound read-only at exactly the Mac's path
(guest protocol 4, amendment C38); the guest binary changed, so the images are built again.
The daemon watches the Mac's copy while a run is active and the run page shows a notice
(amendment C39). The owner's real run of waves 9 and 10 showed five faults, fixed here: the
agent may set the Mac's clipboard through OSC 52 only right after a mouse release that went
to it, and Option-drag selects locally (amendment C40, which changes ruling E75); the wheel
scrolls; the terminal view takes dropped files and pictures; the map has its own tokens;
Timeline and Network show the newest row on top with a time rail. Nothing of it was run in
the real app or with a real VM; see section 22 of `docs/owner-test-plan.md`.
On 5 December 2026, wave 13 (`docs/plans/m5-wave13-plan.md`, rulings M1 to M9). Ports of
the VM on the Mac (`run.ports`, `-p`; loopback only; guest vsock port 1018, guest protocol
5; XPC protocol 17; amendment C41). A firewall by domain, address, range and country,
decided in av-injector on the real address after `netcheck.Guard`
(`run.network.blockAddresses`, `run.network.blockCountries` with the default `["KP"]`;
the daemon turns countries into ranges from the country table, whose reader now lives in
`AviaryKit`; amendment C42). Bypass hosts (`run.network.tlsPassthrough`, port 443 only,
not inspected, no credential; amendment C43, which reopens a point of ADR 0006). The
Settings tab has the groups Firewall and Ports. A race in standby (a late resume right
after the clock's pause) and the time limit of the diff helper under load were fixed on
the way. The guest binary changed, so the images are built again. Nothing of it was run
in the real app or with a real VM; see section 23 of `docs/owner-test-plan.md`.

The owner answered `docs/plans/context-plan.md` on 5 December 2026 (its section 10) and
gave a standing go-ahead for all four stages (`.claude/rules/project.md`). Order from
here: stage 1 of the context plan, stage 2, wave 14, stage 3, stage 4, then waves 15 and
16. A stage's state is written here when it ends or when the usage mark stops the work.

Stage 1 of the context plan, built on 5 December 2026. XPC protocol 19, storage schema 7,
guest protocol 5, amendments C44 and C45. What exists: the keys `run.context.size`,
`warnAt`, `actAt`, `atAct` (only `notify`) and `auto.context`, `auto.provider` (only `off`,
`suggest` and `rules`; the daemon refuses the rest until they are built); the context size
as a launch argument from the agent definition's `context` block; the `context` event with
the request class and the MCP servers by name, count and bytes; the Context tab of a run
(Now, Over time, Parts, MCP servers, Settings, Suggestions, Compact now, Clear, Export);
`aviary context <run>`, `aviary context <run> export` and `--context-size`; the suggestion
rules as one function in AviaryKit (`ContextAdvice`), used by the app, the CLI and the
daemon; the `advisor` event with its own lane; the suggestion record kept by the daemon
(`<data>/advice/<runId>.json`, deleted with the run). Reviews: `CTX-DAEMON-1`,
`CTX-ADVICE-1` and the pair `CTX-APP-2` and `CTX-CLI-2` each had one independent review
and one fix round. Left from stage 1: `aviary context <run> compact` (the CLI has no call
that tells it the turn ended), a Compact button in the side bar, Compact and Clear for an
agent definition the person wrote (the commands come from the bundled definitions only).
Nothing of it was run in the real app or with a real VM; see section 24 of
`docs/owner-test-plan.md`. Next: stage 2 (MCP allowlist, compact or pause at the act
mark), then wave 14.

#### Resume point: after wave 14 (written 5 December 2026)

The owner clears the session and says "continue". Start here. Read
`.claude/rules/project.md` first: its section "Cost, time and code quality" says how the
managing session works (small tasks, one review per stage, one gate per stage).

State. Done, committed and pushed (no tag): stage 2 of the context plan; the structure
fixes (the XPC protocol number asserted in one test, `SettingKeyTable.swift` read by the app
and the CLI, a map per area in `docs/maps`, `RunAgentTyping` removed); wave 14, sign-in per
agent (`docs/plans/m5-wave14-plan.md` with its Result, amendment C48, XPC protocol 21,
section 26 of `docs/owner-test-plan.md`). A builder starts from `docs/maps/README.md`.

Checked by the managing session on 5 December 2026, one full gate
(`zsh .build/w6-gate.sh w14`): gateway Go tests 0, build 0, AviaryKitTests 227,
AviaryGatewayTests 140, AviaryStorageTests 161, AviaryRunsTests 400, AviaryWorkspaceTests
249, AviaryTelemetryTests 215, AviarydTests 279, AviaryChangesTests 386, AviaryAppCoreTests
787, AviaryDesignSystemTests 61, AviaryCLITests 400, lint 0, `make test-xcode` 0,
`make app` 0. AviaryImagesTests failed in the gate on one test (the new key
`run.agent.signIn` was not in the list of `ImageKeyTests`); the key was added to the list
and the package then passed with 288. The gate was not run again after that one line.

Not done, not verified:

- Nothing of wave 14 ran in the real app, a VM or with a real credential. Aviary never ran
  `claude setup-token`. Guessed facts G1 to G3 of the wave's plan stand; section 26 of the
  test plan says what the owner checks.
- Left from the review of wave 14 (`.build/w14-review.md`, not committed): L7 (one stored
  record that does not decode refuses every start; the fix is a call in
  `daemon/aviaryd/Credentials` that reads one slot's metadata) and L8 (the run's record does
  not name the sign-in way; put the way id on the `Run started` event).
- The Test button of specification 12.7 and the model list of roadmap decision R4.
- The open points of stage 2 stand: nothing ran in the real app or a VM, and the daemon
  acts at the act mark only if the class header reaches the gateway from the real agent.
- Vault has a path `kv/platform/anthropic` (only its name was listed). A real run under R5
  could use it; no session has read it.

Context plan stage 3 (5 December 2026, after wave 14): built, reviewed, fixed and
committed. Guest protocol 6 (the host accepts 5 and 6), XPC protocol 22, amendment C49. The
state, the choices and what the review left are in `docs/plans/context-plan.md`, "Stage 3
state"; what the owner checks is section 27 of `docs/owner-test-plan.md`. One full gate
(`zsh .build/w6-gate.sh ctx3`): gateway Go tests 0, build 0, AviaryKitTests 238,
AviaryGatewayTests 140, AviaryStorageTests 161, AviaryRunsTests 433, AviaryWorkspaceTests
249, AviaryTelemetryTests 219, AviarydTests 283, AviaryChangesTests 386, AviaryImagesTests
299, AviaryAppCoreTests 795, AviaryDesignSystemTests 61, AviaryCLITests 408, lint 0,
`make test-xcode` 0, `make app` 0. The gate script does not run the guest's Go tests; they
and the Linux vet were run beside it and passed. Nothing of stage 3 ran in a VM, as root or
with the real Claude Code. Every image is Outdated and is rebuilt at the next run start.
`homeFiles` in `ControlMessage.swift` still compares names as Swift strings (host values
only); change it to bytes when that part is touched.

Context plan stage 4 (5 December 2026): built, reviewed, fixed and committed. XPC protocol
23, amendment C50: `auto.provider = local-model` (the model on this Mac orders the
suggestions, with the fallback to the rules), `auto.context = apply` (the daemon sets the
context size of a run at its start, within the limits of section 10 part B), `rankAdvice`
and `undoAdvice`. The state, the rulings A1 to A8 and B1 to B7 and what the review left are
in `docs/plans/context-plan.md`, "Stage 4 state"; what the owner checks is section 28 of
`docs/owner-test-plan.md`. One full gate (`zsh .build/w6-gate.sh adv`): gateway Go tests 0,
build 0, AviaryKitTests 240, AviaryConfigTests 362, AviaryGatewayTests 140,
AviaryStorageTests 161, AviaryRunsTests 444, AviaryWorkspaceTests 249, AviarydTests 315,
AviaryChangesTests 386, AviaryImagesTests 299, AviaryAppCoreTests 806,
AviaryDesignSystemTests 61, AviaryCLITests 416, lint 0, `make test-xcode` 0, `make app` 0.
AviaryTelemetryTests hung in that gate and was run again by itself after the fix below:
229 tests, 16 runs in a row green, 5 of them with 12 busy processes beside it. Nothing of
stage 4 ran in a VM or with the real Claude Code; the model on this Mac was called for real
in ADV-0 and in `LocalModelRankerRealTests` only.

Two defects of older stages were found and fixed with stage 4:

- AviaryConfigTests was missing from the gate script, and `run.agent.hookSet` (stage 3) was
  missing from `SchemaFileTests`. The gate now runs the suite.
- The Telemetry tests waited in `poll` on threads of the shared pool (`GuestEnd.readFrame`,
  `waitForEndOfStream`, `staysOpen`, `readTerminal`). With many tests at once the pool ran
  dry, every wait ran out, and `aTerminalThatFallsBehindIsClosedAloneWithASentence` then
  looped for ever; one gate hung for three hours. These reads are now `async` and run on a
  thread of their own (`onOwnThread` in `FakeGuest.swift`); a caller that has its own thread
  uses the `blocking...` form. The waits are `testWait` (60 s), and the fan-out and relay
  writers stop when their reader has ended. Rule for the next session: never wait for a gate
  without looking at it; a suite that runs longer than two minutes is hung.

The owner tested the preview on 5 December 2026 and gave nine points, then a second look
with seven. All of them are in `docs/plans/premium-plan.md` (phases A to F, rulings G1 to
G12). That plan replaces `docs/plans/design-refresh-plan.md` as the next work; its phase B
is the refresh. The rules for it are in `.claude/rules/project.md`: build every phase without
waiting, usage mark 80%, the owner tests once at the end, the full gate runs once after
phases A to C and once after D to F, chat replies under about 120 words.

State of the premium plan (keep this list current):

- Phase A, faults: done (A1 to A6; amendments C52, C53, C54). The linked sign-in is read at
  run start and again five minutes before its token ends (`RunCredentialRefresh.swift`, the
  frame `set-credential`). Open: A7 (the 403 of remote managed settings, waits for the rule
  `anthropic-account`, B13). Known limits of the reviews: copies of a secret in a request
  string are not wiped (as before); the real Keychain was never read.
- Phase B, the look: done and pushed (stages D1 to D6 and B+2). Amendment C55 records the
  changed spec values. Section 30 of the test plan holds the owner's steps. Nothing of it was
  exercised in the live window.
- Phase B, left out on purpose: the cost mark of a model. No agent definition holds prices,
  the agent's API gives none, and the field would need a new XPC protocol version. The mark
  (`ModelCostMark`, `SessionSettingsText.modelCostFactor`) shows only where prices are given.
- Phase B, known: the map rings a place when a new request appears in the rows it is given;
  with a filter on, only the places still in the rows ring. `ReviewModel` has one busy flag;
  the view keeps its own flags for Apply and Discard. Render images cannot draw a spinner or
  a text field. The Setup window and the credential row cards have no render image.
  `CategoryTint` has no green; Runs uses teal.
- Phase C is done and pushed: C1 (the call `allEvents`, protocol 25, amendment C56), C2
  (Activity page), C3 (Network page for all agents), C4 and C5 (Review as merge requests:
  the list by project, the file tree, "Viewed" marks, "Approve and apply"; the model's apply
  logic did not change), C6 (`aviary activity`, `aviary network`, `aviary review` with no run
  or `--list`). The full gate after phases A to C passed on 5 December 2026 (logs
  `.build/w6-pc-*`). `RunShellsTests.resizeIsKeptForTheNextShellAndChecked` failed once in an
  earlier package run under load (it reads `calls[1]` right after the count is 2) and passed
  in the gate; not fixed.
- For the owner's test of A to C: `scripts/reinstall-preview.sh` (quits the app, clears a left
  service, builds, installs, opens; keeps the data unless `--wipe-data`). The managing session
  did not run it. Test plan sections 29, 30 and 31.
- The owner's order of 5 December (in words, during phase C): after the full gate of phase C
  build an installer and give him one command that removes the app and installs it again, so
  that he tests phases A to C. Then go on with D, E and F. After them one more full gate and
  a new installer for the new version, signed, in the form people download and install on
  their Mac (a package), and again one command that removes the app and opens the installer
  for a test from the start. Signing for others needs a Developer ID: look in Vault first;
  publishing the package anywhere stays a stop-and-ask step.
- Phases D to F: not started.

Next steps, in order:

1. `git status`, `git log -1`, `df -g /`, the weekly usage (mark 80% for the premium plan).
   The per-model window of the strongest model was at 81% on 5 December; builders were
   moved to the next model so that the work does not stop there.
2. Finish phase A, then B and C, then one full gate (`zsh .build/w6-gate.sh <name>`) and new
   render images.
3. Phases D, E and F, then the second full gate.
4. Waves 15 and 16 of `docs/plans/roadmap-after-wave10.md` after the premium plan.

Measured for stage 4: 6 agents, about 579,000 tokens and 52 minutes of agent time, 318 tool
calls; one gate (hung, see above) and the Telemetry fix by the managing session.

Measured for wave 14 with the structure fixes: 12 agents, about 1,080,000 tokens and 74
minutes of agent time, 426 tool calls; one gate of about 6 minutes. The largest task
(the key and the slot of a way) took 85 tool calls; cut such a task in two next time.

### Next steps, in order

1. After the restart: `git status`, `git log -1`, `df -g /`, `uptime`, then `make m1-gate` once to prove the tree still builds (about 15 minutes). The scratchpad of the old session is gone: make the specification text again (`pdftotext -layout docs/agentbox-build-specification-r2.pdf <scratchpad>/spec.txt`) before starting a builder, and write a new builder brief from `docs/plans/builder-rules.md` and "How to run a helper" below.
2. **B1, task 29:** `AVIARY_ALLOW_VM=1 .build/debug/aviary-integration smoke` after `make integration-build`. It downloads the Ubuntu image (588 MB) with the signature check, converts it and boots it with a smoke seed. Two known risks show here: the image may be compressed with zstd, which the pinned qcow2 reader does not decompress (then choose: add a zstd module with an ADR, or convert on the Mac with a tool that exists); and cloud-init must find `user-data` and `meta-data` on a plain ISO 9660 seed without Rock Ridge (if it does not, write the seed with `hdiutil makehybrid` as the smoke scenario does, or add Rock Ridge).
3. **B2, task 30:** read the Claude Code version from `https://downloads.claude.ai/claude-code-releases/latest`, its digest from that version's `manifest.json`, check the manifest's signature against the fingerprint in the plan, set the pins, commit, then run `build-base`. At least 13 GB free.
4. **B3, task 31:** `AVIARY_ALLOW_VM=1 make m1-integration` (about 38 boots, about two hours on a quiet Mac). `tests/fixtures/images/projects/gi1.yaml` holds `PIN-ME` values (a Lua source tarball and an `shfmt` binary with their SHA-256): pin them first. Update the statuses in `docs/traceability.md` after each real run. B4 (task 32, timing under load) is optional.
5. Fix what the real runs show, one fault at a time, each with a test. Then write the M1 section of `docs/owner-test-plan.md`.
6. Spike 2 (the file door; its brief and code exist, it needs the Ubuntu image that B1 downloads), then plan M2 the way M1 was planned (read spec 3.1 to 3.4, 9.1 to 9.4, 9.13, 12.3, 12.8 and 14 in full first), build it, and so on through amendment C2. Spike 3 needs a real credential: Vault first.

### Open points the next session must not lose

- **The load rule of the integration runner.** It refuses to boot when the load average is above the CPU count (8). On 20 November the load was 40 to 110 all day from the owner's own apps, so no boot was possible. If the Mac is still loaded after the restart, change the rule to a recorded warning: boot anyway, and record the timing checks (hello within 10 s, rebuild within 3 minutes) as measured under load and not judged; put them into the owner's test plan to repeat on a quiet Mac. This decision is made but not built.
- The fuzz step of the gate found a real fault on 20 November: the qcow2 reader panics on a header whose table offset is above the largest signed number. The header check now refuses it, images with snapshots are refused, and the reader runs behind a guard that turns a panic into an error. The failing input is kept in `imagebuilder/internal/qcow/testdata/fuzz/`.
- The module cache grew by about 456 MB at D1, not the 35 MB the plan estimated; part of it is second copies of `golang.org/x` modules that are probably unneeded.
- Tests that depended on timing failed under load six times in all and were each fixed at the cause (a race in the test, never a longer timeout). If another fails once, read the test before running it again.
- One commit (`c59e17a`) went out while the gate was red, because the commit was not tied to the gate's result. The session's script then ran the gate first and refused to commit on a red gate, on a long dash or an old product name in a changed file, or when a real-home folder exists. That script lived in the scratchpad and is gone; write it again (gate, scans, then the push of "Things only this section records").
- Builders leave a stray `aviary-guest` binary beside the sources when they cross-build by hand; `.gitignore` now covers those names.
- Known limits recorded in the plan and not to be "fixed" by accident: build VMs get no Rosetta share; the guest protocol number stays 1 until something ships; health reports go to the console only; a Release build refuses to start the image builder and has no build network; `ImageStatus` is a name in both `AviaryImages` and the design system (it will clash when M6 imports both).

### How to run a helper

- One task per helper, started with the Agent tool and a `model`. Prompt: "You are a builder on the Aviary project, repository ..., branch `main`. Build exactly ONE task: Task N of `docs/plans/m0-plan.md`. First read `docs/plans/builder-rules.md` and follow it exactly. The spec text copy is <path>." Then the notes for that task: what exists that it builds on, which files are its own, which other helpers are working and where, and the rulings that apply.
- The specification text is not in the repository. Make it into the session's scratchpad before starting a helper: `pdftotext -layout docs/agentbox-build-specification-r2.pdf <scratchpad>/spec.txt` (8031 lines; the plan's line numbers refer to it). The scratchpad of an earlier session is deleted when that session ends, so a path written in an old brief is dead.
- Helpers on the same package at the same time see each other's half-written files. It worked with the rule "a failure in a file that is not yours is transient, retry", but one owner per file and tasks on one target one after another is safer.
- After each task or group the manager runs `make build && make test && make lint && make schemas` itself, greps for the forbidden names and long dashes, and checks that the two real-home folders still do not exist. A helper's "pass" is not a result.
- Faults a helper would not have found in its own work were found by a second, independent helper twice (the database and model review; the reference model of the fold). Plan one such check per risky piece.

### Things only this section records

- The push: `origin` is the SSH address, but `gitlab.com` is not a known SSH host on this Mac. Push over HTTPS with the token from Vault (`kv/platform/gitlab`, field `token`) passed through `GIT_CONFIG_COUNT` and `http.extraHeader` in the environment, to `https://gitlab.com/koushamad/aviary.git main:main`, then `git update-ref refs/remotes/origin/main`. The token is never written to the repository's configuration and never printed. An unauthenticated `git ls-remote` fails because the project is private; that is not a failed push.
- Commits are authored as `kousha`, with no co-author line and no mention of any tool, whatever a default instruction says.
- The owner asked for Persian in chat in the session of 20 November 2026; files and commits stay English. His global rules now forbid any voice output. Ask him about the language again in a new session.
- The Makefile sends `go build` output to `.build/go/`; a plain `go build ./...` inside a module with one command drops a binary into the source folder.
- `swift build` does not compile asset catalogs; named colours and the render tests run under `make test-xcode`. Off-screen renders (`.build/render/*.png`) draw text fields as a yellow placeholder; no screen has been seen in a real window yet.
- Yams expands aliases while it builds its tree (a 300-byte file took 58 s). The YAML pass scans the text first and refuses anchors, aliases and nesting deeper than 64 levels. Keep that scan in front of any other use of Yams.
- The config store's guard against two saves at once holds inside one store instance only. Two processes on one root are not locked against each other; in M0 the command uses the library directly, so this is a real gap until M2 puts the daemon in front.
- The blob cleanup treats a hash in `image_builds.logBlob` as a reference (spec 13.11 gap). There is no hourly sweep yet.
- Known issues in the test output: 12, all in `YAMLFixtureComparisonTests`, where the old test-only reader (`MeaningFixtureYAML`) is the wrong one. Replacing that reader with the real pass in `MeaningPassTests` and `SchemaPassTests` is a small cleanup not yet done.

### Premium plan: state on 6 December 2026

The phases A to G are built, tested and committed. The signed installer package is in progress.
The owner tests all phases together, once, at the end.

- Phase D is done and pushed (D1 to D6). Not exercised: a real terminal, the signal path.
- Phase E (golden images) is complete, with its independent review and fixes (`b832918`). Owner
  test plan sections 32 and 33.
- Phase F (Codex as a second agent, API key only) is built and committed. Plan:
  `docs/plans/premium-f-plan.md`; amendment C59. Commits: `d7f2d08`, `a0fafc2`, `55af812`,
  `45ca609`, `a5834f7`, `c479423`, `d29db6e`, `97cf400`, `5dff619`. The review
  (`docs/reviews/premium-f-review.md`) found no blockers and two should-fix points; both are
  fixed in `5dff619`. Owner test plan section 34.
- Phase G (graphic faults), G-1 to G-7, is done: `4646b63` (G-1 to G-5), `97cf400` (G-7, one
  run-list row per chain of resumes, amendment C60, XPC protocol 27) and `6ba197c` (G-6).
- The second full gate passed on 6 December 2026 at `6ba197c`: Go gateway with race, guest and
  image builder Go tests, all Swift test targets, lint, the Xcode tests and `make app`. Logs:
  `.build/w6-premium2-*.log`.
- Numbers now: XPC protocol 28, guest protocol 7, storage schema 8, next amendment C62.
- Usage when this was written: 72% of "Weekly, all models" and 87% of "Weekly, Fable". Marks:
  80% and 90%. The week resets on 11 December 2026 at 06:00 UTC.

### Premium plan: the signed package

- The scripts are committed: `scripts/make-package.sh` (`make package-preview`),
  `scripts/reinstall-from-package.sh` and `scripts/notarize-package.sh`. The managing session
  read them and ran `bash -n`; the builder ran `shellcheck`.
- No package exists yet. The app was signed with the Developer ID Application identity and
  passed `codesign --verify --strict --deep`. Then `pkgbuild --sign` waited on a Keychain
  prompt for the Developer ID Installer key, which only the owner can answer. The builder
  stopped there and removed the partial output.
- The owner runs `make package-preview` and allows the key once. Steps are in
  `docs/owner-test-plan.md`, section 35.
- The package installs into `/Applications` (a component package cannot install into
  `~/Applications`), so Installer asks for an administrator password. The app is the Debug
  build of `make app`, without `get-task-allow`.
- Notarization sends the build to Apple, so it is the owner's step. The notary key is in Vault
  at `kv/platform/apple-notary`.

### Premium plan: not exercised

- A real VM for phases E and F.
- A real Codex run (Vault has no OpenAI key).
- A real terminal for the CLI.
- The live app window.
- `pkgbuild`, the package signature check, Gatekeeper, the reinstall script, the notarize
  script and Installer.
- Whether the app registers its daemon correctly when it moves from `~/Applications` to
  `/Applications`.
- Fish completion.
- VoiceOver.

### Premium plan: open doubts

- Several Codex key names, hosts and the model list are guesses until a VM check
  (`docs/agents/codex-facts.md`).
- The Anthropic credential has the same gap that the review's S1 found for OpenAI: a rule
  without a schema in open mode. It was left as it was.
- G-6 saves the closing of a side panel at narrow widths, so the panel does not reopen when the
  window widens.
- The "Other" model form of the Settings tab has no test.
- Two documents still name XPC protocol 26 and need a pass: `docs/v1-amendments.md` (line 1293)
  and `docs/plans/premium-e-plan.md` (line 311). Check each: a statement about the state of
  protocol 26 at phase E may be correct as history.

### Premium plan: next steps

1. The owner builds the package and installs it (`docs/owner-test-plan.md`, section 35).
2. Wait for the owner's test of all phases.

## Interface stage after the owner's first install (6 December 2026)

State: built, full gate passed (tag ui-stage), committed and pushed. The weekly Fable mark of
90% was reached on 6 December; the owner raised it the same day (read as 95%, see
`.claude/rules/project.md`). The reset is on 11 December 2026 06:00 UTC.

What changed:

- The window: the sidebar collapses to icons at a narrow width, one backdrop and one elevation
  scale for every page, minimum width 777 pt (amendment C61, part 2).
- The "Preview build" notice is retired (amendment C61, part 1; review in
  `docs/reviews/preview-banner-review.md`). A notice shows only while an active run has an open
  network. `RunSummary` carries the network mode; XPC protocol 28.
- A closed daemon connection is a quiet state with a retry (12 tries), not a red error. The app
  never takes over the launchd job of another copy.
- The menu bar panel has cards and opens at launch instead of the window. The window opens from
  "Open Aviary", a card, or while setup is not finished.
- Setup has four steps: service, the `aviary` command (writes the shell startup file only after
  the person presses the button), base image with a picker (one choice per agent, the
  recommended one preselected), sign-in.
- Install is the disk image: `scripts/clean-reinstall.sh` (the owner runs it).

Not exercised: the live window, panel and Dock click; opening the window from the panel when
none was opened at launch; a real install from the disk image; a real removal with
`scripts/clean-reinstall.sh`; a real daemon outage; notarization.

Section 35 of `docs/owner-test-plan.md` is the owner's test of this stage, step by step.

Not done: `scripts/make-package.sh` does not use
`scripts/lib/sign-app.sh` yet.

Research for later features (not planned yet): `docs/research/sbx-engine.md` (Docker Sandboxes
as a second engine, live folder, containers in the VM, runs that stay up). The owner asked for
these for the future; `sbx` 0.55.0 is installed with Homebrew and not signed in.

### First test fixes: state on 6 December 2026 (newest; where it differs, this is right)

Plan: `docs/plans/first-test-fixes-plan.md`. Usage mark for it: 85% of "Weekly, all models";
the managing session may take "Weekly, Fable" to about 94%. Reading at this point: 77% and 92%.

- Stages 1 to 3 are built, gated and pushed (HEAD `70b7567`): points 1 to 16, 21 and 22, except
  the second part of point 8. Amendments C62 to C68. XPC protocol 31, guest protocol 7, storage
  schema 9. The full gate `zsh .build/w6-gate.sh gf` passed on `70b7567`.
- The owner has a disk image of `70b7567` (`.build/installer/premium/Aviary-0.0.0-70b7567.dmg`,
  made by `scripts/make-dmg.sh` from the gated build) and tests it by hand with section 36 of
  `docs/owner-test-plan.md`. He runs the removal and the install himself.
- Not built: point 8, live sync of the permission mode (tier 2, guest protocol 8). It waits
  for spike S8 in a VM with a real agent.
- Stage 4 (points 17 to 20, the plan's tasks H, I, J, K; amendments C69 to C72) is next, in
  this order: point 18 and the frame of point 17, the model pick, MCP, Memory. One builder at
  a time, opus at medium effort, a review for each boundary group. The storage migration of K2
  is 0010 (schema 10), since 0009 is taken.
- Small open points of the live apply (all fail safe): a `turnBegan` after `forget` leaves an
  entry in `LiveApplyGate`; when the daemon's typing fails, the gate stays "working" until the
  next turn ends; after a daemon restart a Finish of an interrupted live apply is refused until
  a turn ends; a submitted line that starts no turn keeps Apply off until the next turn ends.
- Older open points: `ControlCheck` does not check the format of `agentRuleIds`
  (`GatewayWire.swift`, fails closed in Go); the token wipe in `SignInCommand.store` may clear
  only a copy; `make-package.sh` does not use `scripts/lib/sign-app.sh`.

### First test fixes: closed on 6 December 2026 (newest; where it differs, this is right)

- All points 1 to 22 of `docs/plans/first-test-fixes-plan.md` are built and pushed. Stage 4:
  point 17 and 18 (C69, C70), point 19 (C71), point 20 (C72), point 8 tier 2 (C73). XPC
  protocol 36, guest protocol 8, storage schema 10.
- The owner tests by hand with sections 36 and 37 of `docs/owner-test-plan.md`. He runs the
  removal and the install himself; the base image must be built again for guest protocol 8.
- Spike S8 was not run: Vault holds no agent sign-in (`kv/platform/anthropic` is listed but
  empty). C73 names the three guesses the live permission mode rests on.
- Not built: the "Defaults" part of the Context page; a check that a copied stdio program
  exists in the image; the coming features (`docs/plans/coming-features-plan.md`).
- Test defects under load, all pass on a rerun: the AviaryCLITests hang (exit 142; candidate
  `RawKeys.stop()` in `cli/aviary/SignInCapture.swift`); CLI tests with "daemon did not
  answer in time"; `aProgramThatForksAllTheTimeLeavesNoMember`
  (`apps/Aviary/Core/Tests/AgentModelCatalogTests.swift:727`, a 400 ms limit); the guest's
  1 s repeat gap for mode reports reads the wall clock.
- Doubts of the builders: MCP header placeholders are minted at start outside the run's
  minter; a large agent state is read synchronously at run end; a Context page note about a
  skipped server can attach to a same-named server of another source; added diff lines on
  the Memory page are close to grey in dark mode; the Context page scope list uses run start
  folders; the managed settings size bound is detected by matching error text.
- Small older points: unused variables in `scripts/clean-reinstall.sh`; the list under
  "First test fixes: state on 6 December 2026" above still holds for the live apply.
- Usage at the close: about 81% of "Weekly, all models", 95% of "Weekly, Fable"; reset on
  11 December 2026 06:00 UTC. Next work waits for the owner's test.

Release 0.2.0 (12 December 2026): tag `v0.2.0`, signed, notarized and stapled `Aviary-0.2.0.dmg` (110611483 bytes, SHA-256 06045a25705d80465df42cf32a1368898562c0714ea250e61bd5953dba89be64). Groups K, S and H go in the next version (0.3.0, set in `project.yml`).

Release 0.2.1 (14 December 2026): a patch on 0.2.0 with only the ChatGPT model check of
b53c44b (amendment C88). Commit a7b5d32 is on no branch; tag `v0.2.1` holds it. Signed,
notarized and stapled `Aviary-0.2.1.dmg` (110630256 bytes, SHA-256
2e6d2f42cfb6490e2708fb3e1ec16d037ad5f50d5c9e24c7411f9eb752d693eb); its file list matches
0.2.0. Checked: gateway `go test -race` and vet, the Swift tests that load the ChatGPT rules,
and the `f5-codex-chatgpt` scenario in a VM. Go: the Homebrew `go` binary is broken, so Go
1.27.1 was rebuilt from Homebrew's own source into `.build/go1.27.1` (pass
`GO=$PWD/.build/go1.27.1/bin/go`). Under the cached Go 1.26.0 the wire test
`TestStrictDecoderUnknownFieldAllocatesLittle` fails. A release build must start from an
empty `.build/xcode`, because an incremental build kept a stale `av-registry` in the app.


## State on 15 December 2026: group W stopped at the 70% usage mark

Plan: `docs/plans/shared-folder-plan.md` (Direct mount, spec 9.12, plus read-only protected
paths and the request panel). Ledger: `~/.claude/ledgers/aviary/w.md`. Owner's working method:
`.claude/rules/project.md` (Sonnet builders in batches, reviews per batch and phase, Haiku for
tests and reading). Group H is dropped. Order after W: S, then G (agent browser), then M.

Done and pushed: W1 (d6059c5), W7 panel and notification (a783e59), W3 guest (d7cc532),
W8 guide (21f6f4d), W2 daemon (a2d23c6, fixes 4cf68d1), W6 app confirmation (419850a), W5 CLI
(d2cca68), W4 path request and W9 snapshot and run-end list (bd4cadc), W10 scenario (aa39a15),
guest mount order fix (5d42603).

Scenario `w-direct` (third run, `.build/w10-run3.log`): 15 of 21 checks pass. Failing:
- `commit-seen-on-mac`: `git log` on the Mac exits 128 after the VM's commit. Not looked at.
- `path-request-raised`: `aviary-request path .vscode/tasks.json` does not show in
  `aviary access list`; `granted-path-writable`, `granted-path-on-mac` and
  `run-end-list-flags-tasks-json` fail only because of it. Not looked at.
- `no-mac-home-in-vm`: the check is wrong. A Direct (and isolated) run mounts the project at
  its own path, so `/Users/<user>` exists in the guest. Change the check to: the home folder
  holds only the path to the project.

Independent review: `docs/reviews/w-direct-review.md`, 3 blockers (APFS case aliases such as
`.git/CONFIG` bypass the binds; git paths not protected: commondir, modules, worktrees, a `.git`
file; protected paths missing at start can be created with no warning), 8 should-fix, 9 notes.
Open question to the owner: (A) a FUSE guard in the guest (go-fuse module download, about five
tasks) or (B) cheap fixes and a confirmation text saying Direct mount does not hold against a
hostile agent. Also open: whether to raise the 70% usage mark.

Other open points: the CLI shows the secret-file count only at run end (spec wants it at
start); `ChangeServiceTests.tenThousandFilesFirstDiffWithinASecondAndApplyCompletes` has a
1-second wall-clock limit (a defect by the project rules); no `storage.workspaceRetentionDays`
sweep exists for any run. Go: Homebrew's go is broken; use
`GO=$PWD/.build/go1.27.1/bin/go GOTOOLCHAIN=local` (rebuilt from Homebrew's source). Free disk
was 17 GB; old installers below 0.2.0 were deleted.

Release 0.3.0 (15 December 2026): tag `v0.3.0`, signed, notarized and stapled `Aviary-0.3.0.dmg`
(119389890 bytes, SHA-256 753b3961d2e5d4120ce1b33875de9e7f66c03d04f8b0909d757fd69c5d62cf4f).
Holds group N (New Run), group K (containers and the image cache), group W (Direct mount, the
request panel, amendments C90 and C91) and the ChatGPT checks of 0.2.1. Checked before it: the
full gate (all Swift, Go and Xcode tests and lint) and the VM scenarios `w-direct` (23 checks),
`k-containers` and `f5-codex-chatgpt`. Not seen in the running app: the request panel, the
notification and the Direct confirmation (render images only). Group H is dropped. Next: S,
then G (agent browser), then M. Open from W: the FUSE guard of way A (C90), the live FSEvents
record of 9.12, a retention sweep for run folders. `project.yml` holds 0.4.0.

## Group D added (15 December 2026)

The owner chose to run Claude Desktop's Code sessions inside an Aviary run over SSH, in place of
a macOS VM. Full plan: `docs/plans/desktop-ssh-plan.md`; research:
`docs/research/claude-desktop-ssh.md`; order: `docs/plans/remaining-tasks.md`, row 8.
Nothing is built. First step: spike SD-1, which needs the owner at Claude Desktop with his own
account. Usage mark for group D: 85% of "Weekly, all models" (78% on 15 December 2026).


## Group D state (18 December 2026, evening)

Built, reviewed, pushed: D1 to D9, the Opus review (`docs/reviews/d-desktop-review.md`) and its
fixes, three faults found in the VM (nologin wait, guest exec Wait hang, relay half-close), C92,
owner test plan 61. Scenario `d-desktop-ssh` passed 14 of 14 in a VM (run 4).
Open at this point:
- Uncommitted, in builders' hands: the app/daemon fixes of the check (skipped folders in the
  app, Settings text, closeWrite on wrappers; logs `.build/fx2-*.log`) and seven new scenario
  checks D9-15 to D9-21 (built, not yet run). Verify lint yourself (builders' lint claims were
  wrong three times), commit, run `d-desktop-ssh` again.
- Then, in the owner's order: build and install the new version on his Mac, report in Farsi,
  run the full suite while he tests, wait for his verdict and the tests.
- Flaky tests to fix at the end of the phase: Go `run` TestModeReportsSendOnlyChangesOfKnownValues,
  Swift PortRelayTests closeLeavesNothingAndOpenListensAgain, DirectLiveRecordTests
  theRealStreamSeesAFileMade (ledger `~/.claude/ledgers/aviary/d.md`).
- Known limit kept: a cut-short protect pass is logged only in the guest.
- Disk: 18 GB free; `make-dmg` needs 40 GB (ADR 0007), so the installer step needs space.
- Update (18 December 2026, late): the check fixes and D9-15 to D9-21 are committed (0c1efcd,
  c55cf46). The owner chose plan section 9.4: roots read-only, the chosen folder writable after
  Allow in the panel. G1 (guest) is with a Sonnet builder; then G2 (host: answers, `desktop.json`
  `writable`, panel text, Settings) and G3 (scenario), then the scenario run, install, report,
  full suite. `Package.resolved` has a SwiftTerm pin from another session: not ours, left alone.
- Update (18 December 2026, night): plan 9.4 built (G1 9d38819, G2 0759201, G3 ea9b5c2) plus
  fixes found in the VM: SSH port takes up to 8 connections (3bfc87e), private mounts and a
  read-only guard (b9f20da, f2c64b2), scenario check fixes. `d-desktop-ssh` passed 27 of 27
  (run 9). Next: the signed release 0.4.0 and its install need 40 GB free (ADR 0007); 16 GB free,
  our caches hold about 13 GB (.build 7 GB, scenario cache 3.2 GB, DerivedData 2.7 GB), so the
  owner must free space. Then the report, the full suite while he tests, the flaky tests.


## Agent browser: ready to build (19 December 2026)

The owner approved the agent browser in words on 19 December 2026 and asked for it to be built
next, from a cleared session that he starts with "continue". Plan:
`docs/plans/agent-browser-plan.md`. Tasks, rulings and runbook:
`docs/plans/agent-browser-tasks.md` (start at its section 0). Ledger:
`~/.claude/ledgers/aviary/g.md`. Mockup: `docs/mockups/aviary-app.html`.

- Order: spikes SG-1 and SG-2, then BR1 to BR12 in the waves of section 3, then the review,
  install, report in Farsi, full gate. Group S and the release 0.4.0 wait; the release still
  needs 40 GB free (ADR 0007).
- Owner's decisions of 19 December 2026, all in the plan: one Chromium per run over CDP,
  shown by screencast, many tabs; no sound; nothing added inside pages; one "Protected" toggle
  in the toolbar; cookie values and typed passwords never enter the VM (placeholders and
  same-shape fakes, real values in Keychain and an encrypted file on the Mac); pages served
  from the VM get an orange frame; downloads stay in the VM, with "Move to project folder";
  the person decides how long sign-ins stay and which runs share them; phishing and hostile
  sites are out of scope.
- Usage mark: 70% of "Weekly, all models" (no other mark named for this work).
- Free disk on 19 December 2026: 23 GB.
