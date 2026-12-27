# rules

Request schemas for the model APIs. The gateway checks a request body against the schema that a
network rule names.

## What is here

| File | Content |
|---|---|
| `anthropic-messages.request.json` | Anthropic messages request |
| `anthropic-count-tokens.request.json` | Anthropic token count request |
| `openai-responses.request.json` | OpenAI responses request |
| `openai-chatgpt.request.json` | OpenAI requests with a ChatGPT sign-in |

## How to use it

The build copies them to `Contents/Resources/rules/`. The gateway tests load this folder:

```sh
cd gateway && go test ./internal/modelcheck
```

## Depends on / used by

`av-proxy` reads them (`gateway/internal/modelcheck`). A rule in
[`../built-in-rules`](../built-in-rules/README.md) names a schema by its file name without
`.request.json`.

## Rules here

- The gateway reads only files whose name ends in `.request.json` (`gateway/internal/modelcheck/schema.go`).

## Tests

```sh
cd gateway && go test ./internal/modelcheck ./internal/proxy
```
