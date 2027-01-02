# The trace contract

Aviary shows what a coding agent does. It must do so for any coding agent, not for Claude
Code alone. This file fixes the one shape every agent's data is turned into before the app
sees it. The app reads this shape and knows no agent.

## 1. Where the turning happens

An adapter per agent turns that agent's traffic or hooks into events. For Claude
Code the adapter is the Anthropic decoder in `av-proxy`, for Codex the OpenAI decoder beside it.
An agent of another model provider needs a new adapter and no change in the app.

An adapter writes only what it saw. A field it cannot know is left out; the app then shows
"Not reported". An adapter never guesses.

## 2. Steps

A step of the agent is an event. The kinds an adapter writes:

| Kind | Meaning | Keys in `attrs` |
|---|---|---|
| `user` | A prompt the person gave | `turn` |
| `assistant` | Text or thinking of the model | `turn`, `model`, `part` (`text` or `thinking`) |
| `tool` | One tool call and its result; `toolUseId` joins them | `turn`, `tool`, `input` (cut), `durationMs`, `exitCode` |
| `context` | The use of the model's window after a model call | see section 3 |
| `system` | A note of the agent itself (compaction, a retry, a limit) | `note`. With `task-ended`, a task or a subagent in the background has ended: `taskId`, `taskState` (`done`, `failed` or `stopped`), and `toolUseId` names the call that started it |

One kind is written by the host itself, not by an adapter:

| Kind | Meaning | Keys in `attrs` |
|---|---|---|
| `advisor` (retired: no new run writes it; the trace of an old run still shows it) | One step of a suggestion Aviary made (source `host.vm`, trust `host`) | `domain` (`context`, `memory`, `model`), `provider` (`rules`, `local-model`), `modelVersion` (absent for `rules`), `inputBytes`, `durationMs`, `suggestionId`, `result` (`shown`, `accepted`, `dismissed`, `applied`, `undone`, `fellBack`) |

An `advisor` event carries no content: no task text, no answer text and no other free text.
An event of this kind with any other key is refused. It has its own lane in the timeline.

The daemon writes two more forms of it. One event per call of the model on
this Mac: `provider` is `local-model`, `modelVersion` is the macOS version and build (like
`macOS-27.2.1-26B131`), `inputBytes` is the size of what the model got, `durationMs` the time
it took, `suggestionId` the suggestion shown first, and `result` is `shown` or `fellBack`.
One event `applied` when the daemon set the context size of a run at its start, and one
`undone` when a person undid it; both have the provider `rules`. The applied size is in the
advice ledger and in the run's record, not in the event.

The summary of every step is plain text of at most 200 characters. Long text lives in a blob.
Trust and source: what the adapter read from a request is
"sent by the agent, seen by the host".

## 3. Session use

A `context` event carries the numbers of one model call. All keys are optional integers,
except `model` (text) and `costUsd` (text, a decimal number).

| Key | Meaning |
|---|---|
| `model` | The model's name as the provider gives it |
| `contextWindow` | The size of the model's window in tokens |
| `contextTokens` | Tokens in the window after this call |
| `inputTokens`, `outputTokens` | Tokens of this call |
| `cacheReadTokens`, `cacheWriteTokens` | Cached tokens of this call |
| `cacheWrite5mTokens`, `cacheWrite1hTokens` | Tokens written to the cache with the 5-minute and the 1-hour lifetime; sent only when above zero |
| `sinceLastMs` | Milliseconds from the start of the thread's previous request to the start of this one; not sent for the thread's first request |
| `cacheExpectedTokens` | What this request should find in the cache: the previous request's `cacheReadTokens` plus `cacheWriteTokens` in the same thread; not sent for the first request |
| `cacheState` | Text: `none` (read and write both zero), `first` (no previous request of the thread in memory), `hit` (read is at least half of the expected tokens), `miss` (otherwise). A side request (`side`) carries none of `cacheState`, `sinceLastMs` and `cacheExpectedTokens`, and does not count as the thread's previous request |
| `foldedTurns` | The number of finished turns the gateway replaced with a summary in this request; sent only when it folded |
| `foldedBytes` | The bytes the fold removed from the request; sent only when it folded |
| `foldReason` | Text: why the gateway folded: `expired` (the cache had expired), `full` (the context was above 60%), `kept` (an earlier fold point was used again). Sent only when it folded |
| `costUsd` | The cost of this call, when the provider or a price table gives it |
| `systemPromptBytes`, `toolDefsBytes`, `mcpToolDefsBytes` | Sizes in bytes of the request's system prompt, of the agent's own tool definitions and of the `mcp__` tool definitions |
| `userTextBytes`, `agentTextBytes`, `toolCallsBytes`, `toolResultsBytes`, `remindersBytes` | Sizes in bytes of the parts of the request's messages: the person's text, the agent's text, tool calls, tool results and reminders |
| `otherBytes` | Size in bytes of the blocks of no other kind (images, documents and block types the adapter does not know) |
| `requestClass` | What the agent calls the request: `main`, `subagent`, `workflow`, `compaction` or `auxiliary`; absent when the agent sends no such word |
| `mcpServers` | At most 32 groups, the largest first: the MCP server's name, the count of its tool definitions and their bytes; the rest under `other` |

