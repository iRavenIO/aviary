# av-line

The end of the Mac line in the keeper pod of a run. Through it a run can ask the Mac of its person for something, and nothing in
between can read or change it ([ADR 0025](../../../docs/adr/0025-the-mac-line.md)). Only a run whose request has `line` has this
program.

## What is here

| Path | Content |
|---|---|
| `main.go` | Flags, the sockets of the pod, and `serve`: the key of the run, the connections, the state for the keeper |
| `main_test.go` | The line with a Mac in the same process, and what is refused |

## How it works

1. The keeper sends one `line-config`: the pin of the Mac and the channels of the run.
2. `av-line` makes a key of P-384 that never leaves it, and answers with the public half in `line-key`. The core signs it for the
   client, which pins it.
3. The keeper hands each connection of the Mac over with its descriptor. The first 27 bytes are the name of the link and a line
   feed. The bytes of the Mac follow.
4. `line-state` tells the keeper when the line begins to stand and when it breaks. The end of the control channel ends the program.

## How to use it

The operator starts it. It takes `--pair-dir` and `--keeper-uid` ([podmode](../../internal/podmode/README.md)). Check the build:

```sh
cd gateway && GOWORK=off go run ./cmd/av-line --version
```

## Depends on / used by

- Uses [go/line](../../../go/line/README.md), and `internal/wire`, `internal/passfd`, `internal/podmode` and `internal/nodump`.
- Used by the keeper pod (`go/operator/runs/pods.go`).

## Rules here

- It opens no connection and no file after the start: its list of system calls has neither (`internal/confine`).
- It logs no byte of a request.

## Not finished

Nothing asks the Mac yet. The channels get their askers with the signatures, the model and the files.

## How to test it

```sh
cd gateway && GOWORK=off go test -race ./cmd/av-line
```
