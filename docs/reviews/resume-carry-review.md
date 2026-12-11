# Review: resume of a run with undecided Changes (carry)

Scope: the uncommitted carry code (migration 11, `CarryStore`, `CarriedWorkspace`,
`ChangeServiceCarry`, the resume path in `RunCoordinator`, `RunParts`, `LiveRunParts`, the
Review model and window). Read against C30, C32 and H36. Read only; no tests were run.

Result: 1 blocker, 5 should-fix, 4 nits.

## Blocker

### B1. Deleting the old run while the new run's workspace is built gives a truncated working copy

- Where: `daemon/aviaryd/Changes/Service/ChangeServiceCarry.swift:14-25` (the claim is
  released when `carry` returns), `daemon/aviaryd/Runs/RunCoordinator.swift:2352-2357`
  (the build runs after that), `daemon/aviaryd/Workspace/CarriedWorkspace.swift:50-58`,
  `daemon/aviaryd/Changes/Service/ChangeServiceDelete.swift:14-58` (no check for a carry).
- Scenario: the person resumes run S, then deletes S from the list while the new run T is
  still starting (a natural tidy-up; a large project takes seconds to minutes to copy).
  `deleteRun` gets the root claim at once, because `carry` already gave it back, and removes
  `runs/S/`. The walks in `buildCarried` hold folder descriptors and skip entries that are
  gone (`CloneWalk.entry`: ENOENT returns quietly). If `checkpoints/1` goes after `baseline`
  was copied, T starts with a nearly empty working copy and a full base. T's change set then
  lists most of the project as deleted, as appliable rows. "Apply all" deletes the person's
  files. No error is raised anywhere.
- Fix: keep S protected for the whole build. Either hold the root claim from `carry` until
  `buildCarriedWorkspace` returns (one call that carries and builds under the claim), or
  make `deleteRun` and `cleanUp` refuse a run whose `carriedInto` names a run that is still
  Queued or Starting. Add a test: delete of the source between `carry` and the build is
  refused, or the build fails and the carry is released.

## Should-fix

### S1. Deleting a run in a chain releases the first run while a later run still holds its changes

- Where: `daemon/aviaryd/Storage/Schema/Migration0011.swift:27-31`,
  `daemon/aviaryd/Storage/CarryStore.swift:39-46`.
- Scenario: S is carried into T1; T1 ends with pending Changes and is resumed as T2 (T1 is
  now `carried` into T2). The person deletes T1. The trigger sets S back to `pending` and
  clears its link, but T2 still holds every one of S's changes. Both S and T2 now show the
  same changes as open. The same happens when T1 applied some carried rows and is then
  deleted: S shows them as pending again. The apply planner's Y == A and conflict verdicts
  stop a second write, so this is wrong state, not a double write, but the person is asked
  to decide the same change twice.
- Fix: in the trigger and `releaseCarried`, when the deleted run is itself carried
  (`OLD.carriedInto IS NOT NULL`), point S at `OLD.carriedInto` instead of releasing it.
  Decide and record (amendment) what deleting a target with applied rows means: keep S
  carried, or release it. Add tests for both.

### S2. A narrower exclusion list in the new run turns a hidden secret into an appliable delete

- Where: `daemon/aviaryd/Workspace/CarriedWorkspace.swift:50-60`.
- Scenario: S ran with `run.security.exclude: [config/secrets.yml]`, so the file was removed
  from S's working copy and is missing from `checkpoints/1`, but it is in S's base. Before
  the resume the person drops that pattern. T's base has the file, T's working copy does
  not, and T's exclusions no longer name it, so T's change set lists `config/secrets.yml`
  as a plain deletion. Applying it deletes the person's file. The same applies to any
  pattern removed between the two runs.
