# Stage C review: access requests

Independent security review of the uncommitted stage C code (next version plan, section 7,
rules R-C1 to R-C7). Read only; no file but this one was changed.

Result: no blocker, 3 should-fix, 6 nits.

Checked and found sound:

- R-C6: `AccessRule.rule` (AccessAnswers.swift:46-77) gives exactly the host, port 443 or the
  port seen, no path, method, credential or schema, and checks the result again. A wildcard can't
  reach it: both sources refuse `*`, and the charset check allows only `a-z0-9.-`. The gateway's
  exact rule matches only that name (gateway/internal/policy/host.go:169).
- R-C3: `mac.aviary.internal` and names below it are refused (AccessRequests.swift:202). Every
  name the allow checks refuse (addresses, `localhost`, non-ASCII) is refused through the probe in
  `AccessRule.facts`. The deny list is read as the gateway reads it.
- Cross-run: the book is keyed by run, ids are made by the daemon (never the guest's),
  `apply` checks `run.id == request.runId`. The guest's id only addresses the answer.
- Input bounds: socket line 2048 bytes, 5 s read wait, 4 connections, frame checks on both
  sides (C1 controls refused), reason cleaned again on the host, 32 in flight per run in the
  coordinator, 20 open and 30 per minute in the book.
- Waits end: book expiry (120 s), run end, cancellation; guest 125 s, client 130 s.

Tests run: `go test` for proto, hook, agent, cmd/aviary-guest (pass);
`swift test --filter "AccessRequestsTests|AccessAnswerTests|RunAccessFrameTests"` (pass).
The `run` package (Linux only) was not run.

## Should-fix

### S1. The agent is told "allowed" before, and even when, nothing is allowed

- Where: daemon/aviaryd/Daemon/Service/AccessAnswers.swift:314-315 with
  daemon/aviaryd/Runs/Access/AccessRequests.swift:287 and AccessAnswers.swift:386-389.
- What: `LiveAccessRequests.answer` calls `book.answer`, which resumes the agent's waiter at
  once, and only then runs `answers.apply`. `askForAgent` maps `once`, `session` and `project`
  to `true` whatever `apply` does.
- Failure scenarios:
  1. Folder request: the person answers `session`. `AccessRule.rule` throws "A folder request
     adds no network rule" (line 49-51), the app shows an error, but `aviary-request` already
     printed `allowed` and exited 0. The agent proceeds as if the folder was shared.
  2. Host request: the push to the gateway fails, or the run stops between the facts read and
     the push. The agent still gets `allowed`.
  3. Even on success the guest gets `allowed` before `addForRun` has pushed the rule. An agent
     that retries at once is refused again, and the refused record raises a new dialog for
     the host that is being allowed.
- Fix: resolve the waiter with the outcome of `apply`, not the raw answer. For example, let
  `book.answer` return the waiter without resuming it, run `apply`, then resume with `.deny`
  on any error. Until folder answers act, refuse folder requests in `refusal` (or offer only
  `deny`), so no dialog promises what the daemon can't do.

### S2. A denied host can be asked again with another port or kind

- Where: daemon/aviaryd/Runs/Access/AccessRequests.swift:262-264 (`key`), used at 123
  and 375.
- What: the "already denied" and "already open" key is `kind|target|port`. R-C4 says a denied
  target is not asked again in that run.
- Failure scenario: the person denies `example.com` (raised from a DNS refusal, port nil). The
  agent runs `aviary-request host example.com --port 444`, then `--port 445`, then kind `port`,
  and so on. Each is a new key and a new dialog, up to 30 a minute for the whole run. The same
  host also shows two dialogs at once when a DNS refusal (port nil) and a blocked exchange
  (port 443) come together.
- Fix: keep the denied mark per host (`kind` host/port folded together, port left out), and
  dedupe open requests per host too. Keep the port in the key only for the rule that an answer
  adds.

### S3. Each refused gateway record starts a task and a database read before any bound

- Where: daemon/aviaryd/Daemon/Service/LiveServeServices.swift:439-442 and 420-428;
  AccessAnswers.swift:323-327.
- What: `setRefusedHost` starts an unbounded `Task` per refused record. Each task reads the run
  from the database (`accessReader.get`) and the mode (maybe a second read) before the book's
  bounds of R-C4 apply. Hosts the person denied, open targets and runs over the rate are
  only rejected after that work.
- Failure scenario: a hostile agent loops over many short connections to refused names
  (`curl https://x$i.example`). Every connection close gives up to 4 handler calls, so thousands
  of tasks and database reads pile up in the daemon, which serves every run and the app.
- Fix: put a cheap synchronous filter in front of the task: per run, a recent-host set and a
  token bucket (for example 30 a minute, the bound of R-C4), checked in the handler before
  `Task {}`. Or cache the run's facts per run and drop the reads.

## Nits

### N1. An unanswered request bans its target for the rest of the run

- Where: AccessRequests.swift:343 with 375.
- What: expiry settles with `.deny`, which inserts the key into `denied`. If the person is
  away for 120 s, the agent can never ask for that host again in this run, and the gateway
  path raises nothing.
- Fix: mark `denied` only for a person's explicit `deny`; let expiry end the request only.
  Record the choice either way, as the spec reads both ways.

### N2. A second waiter on the same gateway request ends the first

- Where: AccessRequests.swift:311-314 with AccessAnswers.swift:374-376.
- What: two `aviary-request` calls for a host the gateway already raised both `wait` on the
  gateway's id; the second replaces the first, which gets `deny` at once.
- Fix: keep a list of waiters per id.

### N3. A duplicate agent request is told "denied" at once

- Where: AccessAnswers.swift:381-384.
- What: while an agent request for a target is open, a second one gets `false` at once,
  although the person may allow the first. Waiting on the open id (as for the gateway case)
  is the expected behaviour.

### N4. Raise and run end can race and leave a dialog for an ended run

- Where: AccessAnswers.swift:323-331 and 394-401.
- What: `raise` reads the facts (run Running), then the run ends and `book.end` removes the
  book, then `book.raise` makes a new book and `runs.insert` adds the run again. The app lists
  a request for an ended run for 120 s; answers other than deny fail; the book entry for the
  run stays in memory.
- Fix: keep a set of ended runs in the book and refuse raises for them, or check the run state
  again under the book's lock.

### N5. A `once` rule that fails to come out is never retried, and a late apply leaks a timer

- Where: AccessAnswers.swift:213-219 and 169 with 190-193.
- What: if `rules.remove` fails after 600 s, only a log line is written; the rule stays for the
  rest of the run. An `apply` that runs after `runEnded` schedules a removal that no one
  cancels; it fires 600 s later against an ended run.
- Fix: retry the removal a few times, and write an event when it finally fails. Skip
  `scheduleRemoval` for a run that has ended.

### N6. Folder checks compare text without Unicode normalisation

- Where: AccessRequests.swift:228-255.
- What: `comparable` lowercases but does not normalise (NFC/NFD), while the Mac's disk does.
  A home or credential folder with an accented name could be named in the other form. Not
  reachable today, because folder answers add nothing.
- Fix: compare `precomposedStringWithCanonicalMapping` forms, before folder answers act.

## Fixed (11 December 2026)

- S1. `AccessRequests.take` and `finish` split the answer: the request leaves the list but
  keeps its target and its waiter until the rule is added. The waiter gets the outcome, not the
  raw answer: `deny` when `apply` fails or adds nothing (a folder today). The `answered` event
  holds what took effect (`deny` on failure). After an added rule the target is quiet for
  `allowQuiet` (30 s): a late refusal raises nothing, and the agent asking for exactly that host
  and port is told `allowed`. Tests: `theAgentLearnsAllowedOnlyAfterTheRuleIsAdded`,
  `aFailedRuleGivesTheAgentDenyAndAnEvent`, `aFolderAnswerThatAddsNothingIsDenied`,
  `aRetryRightAfterAllowedRaisesNoSecondDialog`, `aTakenRequestWaitsForItsOutcome`,
  `anAddedRuleQuietsItsTarget`.
- S2. The book key is the host alone for host and port requests (`net|host`), for the deny mark
  and the one open request. An agent waits on a gateway request only for the same port. Tests:
  `aDeniedHostIsNotAskedAgainForAnyPortOrKind`, `oneHostHasOneOpenRequestWhateverThePort`.
- S3. `LiveAccessRequests.offerRefused` gates each refused record in memory before any task:
  ended runs, a host seen in the last 60 s, and over 30 per run per minute are dropped (one
  `dropped` event per window). Test: `aFloodOfRefusalsIsGatedBeforeAnyTaskOrRead`.
- N4. The book remembers the last 1024 ended runs and refuses their raises. Test:
  `aRaiseAfterTheRunsEndOpensNothing`.
- N5. A `once` removal is tried 3 times, 10 s apart, then logged; an answer applied after the
  run's end schedules nothing. Tests: `aOnceRemovalThatFailsIsTriedAgain`,
  `anAnswerAppliedAfterTheRunsEndSchedulesNoRemoval`.
- N6. Folder text is compared in composed form. Swift's string comparison is canonical already,
  so this was not reachable and its test (`aForbiddenFolderInAnotherUnicodeFormIsRefused`)
  passes without the change.

Each fix except N6 was broken on purpose and its tests failed, then restored.

Left: N1 (expiry still marks the target denied; R-C5 says an expired request ends as denied),
N2 (one waiter per id), N3 (a duplicate agent request is told denied at once). The final
failure of a `once` removal writes a log line, not an event (no event step fits). The race of
`raise` and run end can still leave one run id in `LiveAccessRequests.runs` (no dialog, no book).
