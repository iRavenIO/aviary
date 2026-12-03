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

The summary of every step is plain text of at most 200 characters. Long text lives in a blob
(wave 3). Trust and source follow amendment A3: what the adapter read from a request is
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

The app's session panel is a pure function of a run's events (`SessionUse` in
`apps/Aviary/Core/Sources/SessionUse.swift`):

- Model, window and tokens in the window: from the newest `context` event.
- Input, output and cached tokens, and cost: the sum over all `context` events.
- Turns: the number of `user` events. Tool calls: the number of `tool` events.
- Requests, blocked requests, bytes sent and received: from `net` and `blocked` events.
  These come from the host and are there for every agent, also with no adapter.
