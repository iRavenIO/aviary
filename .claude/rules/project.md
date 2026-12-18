# Aviary project rules

Rules for every session in this repository. The state of the work is in `docs/HANDOVER.md`
(read its section 14 first).

## Standing go-ahead (owner, 20 November 2026)

The owner asked the managing session to carry the project forward by itself, step by step, to an
acceptable finished state, and not to wait for him. He is away and will test at the end.

- Plan and build each milestone without asking. Decide open points yourself, from the
  specification, the amendments, the ADRs and the project's goals. Record each decision where it
  belongs (plan rulings, an amendment, an ADR).
- Covered without asking: local file changes, commits and pushes to the private GitLab project,
  the downloads a plan's approval point names, and booting local VMs on this Mac.
- Report after every step in text. Do not wait for an answer.
- Manage the Mac's resources. Check free disk before every download, build and VM boot. Keep to
  the thresholds of ADR 0007. Delete caches and build output you made once a step no longer
  needs them. Leave no process running after a step.
- Keep one test plan for the owner up to date: `docs/owner-test-plan.md`. It lists what he
  should test by hand, step by step, with the expected result, and what was not verified.

- Usage limit (owner, 2 December 2026; raised 3 December 2026): check the plan's "Weekly, all
  models" usage before each wave and before starting any agent. The mark is 98% for M5 wave 2
  and the parts that were left for after the reset (`docs/plans/m5-plan.md`, section 3c);
  for all other work it is 70%. At the mark stop: start no new work, close what is open (run
  the checks, commit and push only finished and checked work), report, and go on after the
  weekly reset.
  Exception (owner, 3 December 2026): the trace page (plan `docs/plans/m5-plan.md`, section
  3b) and the raven icon go on past 70%, built by smaller models. The owner asked for them
  and for the work to go on after he was told that wave 2 waits for the reset; the managing
  session read that as his go-ahead.
  Exception (owner, 3 December 2026): wave 1 of the live trace (`docs/plans/m5-plan.md`) goes
  on past 70%, built by smaller models. The owner asked for the trace after he was told the
  mark was reached; the managing session read that as his go-ahead.
  Exception (owner, 3 December 2026): wave 3 of M5 (`docs/plans/m5-plan.md`, section 3e) goes
  on up to the 98% mark, built by smaller models. The owner asked for it after he was told the
  usage was 76%; the managing session read that as his go-ahead.
  Exception (owner, 3 December 2026): wave 4 of M5 (`docs/plans/m5-plan.md`, section 3f) goes
  on up to the 98% mark, built by smaller models. The owner asked for it after his real run
  of wave 3, when the usage was 78%; the managing session read that as his go-ahead.
  Exception (owner, 3 December 2026): wave 5 of M5 (`docs/plans/m5-plan.md`, section 3g) goes
  on to the end, split into small tasks for smaller models. The owner said so in words, with
  the usage in front of him, and wants it finished before the weekly limit is reached.
  Exception (owner, 3 December 2026): wave 6 of M5 (`docs/plans/m5-wave6-plan.md`) goes on
  past the mark. The owner asked for it in words: a stronger model writes the plan and
  reviews, smaller models build, and the managing session spends as little as it can and
  reviews the result itself after the weekly reset.
  Builders (owner, 3 December 2026): from W6-APP-9 on, builder agents use the stronger model at
  medium effort, not a smaller model.
  Exception (owner, 2 December 2026): the first wave of M6 part b (`docs/plans/m6b-plan.md`) and
  the install of the preview on his Mac go on past 70%, built by smaller models.

## Usage mark for the premium plan (owner, 5 December 2026)

The owner asked in words for every phase of `docs/plans/premium-plan.md` (A to F) to be built,
up to 80% of "Weekly, all models" at most. For that plan the mark is 80%, not 70%. At 80%
stop as the usage rule above says and write the state in `docs/HANDOVER.md`.

Second mark (owner, 5 December 2026): do not use more than 90% of "Weekly, Fable" and not more
than 80% of "Weekly, all models". Check both before each wave and before starting any agent.
At either mark stop as the usage rule above says.

