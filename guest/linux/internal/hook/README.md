# hook

The hooks the guest binary serves for the coding agent. A hook runs as the agent's user: it reads
its input on standard input and writes its answer to standard output.

## What is here

| Path | Content |
|---|---|
| `capoutput.go`, `cut.go`, `outfile.go` | `cap-output`: saves a long output to a file (or names Claude Code's own), or cuts it |
| `capeffort.go` | `cap-effort`: subagent calls at most medium (a definition that states low or medium keeps it), and waited for unless the call says otherwise |
| `readgate.go` | `read-gate`: refuses a whole read of a large text file |
| `form.go` | Reads a hook's input by the names and paths of the agent's form |
| `sift.go`, `siftrewrite.go` | The two Sift hooks |
| `reportmode.go` | `report-mode`: sends the permission mode |
| `accessrequest.go` | The command `aviary-request` |
| `*_test.go` | One or more tests per hook |

## How to use it

```sh
cd guest/linux && go doc ./internal/hook
```

Each hook is a function such as `CapOutput(in, out)` that returns the exit status.

## Depends on / used by

- Uses [`agentform`](../agentform/README.md), `proto`, `sift` and `siftreport`.
- Used by `cmd/aviary-guest` and `run`.

## Rules here

- A hook knows no agent by name: the moment, the tool and every path come from the form. Without a form
  it says nothing.
- `cap-output`, `cap-effort` and `read-gate` come with the lean context settings.
- Sift's hook may keep a store and send a report.
  The others open no socket,
  except `report-mode` and `aviary-request`, which talk to the guest agent.
- The read gate is a nudge, not a boundary: a range read or a large limit passes.
- If a saved output file cannot be written, the output is cut instead.
- A large output that Claude Code already keeps in a file is not copied when stderr is empty: that
  file comes back on resume.
- An interrupted or background Bash response is left as it came.

## Tests

```sh
cd guest/linux && go test ./internal/hook
```