The size keys come together or not at all. They are sizes only: no
content and no name of a tool reaches the event. The panel shows them as shares of
`contextTokens`, marked as estimated. They may feed suggestions shown to the person
and must never decide a limit, a policy or a cost. An event of an older
run has none of them, or all but `otherBytes`.

`requestClass` and `mcpServers` are what the agent says about itself. They are for display
only: no reader may drop or ignore an event because of them, and the warn and act marks
look at every request.

The app's session panel is a pure function of a run's events (`SessionUse` in
`apps/Aviary/Core/Sources/SessionUse.swift`):

- Model, window and tokens in the window: from the newest `context` event.
- Input, output and cached tokens, and cost: the sum over all `context` events.
- Turns: the number of `user` events. Tool calls: the number of `tool` events.
- Requests, blocked requests, bytes sent and received: from `net` and `blocked` events.
  These come from the host and are there for every agent, also with no adapter.

## 5. The exact keys

Sections 2 and 3 give the meaning. This section fixes what an adapter writes, so that the
adapter and the app can be built apart. All `attrs` values are text or whole numbers.

Keys on every step an adapter writes:

| Key | Value |
|---|---|
| `origin` | `request` (read from what the agent sent) or `response` (read from the answer) |
| `thread` | A short name of the conversation the step belongs to (8 hex characters) |
| `side` | `1` when the call is a side call of the agent (a title, a summary, a check), else absent |
| `turn` | The number of the prompt this step belongs to, from 1, counted per thread |

Per kind:

| Kind | Event | Further keys | Text |
|---|---|---|---|
| `user` | status `ok` | | The prompt |
| `assistant` | status `ok` | `model`, `part` (`text` or `thinking`) | The text of the part |
| `tool` (call) | status `running`, `toolUseId` set | `phase` = `call`, `tool` (the tool's name) | The input, as the JSON the model wrote |
| `tool` (result) | status `ok` or `error`, the same `toolUseId` | `phase` = `result`, `tool` when known, `durationMs` when the call was seen | The result as text |
| `context` | status `ok` | the keys of section 3, and `durationMs` (the length of the model call), `stopReason`, `effort` (the request's `output_config.effort`, one of low, medium, high, xhigh, max) | none |
| `system` | status `ok` or `error` | `note`: `system-prompt`, `reminder`, `model-error`, `unrecognized`, `gap`, `capture-stopped` | The text, when there is one |
| `system` with note `task-result` | status `ok`, or `error` when the program called its result an error; a task that ended in another way, such as at its time limit, can be `ok` and says so in `reason` | `reason` (how the run ended, such as `exited` or `time-limit`), `error` (whether the program called its result an error), `refused` (the number of tool calls refused because nobody could answer, when known) | "Task result: " or "Task ended with an error: " and the first line of the last message; "Task ended with no message" or "Task ended with an error and no message" when there is none |
| `system` with note `access-request` | status `ok` | `requestId`, `kind` (`host`, `port` or `folder`), `target`, `source` (`gateway` or `agent`), `step` (`raised`, `answered`, `expired` or `dropped`), `answer` (the person's answer: `deny`, `once`, `session` or `project`; set when `step` is `answered`), `reason` (`no-answerer` when nobody can answer in this run and the request was denied at once) | The agent's reason, cut to 500 bytes, when there is one |

Rules for a reader:

- A tool call is one row: the call and the result with the same `toolUseId`, joined by the
  reader. A call with no result yet is running. Tool calls: the number of `call` events.
- Turns: the number of `user` events without `side`.
- Model, window and tokens in the window: from the newest `context` event without `side`.
  The sums of tokens run over all `context` events, side calls included.
- `contextTokens` is input plus cached input plus output of the call. `contextWindow` is a
  rule of the adapter, not a fact from the provider: for the Anthropic adapter 200,000, or
  1,000,000 when the request asks for the long window.
- The summary is the first 200 characters of the text on one line. For a tool call it is the
  tool's name, a space and the start of the input.

## 6. Captured requests and answers

A `net` event of an inspected request may name blobs: `requestHeaders`, `requestBody`,
`responseHeaders`, `responseBody`. A step with long text names the blob `text`. The app
fetches a blob by the event and the name.

- Headers are a JSON array of `[name, value]` pairs in the order sent. The values of
  credential headers are `[redacted]`.
- A body is the bytes as sent, with no limit of size. When a part did not reach the daemon
  whole, `attrs` holds `requestBodyCut` or `responseBodyCut` = 1. A missing blob means that part was
  not captured; with `run.network.recordBodies` = `false` no body is.

## 7. The `browser` event (agent browser)

One `browser` event is one step of the agent's browser in the run's VM (source `host.vm`).
Two writers, so two trust levels:

- The guest writes the agent's steps, with trust `guest-root` and actor `agent` only.
- The daemon writes the person's steps, with trust `host`, from the calls it relays. A step the
  guest claims for the person is stored as the agent's, with detail `claimed person`.

Keys in `attrs`, and no others (an event with another key is refused):

| Key | Meaning |
|---|---|
| `actor` | `agent` or `person` |
| `method` | The step's name, 1 to 64 bytes: letters, digits, `.`, `_`, `-`, spaces |
| `target` | The page target id (optional, 128 bytes at most) |
| `url` | The page address (optional, 2048 bytes at most; a longer one is cut and ends in `...[shortened]`) |
| `detail` | A short note (optional, 200 bytes at most) |

The summary is fixed: `Browser <actor> <method>`.

The fixed method names (`knownMethods` in `daemon/aviaryd/Runs/RunBrowser.swift`):
`Page.navigate`, `Page.reload`, `Page.navigateToHistoryEntry`, `Page.handleJavaScriptDialog`,
`DOM.setFileInputFiles`, `Runtime.evaluate`, `Runtime.callFunctionOn`, `Runtime.compileScript`,
`Runtime.runScript`, `secret typed`, `Aviary.heldTimedOut`, `Aviary.heldRefused`,
`Aviary.heldReleased`, `Aviary.stepsDropped`, `Aviary.lockGivenBack`,
`Aviary.lockContinuedRequests`, `Aviary.lockContinuedAuth`, `Aviary.lockSkippedPauses`. The
person's own steps also use `lock taken`, `lock released`, `sign-in answered`,
`file chooser answered` and `download moved`.

- A method not in the list is stored as `other`, without a detail.
- A method that starts with `Aviary.` is the proxy's own step, not a command of the agent.
- Script steps (`Runtime.*`) keep a detail cut to 200 characters, with every `avs_` placeholder
  masked as `avs_[masked]`.
- An `Input.*` step carries only the name of a key that types nothing (such as `Enter`). A
  `DOM.setFileInputFiles` step carries no detail.
- Real cookie values and passwords never appear in the event. Typed text and file paths have no
  field.

## 8. The local log: canonical record, `loss`, markers

The app reads events as before. This section fixes what the daemon stores beside them. Why the
format is what it is: ADR 0010. The exact bytes, the seal, the export
file and what a verifier checks are in [record-contract.md](record-contract.md). Where the two differ,
that file holds.

### 8.1 The canonical record v1

Every event of a chained run has its canonical bytes in the column `canonical`: RFC 8785 JSON,
no `null`, no duplicate key, no integer beyond 2^53, at most 32 KB.

| Key | Value | From the event |
|---|---|---|
| `schema` | `aviary-event/v1` | fixed |
| `device_id` | the installation's id, a UUID | `installation.deviceId` |
| `run_id` | the run id | `runId` |
| `seq` | the per-run number, from 1, no gaps | `id` |
| `event_id` | a UUIDv7, a handle only | made at append |
| `ts`, `end_ts` | microseconds since the epoch, UTC, host clock | `ts`, `endTs` |
| `kind` | the event kind | `kind` |
| `origin` | who reported it | `source` |
| `trust` | the trust level | `trust` |
| `outcome` | the result | `status` |
| `prev_hash` | the previous record's hash, absent for the first | `prevHash` |
| `parent_seq`, `tool_use_id` | links | `parentId`, `toolUseId` |
| `summary` | the summary text | `summary` |
| `attrs` | the attributes, without `null` values | `attrs` |
| `attrs_blob` | in place of `attrs`, when the record would pass 32 KB or `attrs` breaks the JSON rules: `{"sha256", "sha384"}` of the blob that holds them | |
| `attrs_form` | `raw`: `attrs` broke the rules, and the blob holds plain JSON | |
| `attrs_omitted` | `true`: `attrs` had to move and no blob store was open; they are lost | |
| `blobs` | each name to `{"sha256": hex, "sha384": hex}`; with `fault` where the SHA-384 is not known; `{"name", "fault"}` where the event named no digest | `blobs` |
| `blobs_blob` | in place of `blobs`, when the record was still too large: digests of the blob that holds them | |
| `summary_cut` | `true`: `summary` holds the first 64 characters only | |
| `tool_use_id_cut` | `true`: `tool_use_id` holds the first 128 characters only | |
| `actor` | who caused the event ([record contract](record-contract.md), section 5) | |

An absent value is left out. `hash = "sha384:" + hex(SHA-384(0x00 || bytes))`; `prevHash` is the
hash of the run's previous record, absent for the first; `runs.chainHead` is the hash of the last
record. The verifier hashes the stored bytes and never re-serialises.

A run made before the chain existed has no canonical bytes. It is `legacy`, is never chained afterwards,
and the app marks it so.

### 8.2 The `loss` event

Kind `loss`. Exactly these attributes, no other:

| Key | Value |
|---|---|
| `what` | `queue`, `row`, `blob`, `capture`, `drop-kinds`, `unbound`, `batch` or `event` |
| `count` | how many records were lost (for `batch`: one batch, its size unknown) |
| `fromTs`, `toTs` | the time range, microseconds |
| `reason` | a short text |

`unbound` losses have no run; they are entries of kind `loss` in the installation log.

### 8.3 Markers

`lifecycle` events with the attribute `marker`:

| `marker` | When | Other attributes |
|---|---|---|
| `start` | the first time the run is running | `state`: `running`; `clock`: `host-realtime`; `policy`: `none`, or the policy's `id`, `version`, `source` and `sha384` (`fetchedAt` and `layers` with a server's, record contract 6.2); `heartbeatSeconds`: the time between two heartbeats |
| `heartbeat` | every `log.heartbeatSeconds` (60 unless set) while the run is live | |
| `sleep`, `wake` | the Mac sleeps, the Mac wakes | |
| `end` | the run ends; written only by the run's own writer | `state`: `completed`, `failed` or `interrupted`; `reason`: `time-limit`, `model-call-limit` or `model-gateway-ceiling` when so, the second with `modelCallLimit` |

A run without `end` that is not live is "not ended". The start marker of a run whose project turned
fail closed off carries `failClosed: false`.

### 8.4 The installation log

Table `install_log`, its own chain (`hash`, `prev_hash` as `sha384:<hex>`). Entries: `run-head`
(a run's last hash when it ends), `tombstone` (a deleted run: id, event count, head, time, the
right that authorised it), `key-made`, `key-retired` (never written so far), `loss` (unbound records),
`seal-unavailable` (a seal could not be made, with `reason`), `mark-made` and `restore-accepted`
(record contract, section 9), `export` (with `file_sha384`),
`policy` (the policy changed) and `lock` (the lock before the actions that need a password: `change` is
`opened`, `closed` or `minutes`). The body holds `kind`, `run_id`, `ts` and `prev_hash`, so the hash covers
them.

A `run-head` entry and a `tombstone` also carry the run's chain head: `chainHead` (`sha384:<hex>`) and
`headSeq` (the `seq` of the event it is the hash of), read in the same transaction (for the
tombstone, before the rows go). A legacy run, or one with no chained event, carries
`"legacy": true` and neither key. The verifier checks the event at `headSeq` against `chainHead`
while the run's records exist, the tombstone against the run-head entry and the run's seals, and
names a fault `chain-head`. An entry with none of the three keys (written before this) is valid.
A half-filled entry, or `legacy` on a run that has chained events, is a fault.

## Sift

Sift shortens a tool result inside the VM before the agent sends it. The trace therefore holds the
shortened text, and `toolResultsBytes` is its size. What Sift left out is not in the trace or in the
chained log: the full text stays in the VM's store and goes away with the VM.

The guest reports sums only: rule, calls, bytes in, bytes out, lines left out. The daemon checks each
value, keeps them per run and rule in the table `sift_sums`, and deletes them with the run. They are for
display and are always shown as reported from inside the VM.