Fable mark raised (owner, 6 December 2026): the owner was told that "Weekly, Fable" had reached
90% and answered "Raise the mark". He named no number; the managing session reads it as 95%
until he names one. "Weekly, all models" stays at 80%.

First test fixes (owner, 6 December 2026): the owner asked in words for every point of
`docs/plans/first-test-fixes-plan.md` (1 to 21) to be built now, by the stronger model
(Opus). For that plan the mark is 85% of "Weekly, all models". The managing session may
spend 1 to 3 points of "Weekly, Fable" on it, so its turns stay few and each builder takes
a group of tasks. The coming features (`docs/plans/coming-features-plan.md`) are not part
of this.

Point 8 (owner, 6 December 2026): the owner was told that "Weekly, Fable" was at 93% and that
the live permission sync (point 8, tier 2) was left. He asked in words for it to be done to
the end. The managing session reads that as leave to pass the Fable mark for point 8 and for
closing the plan (gate, installer, test plan, handover). The 85% mark of "Weekly, all models"
stays.

Session panel (owner, 6 December 2026): the owner was told that "Weekly, all models" was at 83%
and "Weekly, Fable" at 96%, and asked in words for the session panel work to be built now (one
token bar with turn colours and cost, Auto effort, the model beside the effort, the subagents
list), with the use kept low. The managing session builds it itself, in small steps.

Phase G (owner, 5 December 2026): after phase F, one phase that looks for graphic faults and
fixes them (`docs/plans/premium-plan.md`, phase G). The second full gate and the signed
package come after it.

The owner tests the premium plan once, at the end, all phases together. Do not ask him to
test between phases. Run the full gate once after phase A to C and once after D to F, not per
phase; package tests after each task stay. Keep chat replies to him under about 120 words.

## Standing go-ahead for the context plan (owner, 5 December 2026)

The owner answered `docs/plans/context-plan.md` (its section 10 holds his answers) and asked
for all of it, stage 1 to stage 4, without waiting for him between stages or tasks.

- Granted: P1, P2, P3 for reading only, P4 (the advisor may read the task text typed on the
  host), the `advisor` event in the trace contract, and the `apply` level with the limits of
  section 10, part B. Write each amendment in `docs/v1-amendments.md` and go on.
- A stage that depends on wave 13 or 14: do those waves in roadmap order, then the stage.
- A guessed fact (CTX-0, ADV-0): check it in a VM or the SDK, record it in the plan, adapt.
- An open design choice: pick what fits R1 to R5 and section 10, write one line on why.
- The local model not available on this Mac: build the provider behind the availability
  check, test the fallback to rules, say what was not exercised.
- Commit and push each finished, tested task. No tag unless the roadmap calls for one.
- Stop only for what the list below names and for the usage mark. At the usage mark write the
  state in `docs/HANDOVER.md` so the next session resumes without the owner.
- Report at the end of each stage: what changed, what was and was not exercised, what is left.
- A wall-clock limit in a test is a defect: raise it or make the test independent of load.

Still stop and ask, even under this go-ahead:

- Anything destructive, irreversible or outward-facing: making the project public, a licence,
  publishing a release, deleting data outside this repository and its own caches.
- Real credentials. Spike 3 and anything else that needs a real account or key: look in Vault
  first; if it is not there, leave the step, record it in the test plan and go on.
- `sudo`, system settings, and any change to the Mac's network that the repository has not
  already documented and tested.

## Cost, time and code quality (owner, 5 December 2026)

The managing session is responsible for token use, run time and code quality. It decides these
itself and does not ask the owner.

- Cut tasks small: one package, about five files, a target of 80 tool calls. Do not stop a
  builder that passes the target; cut the next task smaller.
- A brief names the files, functions and lines, so the builder does not search for them.
- One review at the end of a stage, of the sensitive files and functions only. A very
  sensitive task gets a detailed brief and a review of its sensitive part.
- After a task run the tests of its package. Run the full gate once, at the end of a stage.
  Mutation checks only for boundary conditions.
- Builders: the stronger model at medium effort for code; a smaller model for text only
  (help text, fixtures, documents). This replaces the builder line of 3 December for text.
