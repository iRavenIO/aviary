# client

The client of the [run API](../../api/run/v1/README.md): a Go package and the program
[`aviary-run`](cmd/aviary-run/README.md). It creates a run at a place, sends what the run waits for, shows its
output, takes the result and checks the log.

## What is here

| File | Content |
|---|---|
| `place.go` | The file of a place: its address, who may vouch for it, and the pinned keys of its core |
| `cluster.go` | A cluster reached directly: writes the `Run` and the access, renews it, withdraws a waiting run, and sets, replaces and removes a key for runs |
| `session.go` | A session with a core itself: this client's own key, and the way through a relay |
| `client.go` | The calls, the tries after a break, files that are written |
| `sign.go` | `Signer`: checks a question for a signature, asks the person, and lets the SSH agent of this machine sign |
| `known.go` | What the person's list of servers says about the key of a host |
| `model.go` | `ModelCaller`: makes a call of a run to its model with the sign-in of this machine, after it held the call against the rules of the app |
| `signin.go` | Where that sign-in is, and how it is read: the Keychain of a Mac, or a file of the home |
| `line.go` | `NewLine` and `Client.Line`: the line over which a run asks this Mac, after the check of the key at its other end |
| `folder.go` | `KeptFolder`: a folder of this machine that a run has a live copy of |
| `seal.go` | The check of the core's signature on a run's key, and the sealing of a secret |
| `watch.go` | The check of the records and seals while they come |
| `live.go` | The log as it grows, a program with input, list, remove and signal; the rules, the questions and the controls of a live run |
| `screen.go` | The filter for the output of a terminal: what could act on the person's own terminal does not pass |
| `output.go` | The stream of the program's output, over a WebSocket |
| `clean.go` | Text of a program, made safe for a terminal |
| `types.go` | Requests and answers |
| [`internal/stand/`](internal/stand/README.md) | A place for the tests, in memory |
| [`cmd/aviary-run/`](cmd/aviary-run/README.md) | The program |
| [`internal/remote/`](internal/remote/README.md), [`cmd/av-remote/`](cmd/av-remote/README.md) | The helper of the daemon on a Mac |

## How to use it

```go
place, err := client.ReadPlace("place.json")
c, err := place.Open()
run, err := c.Create(ctx, client.Request{
	Program:     client.Program{Kind: "command", Argv: []string{"make", "test"}},
	Interaction: "none", Life: "task",
}, "")
stream := c.NewStream(run.ID, client.Output{Stdout: client.NewClean(os.Stdout), Stderr: client.NewClean(os.Stderr)})
err = stream.Follow(ctx) // nil and stream.Whole(): that was all of it
```

A place with `key_file` is a core of a cluster, reached at `server` or through `relay`. The client then speaks in a session
([`go/core/session`](../core/session/README.md)) in place of HTTPS with a certificate and a token.
[`cmd/aviary-run`](cmd/aviary-run/README.md) shows such a file.

## Rules

- **A secret is sealed only to a key that the pinned core signed.** Both signatures must be good, over this run
  over the digest of the request that this client sent and over the name under which it sent it, and not older than a day. So a
  place cannot pass off the run of somebody else, nor a copy of the request that somebody else sent, and `SendSecrets` takes only a run that `Create` gave. The pin is in the file of the place; no key that comes with an answer is used. Without a pin
  a run with a secret is not even created.
- **A secret with a `Source` is on the cluster.** `SendSecrets` sends nothing for it, and it needs no pin. `SetSecret`,
  `ReplaceSecret` and `RemoveSecret` write such a Secret through [`front`](../core/front/README.md).
- **A sealed value fits one request.** Its run, name and hosts are part of the seal. When somebody between changes
  the hosts, it does not open.
- **The place is not asked whether a log is good.** `Verify` checks the export here, with the pinned keys, and asks
  that the log is of the run that the caller means.
- **The bytes of a program are not text for a terminal.** `Output` gives them as they are. Put `NewClean` before a
  screen and `CleanJSON` before JSON on a screen.
- **No file is written over, and nothing is unpacked or applied.** A part of a result is kept only when its size
  and digest are those of the result.
- The client follows no redirect: the token goes to the server of the place alone.
- **In a session only the pinned core is heard.** It proves its seal keys on each connection, for the key that this
  connection uses, before a call leaves the client. A relay sees bytes. The token opens the way through the Kubernetes API
  and does not reach the core.
- The token is read from its file again for each new connection, so the caller writes a new one into it before the old one ends.
  An open session goes on without it. When the token has ended first, the client tries again for some seconds.
- A relay over plain HTTP is taken on the loopback address only, for `kubectl proxy`, and gets no token.

## Depends on, used by

It needs Go 1.27 (`crypto/hpke`, `crypto/mldsa`), [`go/record`](../record/README.md) and
[`go/core/session`](../core/session/README.md), [`go/agentdef`](../agentdef/README.md), and nothing from outside. The tests of
[`aviary-core`](../core/cmd/aviary-core/README.md) run the program `aviary-run` against a real core.

## How to test it

```sh
cd go/client && GOWORK=off go test ./...
```

The tests use the examples in `api/run/v1/examples` and the vectors in `tests/fixtures/record-vectors`. They need no
cluster and read no kubeconfig.

## Not finished

- In a session with a core: the run, its events, its result and its log. The core answers `not_offered` to the output of the
  program, `stop`, inputs and secrets: the keeper has those, and this client has no session with a keeper. A run of a
  cluster is written through [`front`](../core/front/README.md), when the place names `api` and `namespace`.
- Through the Kubernetes API of a real cluster it was tried on one only, with small programs.
- Not offered: single files, a list of runs.
- It does not remember the number of a keeper from one call to the next, so it does not see a lower one.
