# link

A Go library for the connection between the guest program of a run in a pod and the keeper of that run. It
carries streams of bytes over two TLS connections, keeps a Stop ahead of a large transfer, and goes on
after a connection breaks. `channels.go` and `files.go` say which streams and messages a run uses; the rest of the
library does not know them.

The bytes on the
wire are in [`SPEC.md`](SPEC.md), so that another program can speak them.

## What is here

| Path | Content |
|---|---|
| `doc.go` | The overview that `go doc` shows |
| `config.go` | `Config`, its limits and deadlines, and the `Clock` |
| `trust.go` | The TLS set-up, `Pin` and `NewIdentity` |
| `link.go` | `Guest`, `Keeper`, `Open`, `Accept`, `WaitState`, `Close`; dialling, taking over and ending |
| `conn.go` | One connection: its reader, its writer and its deadlines |
| `lane.go` | The order of frames, what is kept until it is confirmed, the limits on a peer |
| `stream.go` | `Stream`: reading, writing and ending |
| `frame.go` | The form of frames |
| `canary.go` | The wait of a pod for its network rule: `CanaryClosed` and `Pace.Settle` |
| `channels.go` | The streams between guest and keeper, and their messages, read strictly |
| `names.go` | Names that Git refuses, and paths that differ in case only |
| `sign.go` | The messages of a `sign` stream |
| `files.go` | What goes over a `files` stream: a checked list and the bytes of the files |
| `SPEC.md` | The wire, for another implementation |
| `*_test.go` | Tests over pipes and TCP, a peer that follows no rule, and four fuzz targets |

## How to use it

Whoever makes the run makes two identities and gives each end its own and the `Pin` of the other:

```go
guestCert, guestPin, err := link.NewIdentity()
keeperCert, keeperPin, err := link.NewIdentity()
```

The keeper takes connections, and the guest dials:

```go
k, err := link.Keeper(link.Config{Identity: keeperCert, Peer: guestPin})
go k.Serve(listener)

g, err := link.Guest(link.Config{Identity: guestCert, Peer: keeperPin},
	func(ctx context.Context) (net.Conn, error) {
		return new(net.Dialer).DialContext(ctx, "tcp", keeperAddress)
	})
```

Then both ends are alike:

```go
s, err := k.Open(ctx, link.Main, link.Control, "control") // the peer gets it from Accept
state, err := g.WaitState(ctx, state)                     // returns at each break and each return
```

- Put network frames on `link.Frames` and all else on `link.Main`. Give a class to each stream: `Control` for
  a few small messages, `Interactive` for a terminal, `Bulk` for files.
- When `State.Main` or `State.Frames` is false, or `State.Breaks` has grown, a connection broke. The guest
  program stops the network of its program then. The library does not do that.
- A stream counts against its opener until both ends are done with it. Call `Close` or `Reset` on each.
- The end of `Write` does not mean that the peer has the bytes. `Link.Close` drops what is still on its way.

## Limits

A peer can make this end hold at most `Window` × streams bytes on each lane, where streams is `Streams` on
`Main` and 4 on `Frames`: 33 MiB with the values of `Config` that hold when a field is zero. For sending, a
lane keeps `InFlight` and some 80 KiB more, and each open stream up to `Window`.

A connection that cannot carry `InFlight` within `Silence` is cut as too slow: 256 KiB in 15 seconds with
the default values.

## Depends on / used by

- Uses the standard library only.
- Used by the guest program in a pod ([`internal/pod`](../../guest/linux/internal/pod/README.md)) and by the
  [keeper](../keeper/README.md)'s tunnel.
  A module of this repository takes it with these lines in its `go.mod`:

```
require github.com/iRavenIO/aviary/go/link v0.0.0
replace github.com/iRavenIO/aviary/go/link => ../../go/link
```

## Rules here

- The module stays at the Go version of the guest program (1.26), because the guest is built with it.
- The peer is hostile. Check a length before memory is reserved, give a limit to all that a peer can make
  this end keep, and give a deadline to each wait on a peer. Add a test for each to `hostile_test.go`.
- The reader of a connection never waits for the program or for the writer. Otherwise a stream that nobody
  reads would hold back a Stop.
- A change of the wire changes `SPEC.md` and the name in `trust.go` (`aviary-link/1`) in the same commit.
- Time comes from `Config.Clock`, never from the `time` package directly.

## Tests

```sh
cd go/link && GOWORK=off go test -race ./...
GOWORK=off go test -run '^$' -fuzz '^FuzzFrame$' -fuzztime 30s .
GOWORK=off go test -run '^$' -fuzz '^FuzzPeer$' -fuzztime 30s .
GOWORK=off go test -run '^$' -fuzz '^FuzzMessage$' -fuzztime 30s .
GOWORK=off go test -run '^$' -fuzz '^FuzzFiles$' -fuzztime 30s .
```

## Not finished

- It has not run between two pods, and its speed was not measured.
- A pod that starts before it is bound to a run gets its identity later. Nothing here is in
  the way: the program makes the `Config` when it has the identity. No code does so.
- The link from the keeper to the core is not this one.
