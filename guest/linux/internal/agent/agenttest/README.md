# agenttest

Gives tests a stand-in for the guest's vsock listeners: connections over Unix socket pairs whose remote
address carries a CID, so the peer check can be tested on a Mac.

## What is here

| Path | Content |
|---|---|
| `agenttest.go` | `Listener`, `Addr`, `IsHost` and `Pair` |

## How to use it

```sh
cd guest/linux && go doc ./internal/agent/agenttest
```

`NewListener(port)` makes a listener and `Dial(cid)` connects to it as that CID.

## Depends on / used by

- Uses the standard library only.
- Used by the tests of `agent`, `run`, `vsock`, `cmd/aviary-guest` and `cmd/aviary-a1probe/probe`.

## Rules here

- It is test support. A shipped guest serves on real vsock, never on these pairs.

## Tests

The package has no test files of its own. Its users test it:

```sh
cd guest/linux && go test ./internal/agent
```
