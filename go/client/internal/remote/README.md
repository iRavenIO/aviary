# remote

The work of [`av-remote`](../../cmd/av-remote/README.md): it answers the daemon of a Mac over one socket and speaks to one place
with [`go/client`](../../README.md). [`SPEC.md`](SPEC.md) has the protocol.

| File | Content |
|---|---|
| `SPEC.md` | The protocol, for both sides |
| `wire.go` | Frames, the form of each message, the limits |
| `serve.go` | The requests, the files in the folder, the errors |
| `streams.go` | `follow` and `attach`: limits, breaks, what was typed |
| `files.go` | Pack a project for a run, and take the changed files of one |
| `line.go` | The line of a run to this Mac, with the daemon as the one that is asked |
| `remote_test.go` | A daemon of the test against the [stand-in](../stand/README.md) of a place |
| `vectors_test.go` | The frames in [`tests/fixtures/remote-vectors`](../../../../tests/fixtures/remote-vectors/README.md) |

```go
err := remote.Serve(ctx, socket, "/folder/of/the/helper") // until the daemon closes the socket
```

## Rules

- No error, log line or answer repeats a message of the daemon: it can hold a key or a secret.
- The bytes of a message are cleared after use. Go keeps texts as it likes, so this is a help and no promise.
- A new or changed message needs a line in `SPEC.md` and a vector.
- What a place sends is held against the limits here before it goes to the daemon.

## Tests

```sh
cd go/client && GOWORK=off go test -race ./internal/remote
```

[`go/together`](../../../together/README.md) runs the program against the real core, on a Mac under its sandbox profile.

## Not finished

- Shells and further programs (`createExec`) and files in a running machine have no message yet. The core does not offer them either.
- After a break the records since the last good seal come again. In a run with few seals that can be many.
- Ten runs and terminals of one place can be open at once, since a core takes 16 connections with one key and one connection has
  one stream.
