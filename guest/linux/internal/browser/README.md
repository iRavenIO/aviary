# browser

The agent browser in a run VM. It starts Chromium as the user browser with the debugging pipe
only, and it is the pipe's only client. The agent reaches it on `127.0.0.1:9222`; the host reaches it
on the browser vsock port.

## What is here

| Path | Content |
|---|---|
| `chromium.go`, `chromium_linux.go`, `chromium_other.go` | Starts Chromium; only Linux has the real launch |
| `cdp.go`, `proxy.go` | The pipe protocol and the agent's endpoint |
| `guard.go`, `targets.go`, `scriptstep.go` | Limits, page count, steps of the agent's script |
| `lock.go`, `focus.go`, `agentsetup.go` | The person's control lock |
| `host.go`, `screencast.go`, `console.go`, `dialogs.go` | What the host sees and answers |
| `downloads.go`, `uploads.go` | Files in and out of pages |
| `profile.go`, `decision.go`, `nssdb.go` | Saved profile and the run CA in Chromium |
| `*_test.go` | Tests against a fake browser |

## How to use it

```sh
cd guest/linux && go doc ./internal/browser
```

`New(Config)`, then `Start`, `ServeAgent` for the agent and `ServeHost` for the host.

## Depends on / used by

- Uses `proto`, `golang.org/x/net/websocket` and `golang.org/x/sys/unix`.
- Used by `agent` and `cmd/aviary-guest`.

## Rules here

- Chromium is driven by a pipe, not by an open debugging port. This package is the only client.
- Message ids are rewritten so that two clients cannot clash.
- At most 20 page targets per run (`PageLimit`).
- [ADR 0009](../../../../docs/adr/0009-agent-browser-cookies-in-gateway.md) covers where the cookies live.
- The rules of the browser are in the code and its tests.

## Tests

```sh
cd guest/linux && go test ./internal/browser
```
