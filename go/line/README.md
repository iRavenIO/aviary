# line

The Mac line: a run on a cluster asks the Mac of the person who made it, and the Mac answers. It opens no port on the Mac, and
what lies between the two reads and changes nothing. [ADR 0025](../../docs/adr/0025-the-mac-line.md) has the design and what an
attacker can do. It is built on [`link`](../link/README.md).

| File | Content |
|---|---|
| [`sign/`](sign/README.md) | What goes over the channel `sign`, and the checks of the Mac |
| `line.go` | The channels `sign`, `model` and `files`, their limits, and `Request`: one question and its answer |
| `gateway.go` | `Gateway`: the end in the cluster. It asks, and takes the connections that come |
| `mac.go` | `Mac`: the end on the Mac. It dials, comes back after a break, and answers only what the person allowed |

## How to use it

```go
g, err := line.NewGateway(gatewayKey, macPin, []line.Channel{line.Sign}, func(up bool) { /* tell the keeper */ })
go g.Attach(conn, id) // each connection that came for this run
r, err := g.Ask(ctx, line.Sign)
```

```go
err := line.Mac{Own: macKey, Gateway: gatewayPin, Dial: dial,
	Answer: map[line.Channel]func(context.Context, *line.Request) error{line.Sign: sign}}.Run(ctx)
```

## Rules here

- Both ends hold the limits. What is over a limit is refused and not queued.
- A short break costs nothing. When a request fails with `ErrBroken`, only its channel knows whether it may be asked again.
- An answer is whole only when `Read` ended with `io.EOF`. `ErrFailed` says that it is not.
- What the Mac reads from a request is hostile input.

## Tests

```sh
cd go/line && GOWORK=off go test -race .
```

They have a relay that keeps, changes, repeats and cuts what passes, a gateway that holds no limit, and a Mac with another key.

## Not finished

[`av-line`](../../gateway/cmd/av-line/README.md) is the end in a run and `Client.Line` of [go/client](../client/README.md) the one on a
Mac. What asks and what answers on the channels is not built.
