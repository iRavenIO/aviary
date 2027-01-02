# pod

The gateway as the keeper of a run on a cluster sees it: the keeper's ends of the named sockets to the
three helpers, and to `av-line` in a run with a line to a Mac, and the messages on them.

## What is here

| Path | Content |
|---|---|
| `pod.go` | `Open` for the sockets, `Send` for control messages, `Records` for what the helpers report, and names for the message types |
| `pod_test.go` | Users that are refused, a helper that sends a control message |

## How to use it

```go
conns, err := pod.Open(ctx, "/pairs", pod.Users{Keeper: 10000, Netstack: 10001, Proxy: 10002, Injector: 10003})
err = pod.Send(conns.Proxy.Control, pod.Start{Mode: pod.ModeAllowlist, Policy: policy})
m, err := pod.NewRecords(conns.Proxy.Records).Next()
```

## Rules here

- It is the only package of the gateway that another module can import. Keep it to names: code belongs in
  [`internal`](../internal/README.md).
- A new message gets a name here only when the keeper needs it.

## Depends on / used by

- Uses [pairsock](../internal/pairsock/README.md) and [wire](../internal/wire/README.md).
- Used by [`go/keeper`](../../go/keeper/README.md).

## Tests

```sh
cd gateway && go test ./pod
```

A Mac has no sockets that keep frames apart, so `Open` ends there with an error after its checks.
