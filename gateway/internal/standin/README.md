# standin

A stand-in model server for the integration runner. It lets Claude Code and Codex finish a task in a
real run without a model, an account or a network connection.

## What is here

| Path | Content |
|---|---|
| `handler.go` | The fixed answers in the form of the Anthropic Messages API and the OpenAI Responses API |
| `provider` | The stand-in as a program, for a client outside the gateway. It takes made-up sign-ins from a file |
| `standin.go` | The server, its certificate, and the dial and resolver `av-injector` uses with it |
| `standin_test.go` | Tests |

A word in the prompt chooses the answer:

| Word | Answer |
|---|---|
| `SPIKE-TEXT` | One text |
| `SPIKE-TOOL` | A shell command that adds two files and changes `README.md`, then a text |
| `SPIKE-HOST` | A shell command that asks for two hosts, then a text with their exit statuses |
| `SPIKE-SLEEP` | A shell command that waits for 100 seconds, then a text |
| `SPIKE-ERROR` | HTTP 401 |

With a sign-in, Codex asks `chatgpt.com/backend-api/wham/accounts/check` for the workspace of its account before its first call. The
answer names the account that it asked with, and no other place.

For Codex the command goes through the shell tool the request offers, at the top or in an
`additional_tools` item. With most models that is `exec`, a custom tool that runs a script. When the
request offers a `tool_search`, the stand-in calls that once first. The log
says with `browser` whether a request holds tools of `aviary-browser`.

## How to use it

```sh
AVIARY_ALLOW_VM=1 make test-integration SCENARIO=run-task
```

`make integration-build` builds it into `.build/go/av-injector-standin`.

## Depends on / used by

- Uses `internal/netcheck` for the type of the dial.
- Used by [`cmd/av-injector`](../../cmd/av-injector/README.md), only with the build tag
  `aviary_standin`.

## Rules here

- No product build links this package. `TestProductBuildHasNoStandIn` checks it.
- It opens no connection and listens on no port: a dial gets one end of a socket pair.
- Its certificate is made at the start and stays in memory. It names the two model hosts only.
- `GET /big` on any host gives 300 MB without a key, to measure a download.
- A model's address answers only a request that carries its fake key, so an answer shows that the injector put the
  key in.
- It logs every name it is asked to resolve, every dial, every TLS name and every request (host, path
  and kind of answer), with the run's id, and never a header or a body. So a host that is missing in
  the log was never asked for past the gateway's decision.

## Tests

```sh
cd gateway && go test ./internal/standin
```
