# The trace contract

Aviary shows what a coding agent does. It must do so for any coding agent, not for Claude
Code alone. This file fixes the one shape every agent's data is turned into before the app
sees it. The app reads this shape and knows no agent.

## 1. Where the turning happens

An adapter per agent turns that agent's traffic or hooks into events (spec 11.5). For Claude
Code the adapter is the Anthropic decoder in `av-proxy` (amendment A2), built in M5 wave 2.
A new agent needs a new adapter and no change in the app.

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
| `system` | A note of the agent itself (compaction, a retry, a limit) | `note` |

One kind is written by the host itself, not by an adapter (amendment C45):

| Kind | Meaning | Keys in `attrs` |
|---|---|---|
| `advisor` (retired by C82: no new run writes it; the trace of an old run still shows it) | One step of a suggestion Aviary made (source `host.vm`, trust `host`) | `domain` (`context`, `memory`, `model`), `provider` (`rules`, `local-model`), `modelVersion` (absent for `rules`), `inputBytes`, `durationMs`, `suggestionId`, `result` (`shown`, `accepted`, `dismissed`, `applied`, `undone`, `fellBack`) |

An `advisor` event carries no content: no task text, no answer text and no other free text.
An event of this kind with any other key is refused. It has its own lane in the timeline.

Since amendment C50 the daemon writes two more forms of it. One event per call of the model on
this Mac: `provider` is `local-model`, `modelVersion` is the macOS version and build (like
`macOS-27.2.1-26B131`), `inputBytes` is the size of what the model got, `durationMs` the time
it took, `suggestionId` the suggestion shown first, and `result` is `shown` or `fellBack`.
One event `applied` when the daemon set the context size of a run at its start, and one
`undone` when a person undid it; both have the provider `rules`. The applied size is in the
advice ledger and in the run's record, not in the event.

The summary of every step is plain text of at most 200 characters. Long text lives in a blob
(section 6). Trust and source follow amendment A3: what the adapter read from a request is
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
| `costUsd` | The cost of this call, when the provider or a price table gives it |
| `systemPromptBytes`, `toolDefsBytes`, `mcpToolDefsBytes` | Sizes in bytes of the request's system prompt, of the agent's own tool definitions and of the `mcp__` tool definitions |
| `userTextBytes`, `agentTextBytes`, `toolCallsBytes`, `toolResultsBytes`, `remindersBytes` | Sizes in bytes of the parts of the request's messages: the person's text, the agent's text, tool calls, tool results and reminders |
| `otherBytes` | Size in bytes of the blocks of no other kind (images, documents and block types the adapter does not know) |
| `requestClass` | What the agent calls the request: `main`, `subagent`, `workflow`, `compaction` or `auxiliary`; absent when the agent sends no such word (amendment C44) |
| `mcpServers` | At most 32 groups, the largest first: the MCP server's name, the count of its tool definitions and their bytes; the rest under `other` (amendment C44) |

The size keys come together or not at all (wave 8, ruling H5). They are sizes only: no
content and no name of a tool reaches the event. The panel shows them as shares of
`contextTokens`, marked as estimated. They may feed suggestions shown to the person
(amendment C44) and must never decide a limit, a policy or a cost. An event of an older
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

## 5. The exact keys (wave 2)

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
| `context` | status `ok` | the keys of section 3, and `durationMs` (the length of the model call), `stopReason`, `effort` (the request's `output_config.effort`, one of low, medium, high, xhigh, max; amendment C76) | none |
| `system` | status `ok` or `error` | `note`: `system-prompt`, `reminder`, `model-error`, `unrecognized`, `gap`, `capture-stopped` | The text, when there is one |
| `system` with note `access-request` (amendment C84) | status `ok` | `requestId`, `kind` (`host`, `port` or `folder`), `target`, `source` (`gateway` or `agent`), `step` (`raised`, `answered`, `expired` or `dropped`), `answer` (the person's answer: `deny`, `once`, `session` or `project`; set when `step` is `answered`) | The agent's reason, cut to 500 bytes, when there is one |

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
- A body is the bytes as sent, at most 1 MiB; `attrs` then holds `requestBodyCut` or
  `responseBodyCut` = 1. A missing blob means that part was not captured.
