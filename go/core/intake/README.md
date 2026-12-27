# intake

The wire between a run's keeper and the core, in Go. [`../SPEC.md`](../SPEC.md) has the text of it. The keeper uses the
client, and the core serves the handler.

## What is here

| File | Content |
|---|---|
| `wire.go` | The messages, the items, the codes of a refusal, and the limits |
| `keeper.go` | `Keeper`: the run and the number that a key stands for |
| `server.go` | `Handler` and `NewServer` over a `Backend`; [`go/core`](../README.md) is one |
| `client.go` | `Client`: the keeper's end |

## How to use it

```go
// own is the key of this one keeper; fingerprint is the one of the core's seal keys (core.pin).
client := intake.NewClient("core.aviary-system.svc:8445", own, fingerprint)
welcome, err := client.Hello(ctx, intake.Hello{Spool: spool, Acknowledged: newest})
// Go on at welcome.Position+1. With welcome.Cut the run has to be cut off.
taken, err := client.Send(ctx, intake.Batch{Spool: spool, First: welcome.Position + 1, Items: items})
if intake.IsCode(err, intake.CodeOldKeeper) {
	// Another keeper has the run. Stop.
}
// Everything up to taken.Position may leave the spool.
```

## Depends on / used by

- [`go/record`](../../record/README.md), [`runkey`](../runkey/README.md) and [`session`](../session/README.md). No package from outside, so a keeper gets no
  database with it.
- [`go/core`](../README.md) serves it. The keeper is built on it.

## Rules here

- The run and the number come from the key of the connection. A message never names a run.
- An answer without an error means that the disk has it.
- A member that is not known is refused, on both ends. A new member needs a new version in the paths.
- The client tries nothing again. Only the keeper knows its spool.
- The text of an error that is no `Fault` does not go over the wire.

## Tests

```sh
cd go/core && GOWORK=off go test ./intake/
```

They show also what is refused: a key that no run has; a message with a member too much; a file that changed on its way.
What the connection itself refuses is tested in [`session`](../session/README.md).
