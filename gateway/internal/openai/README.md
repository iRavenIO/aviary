# openai

The adapter that turns traffic of the OpenAI Responses API into trace events. Codex runs use it.

## What is here

| Path | Content |
|---|---|
| `limits.go` | Which requests it decodes (API key and ChatGPT sign-in) and its bounds |
| `decoder.go`, `request.go`, `stream.go` | The decoder, the request side and the answer stream |
| `context.go` | Context window of each known model |
| `*_test.go` | Unit and fuzz tests |
| `testdata/` | Recorded requests and answers for the tests |

## How to use it

```sh
cd gateway && go doc ./internal/openai
```

`NewAdapter(emit)` returns the adapter; `Start` opens one call.

## Depends on / used by

- Uses `internal/streamread` and `internal/wire`.
- Used by `internal/proxy`.

## Rules here

- Every byte is untrusted: a bounded, strict, one-pass reader, no tree.
- What it does not know gives one "unrecognized" note and no event.
- Encrypted reasoning is skipped: never held, hashed or written.
- The events follow the [trace contract](../../../docs/trace-contract.md). A model with no entry in
  `context.go` gets no context window.

## Tests

```sh
cd gateway && go test ./internal/openai
```

Fuzz one target:

```sh
cd gateway && go test ./internal/openai -run '^$' -fuzz '^FuzzStream$' -fuzztime 30s
```
