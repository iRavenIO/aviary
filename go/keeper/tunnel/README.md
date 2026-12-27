# tunnel

The keeper's end of the program's network. It takes the guest's `tunnel` streams and hands each packet to
`av-netstack`, and the packets of `av-netstack` back to the guest.

## What is here

| Path | Content |
|---|---|
| `tunnel.go` | `Tunnel`: `New`, `Run`, `Take`, `Carry` |
| `tunnel_test.go` | Packets both ways, a break, hostile packets, a helper that ends |

## How to use it

```go
t := tunnel.New(frames)   // the socket "frames" of pairsock, one Ethernet frame for each message
go func() { end(t.Run()) }() // returns when the helper is gone: the run ends then

// the loop over guest.Accept(ctx, link.Frames), for each stream that is link.TunnelChannel:
if t.Take(stream) != nil { // here, before the next Accept
	continue
}
go func() {
	if err := t.Carry(stream); errors.Is(err, link.ErrChannel) {
		_ = guest.Refuse() // the guest broke the protocol
	}
}()
```

## Depends on / used by

- Uses [`go/link`](../../link/README.md) for the form of a packet.
- The socket is the one of [`pairsock`](../../../gateway/internal/pairsock/README.md). It must keep the
  boundaries of messages (`SOCK_SEQPACKET`).
- The keeper uses it (`helpers.go`).

## Rules here

- One tunnel carries at a time. A newer stream takes the place of the older one, which is reset. So `Take` is
  called in the order of `Accept` and not in a goroutine of its own, and it refuses a stream that is over.
- Without a tunnel the packets of the helper are thrown away. None waits for the next tunnel.
- The content of a packet is not looked at. `av-netstack` filters it, as on a Mac.
- A length out of bounds is an error for the caller, never a packet for the helper.

## Tests

```sh
cd go/keeper && GOWORK=off go test -race ./tunnel
```

Not tested: the real `av-netstack` at the other end, since macOS has no `SOCK_SEQPACKET`.
