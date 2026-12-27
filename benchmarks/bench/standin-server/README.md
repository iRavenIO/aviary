# standin-server

A stand-in for a model service, on the loopback address only. It answers the Anthropic Messages API
and the OpenAI Responses API with fixed replies, so the [benchmark driver](../README.md) can be tried
without a model, an account or a cost.

## What is here

| Path | What it does |
|---|---|
| `standin.go` | The server. It logs each request without any header value |
| `go.mod` | Its own Go module; it is not in the repository's `go.work` |

## The words in a prompt

| Word | Reply |
|---|---|
| `SPIKE-TEXT` | One text answer |
| `SPIKE-TOOL` | One shell command (`touch spike-marker`), then a text answer that quotes its result |
| `SPIKE-ERROR` | HTTP 401 |

`GET /standin/word` returns the variable `AVIARY_STANDIN_WORD`. The driver checks with it that the
program on the port is the one it started.

## How to use it

The driver builds and starts it. By hand:

```sh
cd benchmarks/bench/standin-server && GOWORK=off go run . 8900 /tmp/standin.jsonl
```

## Tests

The driver's tests are in [`../tests/`](../tests/README.md).
