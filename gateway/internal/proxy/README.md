# proxy

The body of `av-proxy`. It takes the guest's streams, ends TLS, reads and decides every request,
checks model API requests and sends each allowed one to `av-injector`.

## What is here

| Path | Content |
|---|---|
| `proxy.go` | `Config`, `Server`, start and control messages |
| `source.go`, `conn.go`, `stream.go`, `exchange.go` | Streams from the stack and one request at a time |
| `injector_channel.go`, `injector_header.go` | The channel to the injector (see [passfd](../passfd/README.md)) |
| `budget.go` | Memory budget for buffered bodies |
| `bypass.go` | The TLS bypass list, and the relay to the injector it shares with SSH |
| `ssh.go` | SSH on port 22 |
| `sshtap.go` | Reads the host key and its signature from the clear-text start of the server's side |
| `testdata/ssh_kex.json` | The server's side of real `sshd` exchanges with keys made for them and thrown away; `aviaryd`'s tests read it too |
| `fold.go` | Where the turn fold is applied |
| `modelcalls.go` | The count of the calls to a model, and the refusal at `run.maxModelCalls` |
| `modelgateway.go` | Calls through a model gateway: the id and the ceiling of the run in each of them, and the reason of a refusal |
| `tap.go`, `decoders.go` | The copy of each exchange: capture records and model decoders |
| `*_test.go` | Unit, fuzz and streaming tests |

## How to use it

```sh
cd gateway && go doc ./internal/proxy
```

`New(cfg)` and `Server.Run(control, streams)`; `cmd/av-proxy` is the caller.

## Depends on / used by

- Uses `anthropic`, `openai`, `fold`, `modelcheck`, `httpcanon`, `policy`, `sniff`, `tlsmint`, `ca`,
  `netstack/handoff` and `wire`.
- Used by `cmd/av-proxy`, and `cmd/av-injector` and `internal/inject` for the injector channel.

## Rules here

- It opens no socket of its own and dials nothing.
- The run CA key never reaches a log, an error text, a record or a descriptor.
- A request on a rule that names a schema is read whole, within a memory budget, and checked.
- A body that cannot get budget in time is refused. When all the budget is held by bodies
  that wait to grow, one that fits in what is free is served. When none fits, one is refused at
  once, so the others go on.
- No body buffer is larger than the body's limit. A longer body is answered 403 with the limit.
- For a model gateway, every field of the box that begins with `Odin-` is removed, and the run's own ones are added.
- Each inspected body is captured in full.
- For a host on the bypass list, port 443 only, TLS is not ended.
- Port 22 takes only SSH 2.0, relayed unchanged; only the server's clear-text key exchange is
  read. In `allowlist` mode a rule must write port 22 and
  set no limit.
- The fold runs only when the start message turns it on, and sends the original on any doubt.

## Tests

```sh
cd gateway && go test ./internal/proxy
```

These include long streaming tests.

Fuzz one target:

```sh
cd gateway && go test ./internal/proxy -run '^$' -fuzz '^FuzzInjectorHeader$' -fuzztime 30s
```