- Keep the structure cheap to change: when one change must touch many areas, fix the cause.
- State the time and tokens of a stage in its report.
- No silent hangs (owner, 11 December 2026): every build and test, by the managing session or a
  builder, runs under `scripts/timed.sh` with the limits of `docs/plans/builder-rules.md`. A
  background wait that can pass 15 minutes gets a check of its progress every 10 minutes.
- One test run (owner, 11 December 2026): the builder's timed run is the run. The managing
  session checks its log (status line, counts, failures) instead of running the tests again,
  and runs a test itself only when the log is missing or unclear. The full gate stays.
- Small reads and edits (owner, 11 December 2026): the managing session hands reading logs and
  long files, and mechanical edits, to an agent on the smallest model (Haiku), which answers in
  a few lines. Security-relevant code and reviews stay with the stronger model.

## Versions and releases (owner, 7 December 2026)

- Versions follow Preen: `N.N.N`, tag `vN.N.N`, build number the commit count in eight digits
  (`Makefile`, `VERSION` and `BUILD_NUMBER`). `project.yml` holds the next release's number;
  raise it after each release.
- Every released build is signed with the Developer ID and notarized by Apple, with no
  exception. Make it with `make release` (`scripts/release.sh`) at a pushed `vN.N.N` tag. The
  owner gave a standing go-ahead to send release builds to Apple's notary service.
- Hand the image to the iRaven session with a prompt that gives its path, size and SHA-256.

## Fixed rules

- Use the Aviary names everywhere (ADR 0001), never `agentbox` or `ab-`.
- Do not reopen a decision of the specification silently. A change to it is an amendment in
  `docs/v1-amendments.md` with its reason.
- No test and no trial run may read or change the real `~/.aviary` or
  `~/Library/Application Support/Aviary`.
- Builders follow `docs/plans/builder-rules.md`. One owner per file. The managing session runs
  the checks itself after every task or group and never reports a builder's claim as a result.
  It follows the "For the managing session" section of that file: agents, briefs, ledger, gates.
- Anything subtle or security-relevant gets an independent review before its commit.

Panel ladders (owner, 6 December 2026): the owner was told that "Weekly, all models" was at 83%
and "Weekly, Fable" at 97%, and answered "Yes, build now" for three changes to the session
panel: the model as a ladder by price in place of the menu, the context size as a ladder, and
the effort a turn really used shown under Auto. The managing session builds them itself,
keeping the use low.

Screenshots before an installer (owner, 6 December 2026): before building an installer, run
the app, open every changed screen and show the owner screenshots of it. A change is done only
when it has been seen working in the running app. The open requests are in
`docs/plans/owner-requests-2026-12-06.md`.

Past the marks (owner, 6 December 2026): the owner was told the usage ("Weekly, all models"
84%, "Weekly, Fable" 97%) and answered "No, go on" and "manage the tokens yourself". The
managing session goes on with his open requests of that day without waiting for the reset,
builds them itself in small steps, and keeps the use low.

Proof before an installer (owner, 6 December 2026): plan the requested work, build it, prove
it with pictures, then tell the owner to check. Build the installer only after his OK.

Logging plan (owner, 8 December 2026): the owner was told that "Weekly, all models" was at 91%
and "Weekly, Fable" at 100%, and answered "Build it all now" for the logging plan
(`docs/plans/logging-plan.md`). The managing session builds it itself, keeping the use low.

Next version plan (owner, 11 December 2026): the owner was shown `docs/plans/next-version-plan.md`
with the usage at 2% and answered "Yes, T to F". The managing session builds stages T to F
without stopping between stages, with builder agents as the plan's section 0.1 says. The
usage mark is 70% of "Weekly, all models". The decisions of the plan's section 2 stand as
written. Stage G gets its own plan and approval.
Stage H (owner, 11 December 2026; dropped by the owner on 15 December 2026, see
`docs/plans/remaining-tasks.md` section 7): the owner asked for a herdr view of a run (right sidebar,
Timeline and Network tabs) and answered "after F". It is part of the go-ahead above; the
managing session chose herdr-app with a mod, and the brew install of herdr-app at spike SH-1.
Stage R (owner, 11 December 2026): the person and the agent must be able to install software in
the run's VM, asking for root the same way as for the network. The managing session added
stage R (`docs/plans/next-version-plan.md`, section 10c) and builds it after F, before H.
Stage K (owner, 11 December 2026): containers in each run's VM (Podman with `docker` and
Compose), a Containers tab with logs, and pulled images kept on the Mac in a shared cache. Added
as stage K (`docs/plans/next-version-plan.md`, section 10e), built next, before S and H.
Stage S (owner, 11 December 2026): the agent may use the person's SSH key (for example Git over
SSH), and each use asks the person in the access dialog. The key never enters the VM. Added as
stage S (`docs/plans/next-version-plan.md`, section 10d), built after R, before H.
Group W and S (owner, 15 December 2026): the owner approved `docs/plans/shared-folder-plan.md`
in words ("hamaro plan kon va anjam bede ssh ro ham anjam bede bades"): build the shared
project folder (W) and its request panel, then group S. The usage mark of 70% stands.