- Fix: after the moves, copy back from the source base every path that S's own exclusions
  removed (S's frozen `exclude` list, plus the built-in list), then apply T's exclusions.
  Or refuse the carry when T's exclusion list is not a superset of S's. Add a test.

### S3. The carried set still counts as open on the Review page

- Where: `apps/Aviary/Features/Review/ReviewPage.swift:101`,
  `apps/Aviary/Core/Sources/ReviewListModel.swift:32,103,171,192,248`.
- Scenario: the list and the "Runs waiting" and "Files waiting" tiles read the change set's
  own state, which stays `pending` or `partial` after a carry. S is shown as "Open", sorted
  first, and counted next to T, so the same files are counted twice. Opening it shows the
  carried banner, but the list invites a decision that is refused.
- Fix: send `carriedInto` (or the run's `changeStatus`) in the list item and treat a carried
  set as not open; word it as "Carried". Check the CLI change list for the same.

### S4. No test for H36, migration 11 on an old database, or restart recovery

- Where: `daemon/aviaryd/Runs/LiveRunParts.swift:316-335` has no test (the fake in
  `RunFakes.swift:790` replaces it). No test runs migration 11 on a version 10 database
  with rows. No test covers `recoverOne` settling a carry (`RunCoordinator.swift:1190`).
- Fix: add (a) a live-workspace test where the source's `project-root.json` names another
  folder and the resume is refused with `shareRefused`, and one where the file is damaged;
  (b) a migration test that opens a v10 database with runs and change sets, migrates, and
  checks `carriedInto` is NULL and statuses unchanged; (c) a recovery test: a Starting run
  that carried and has no change set gives S its status back.

### S5. The change to C30 has no amendment

- Where: `docs/v1-amendments.md` (C30), `RunCoordinator.swift:2414-2425`.
- Scenario: before this change a run with undecided Changes could not be resumed; now it can,
  schema 11 adds `carriedInto` and a new run status `carried`, and Undo of an apply that S
  made before the carry is no longer offered (`ChangeServiceWrites.swift:113` refuses it,
  and T's base already holds those files). The project rules say a change to a decision is
  an amendment with its reason.
- Fix: add an amendment that states the carry, the new status, the lost Undo of earlier
  applies, what deleting T does (see S1), and schema 11.

## Nits

### N1. A non-UTF-8 file name stops the resume

`CarriedWorkspace.swift:111-117`: a decided row whose path is stored as `/base64:...`
(`DiffPath.storedKey`) fails the path check, so the whole build fails and the carry is
released. The agent can cause this by making such a file. Decode with
`DiffPath.bytes(ofStored:)` and work on bytes, or refuse in `carryProblem` with a clear
reason before a run exists.

### N2. The "incomplete" warning is lost

When S's change set is incomplete (H4), T's set is built from the same files but is not
marked incomplete, so "The agent's last writes may be missing" no longer shows. Pass the
flag on to T's summary.

### N3. A busy project makes the resume fail instead of wait

`ChangeServiceCarry.swift:17` uses `claimAfterCleanup`, which throws at once when an apply,
Undo or discard holds the root. The new run then fails at start with the apply message.
Wait for the claim, or word the failure for a resume.

### N4. A pre-H36 source is not really checked

`LiveRunParts.swift:319-335`: with no `project-root.json` the comment says the project's
record is the check, but H35 refreshes that record at every start, so a replaced folder
passes and T records the new folder as its identity. The per-file apply checks still
protect the project. Note it, or refuse the carry for a source without the file.

## What is covered well

- Apply, Undo, resume of an interrupted apply and discard all call `refuseCarried` after the
  root claim (`ChangeServiceWrites.swift:56,113,171,245`); the app turns off Apply, Undo and
  Discard for a carried set.
- A second resume of the same run is refused in one write transaction
  (`CarryStore.swift:16-30`), and the losing run releases nothing.
- `mirror` follows no link on either side, refuses `..`, `.`, empty parts and absolute
  paths, and the excluded files and `.git` hooks are cleaned after the moves.
- A failed build, a run that ends without a change set, and a deleted target give S its
  status back (`pending` or `partial`, from its own rows).
- C32 clean-up does not touch a carried source, because its set has no `decidedAt`.
- Whole-row run saves are not used, so `changeStatus` and `carriedInto` cannot be
  overwritten by a stale record.

## Fixed (11 December 2026)

- B1: `carry` marks the source as being built from until `carryBuilt` or `releaseCarry`;
  `deleteRun` refuses it meanwhile, under the same root claim. Test with a delete and a resume
  run at once: never both succeed.
- S1: the delete hands the sources on to the run it was carried into (`handOverCarried`, in
  the delete's transaction, which replaces the trigger). A resumed run that applied a change
  keeps its source carried. Tests: a chain of three, and a resumed run that applied.
- S2: the files the source's own exclusions hid come back from the base, then the new run's
  exclusions apply (`Exclusions.list`, `WorkspaceCarry.sourceExclude`).
- S3: the Review page and `aviary review --list` show a carried set as "Carried", not open.
- S4 (b) only: a test of migration 11 on a version 10 database. Not done: (a) the live H36 test
  and (c) the restart recovery test.
- Nits not done: N1 to N4.

## Fixed (12 December 2026)

- S4 (a) and (c): `LiveCarriedWorkspaceTests` (moved folder, damaged identity file, matching
  folder) and two recovery tests in `RunResumeCarryTests`.
- N1: a source with a changed file whose name is not valid text is refused before a run exists.
- N2: the incomplete warning follows the carry.
- N3: a busy project gives its own message for a resume.
- N4: not changed in code; recorded below.

N4 (recorded): a source run with no `project-root.json` is checked only against the project's
record, which is refreshed at each start (H35), so a replaced folder passes. The per-file apply
checks still protect the project.