Working method (owner, 15 December 2026): the agent browser (stage G) is approved and comes
after W and S. For W (from W4 on), S and G:
- The managing session writes the tasks and gives them to a Sonnet builder, a few at a time,
  and reviews each batch itself.
- At the end of each phase the managing session reviews the whole phase once and sends the
  faults back to the same Sonnet agent (SendMessage) to fix, then goes to the next phase.
- After the last phase: run every test, then check all of it once more itself.
- Running tests and reading files or logs go to Haiku. A command the managing session needs
  writes its output to a file; a tool (grep, a script) or Haiku reads the file and reports.

Release after W (owner, 15 December 2026): told that the usage was 69% and that finishing W
needs the mark raised, the owner answered "Ok tamomesh kon ye versin amade kon": finish W,
make a signed release with a reinstall command and an iRaven prompt, commit and push all of
it. The managing session reads that as leave to pass 70% for W and this release only, and
chose way B of the Direct mount review (cheap fixes and an honest confirmation text; the FUSE
guard is left for a later version).

Group D (owner, 15 December 2026): told that the usage had passed 70% and that the spike needs
his real Claude account in Claude Desktop, the owner chose the SSH route for Claude Desktop
("Ok khobe man movafegham ssh khobe"). The managing session reads that as leave to plan group D
(`docs/plans/remaining-tasks.md`, section 7c) and run spike SD-1 past 70%, up to 85% of
"Weekly, all models". The building of D1 to D6 waits for the spike's result.

Working method, all work (owner, 18 December 2026). This replaces the working method of
15 December for all work from now on:
- The managing session (Opus) designs and orchestrates. It cuts a feature into small tasks and
  gives them to a Sonnet builder one by one.
- When every task of a feature is done, an Opus reviewer reviews the whole feature (all its
  tasks) once and returns the faults to the managing session.
- The managing session sends the faults to the same Sonnet builder to fix.
- Then Opus checks only that those faults are fixed and that the fixes added no new fault. It
  does not review the feature again.
- Reading files and logs: every session and every subagent, of any model, uses Haiku. The
  managing session starts a Haiku agent; a subagent, which cannot start agents, runs
  `scripts/haiku.sh <answer-file> "<question naming the files>"`. A builder still reads the
  exact lines it edits (the Edit tool needs them), and nothing more.
- Every command, by any session or subagent, writes its output to a file (under
  `scripts/timed.sh` for builds and tests). Haiku (or grep) reads the file and reports only
  what is needed.
- Nothing stuck: the managing session watches every subagent and every long command (a progress
  check at least every 10 minutes, as "No silent hangs" says). A builder or a command that
  makes no progress is stopped, the cause found, and the step started again.
- Reports to the owner are in Farsi, after each phase.
- End of a phase, in this order: compile, build and install the new version on the Mac, report
  to the owner, then run the full test suite. The full suite runs only at the end of a phase;
  a task runs only its package's tests.
- While the owner tests the feature by hand, the full suite runs. The managing session waits
  for both: his approval or rejection of the phase, and every test passing.
- A failed test is run again alone. If it fails again, it is a real fault: fix it. If it
  passes, it is flaky: find the cause with Haiku, fix the test or replace it, then run that test
  again until it passes. The full suite is long, so it is not run again for this; a test that
  fails in a later phase's full run goes through the same steps.

